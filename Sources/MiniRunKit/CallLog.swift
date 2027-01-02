import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Who asked for a tool call, for the call log. Set around the call and inherited by the job it
/// starts. There is none for the live view: a viewer's calls aren't logged.
public enum CallSource: String, Codable, Sendable {
    case agent, ci, cli

    @TaskLocal public static var current: CallSource = .agent
}

/// One line of the call log: a tool call, or the end of a job (calls that start one return
/// before it's done). `job` joins the two.
public struct CallLogEntry: Codable, Equatable, Sendable {
    public enum Event: String, Codable, Sendable { case call, job }

    /// When it started, in UTC with milliseconds. Always the same width, so times compare as text.
    public var at: String
    public var event: Event
    public var source: CallSource
    public var tool: String?
    /// "owner/app@branch": from the call, else what its `device` is reserved for.
    public var label: String?
    public var device: String?
    public var ms: Int
    public var failed: Bool
    public var error: String?
    public var job: String?
    /// The arguments that are safe to keep (see `CallRedaction`).
    public var args: [String: JSONValue]?
    /// The names of the arguments whose values were left out.
    public var hidden: [String]?
    /// Jobs only.
    public var title: String?
    public var status: String?

    /// A finished tool call. `reservedFor` is the label its `device` is reserved for, if any.
    public init(
        tool: String, arguments: JSONValue, result: ToolResult, source: CallSource,
        reservedFor: String?, config: MiniRunConfig, started: Date, ended: Date = Date()
    ) {
        let redaction = CallRedaction(tool: tool, arguments: arguments)
        at = Self.stamp(started)
        event = .call
        self.source = source
        self.tool = CallRedaction.name(tool)
        label = Self.label(tool: tool, arguments: arguments, config: config) ?? reservedFor
        device = redaction.logged["device"]?.stringValue
        ms = Self.milliseconds(from: started, to: ended)
        failed = result.isError
        error = result.isError ? redaction.error(in: result) : nil
        job = result.job?.id ?? redaction.logged["job_id"]?.stringValue
        args = redaction.logged.isEmpty ? nil : redaction.logged
        hidden = redaction.hidden.isEmpty ? nil : redaction.hidden
    }

    /// A job that ended. Its title says what it built, or how its command starts.
    public init(_ job: JobStore.Job) {
        at = Self.stamp(job.startedAt)
        event = .job
        source = job.source
        ms = Self.milliseconds(from: job.startedAt, to: job.finishedAt ?? Date())
        failed = job.status == .failed
        self.job = job.id
        title = CallRedaction.short(job.title)
        status = job.status.rawValue
    }

    private static let formatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    public static func stamp(_ date: Date) -> String { formatter.string(from: date) }

    private static func milliseconds(from start: Date, to end: Date) -> Int {
        max(0, Int((end.timeIntervalSince(start) * 1000).rounded()))
    }

    /// The label a call names itself, the same one its simulator is reserved under.
    static func label(tool: String, arguments: JSONValue, config: MiniRunConfig) -> String? {
        let args = ToolArguments(arguments)
        if let repo = args.string("repo") {
            return (try? config.resolveRepo(repo)).map { WorkspaceNaming.label(slug: $0.slug, ref: args.string("ref")) }
        }
        // `tap` has a label too, which is text on the screen.
        return tool == "boot_simulator" ? args.string("label") : nil
    }
}

/// What the call log keeps of a call's arguments and error. Arguments are kept only if they're
/// listed here; any other, including one a future tool adds, is logged by name alone.
public struct CallRedaction: Sendable {
    /// Left out on purpose: text to type or paste, `value`, `label` and `id` of elements, window and
    /// menu titles, `environment`, launch arguments, `extra_args` (they can set secrets),
    /// captions, search text, locations, `key` and `x`/`y` (a passcode can be tapped in).
    static let allowed: Set<String> = [
        // What is built, and where it runs.
        "ref", "commit", "project", "scheme", "platform", "configuration", "package",
        "only_testing", "skip_testing", "shards", "also_schemes", "filter", "skip", "device", "bundle_id", "job_id", "isolated_home",
        // The point of the log: what agents run that minirun has no tool for.
        "command",
        // How the call is made.
        "wait_seconds", "timeout_seconds", "stall_seconds", "seconds", "max_seconds", "lines",
        "screenshot", "share", "scale", "quality", "format", "menus", "submit", "modifiers", "input", "button",
        "count", "duration", "direction", "amount", "dx", "dy", "menu_bar", "close_menus",
        "include_shutdown", "include_menus", "include_status_items",
        // Simulator settings.
        "appearance", "text_size", "increase_contrast", "status_bar", "permission", "permission_action",
    ]

    /// The arguments to log.
    public private(set) var logged: [String: JSONValue] = [:]
    /// The names of the others.
    public private(set) var hidden: [String] = []
    /// What to replace in an error, which may repeat an argument.
    private var secrets: [(raw: String, shown: String)] = []

    static let mark = "…"

    public init(tool: String, arguments: JSONValue) {
        for (key, value) in arguments.objectValue ?? [:] {
            if let safe = Self.safe(key, value, tool: tool) {
                logged[key] = safe
                if key == "steps" {
                    hide(value, except: "action")
                } else if key == "url" || key == "repo", let raw = value.stringValue, let shown = safe.stringValue {
                    secrets.append((raw, shown))
                }
            } else {
                hidden.append(Self.name(key))
                hide(value)
            }
        }
        hidden.sort()
        // Longest first, so a secret that's part of another doesn't leave the rest of it behind.
        secrets.sort { $0.raw.count > $1.raw.count }
    }

    /// What to log of an argument, or nil to log only its name.
    private static func safe(_ key: String, _ value: JSONValue, tool: String) -> JSONValue? {
        switch key {
        case "url", "repo":
            // A clone URL can hold a token.
            guard case .string(let text) = value else { return nil }
            return .string(short(url(text)))
        case "path":
            // A folder for the code tools, but menu titles for press_menu_item.
            guard ["build", "build_and_run", "run_tests", "swift_test", "run_command", "list_schemes"].contains(tool),
                  case .string(let text) = value else { return nil }
            return .string(short(text))
        case "label":
            guard tool == "boot_simulator", case .string(let text) = value else { return nil }
            return .string(short(text))
        case "command":
            guard tool == "run_command", case .string(let text) = value else { return nil }
            return .string(short(text, limit: commandLimit))
        case "steps":
            guard let steps = value.arrayValue else { return nil }
            return ["count": JSONValue(steps.count), "actions": JSONValue(steps.prefix(100).map { name($0["action"]?.stringValue ?? "?") })]
        default:
            guard allowed.contains(key) else { return nil }
            return plain(value)
        }
    }

    /// Scalars and lists of scalars, with long text cut. Nothing that's allowed is an object.
    private static func plain(_ value: JSONValue) -> JSONValue? {
        switch value {
        case .null, .bool, .number: return value
        case .string(let text): return .string(short(text))
        case .array(let items):
            let kept = items.prefix(50).compactMap { item -> JSONValue? in
                if case .array = item { return nil }
                return plain(item)
            }
            return kept.count == min(50, items.count) ? .array(kept) : nil
        case .object: return nil
        }
    }

    /// Remembers every string and number in `value`, apart from those under `except`.
    private mutating func hide(_ value: JSONValue, except: String? = nil) {
        switch value {
        case .string(let text):
            // An error may hold one line of the text, or one key of a combination ("cmd+k").
            let parts = [text] + text.components(separatedBy: .newlines) + text.components(separatedBy: "+")
            for part in Set(parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }) where !part.isEmpty {
                secrets.append((part, Self.mark))
            }
        case .number: secrets.append((value.stringValue ?? "", Self.mark))
        case .array(let items): items.forEach { hide($0, except: except) }
        case .object(let object): object.filter { $0.key != except }.values.forEach { hide($0, except: except) }
        case .null, .bool: break
        }
    }

    // MARK: Errors

    /// The first line of what a failed call said, without text from its arguments or the screen.
    /// For a finished job that's the line after its heading, e.g. "exit 1" for a command.
    func error(in result: ToolResult) -> String {
        var texts = result.content.compactMap { item -> String? in
            if case .text(let text) = item { return text }
            return nil
        }
        if let job = result.job, texts.count > 1, texts[0].hasPrefix("[\(job.id)]") { texts.removeFirst() }
        let line = texts.first?.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return Self.short(scrub(line))
    }

    func scrub(_ line: String) -> String {
        var text = line
        for (raw, shown) in secrets where raw != shown {
            // A single letter or digit is replaced only where it stands alone, or nothing would
            // be left of the message.
            let pattern = NSRegularExpression.escapedPattern(for: raw)
            text = text.replacingOccurrences(
                of: raw.count < 3 ? "(?<![\\p{L}\\p{N}])\(pattern)(?![\\p{L}\\p{N}])" : pattern,
                with: NSRegularExpression.escapedTemplate(for: shown), options: [.regularExpression, .caseInsensitive]
            )
        }
        text = text.replacing(#/[A-Za-z][A-Za-z0-9+.\-]*:\/\/[^\s"'<>]+/#) { Self.url(String($0.output)) }
        return Self.withoutQuotes(text)
    }

    /// Cuts everything between the first and last quotation mark: errors quote labels and window
    /// titles from the screen, which can hold quotation marks themselves. An apostrophe inside a
    /// word isn't one. Without a closing mark the rest of the line goes.
    private static func withoutQuotes(_ text: String) -> String {
        let characters = Array(text)
        func isQuote(_ index: Int) -> Bool {
            switch characters[index] {
            case "\"", "“", "”", "«", "»": return true
            case "'", "‘", "’":
                let before = index > 0 && characters[index - 1].isLetter
                let after = index + 1 < characters.count && characters[index + 1].isLetter
                return !(before && after)
            default: return false
            }
        }
        let quotes = characters.indices.filter(isQuote)
        guard let first = quotes.first, let last = quotes.last else { return text }
        return String(characters[..<first]) + mark + (last > first ? String(characters[(last + 1)...]) : "")
    }

    // MARK: Helpers

    /// A URL without its query, fragment, user name and password. One without `//` (`tel:`,
    /// `data:`) keeps only its scheme.
    static func url(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cut = text.firstIndex(where: { $0 == "?" || $0 == "#" }) { text = String(text[..<cut]) + "?" + mark }
        if let scheme = text.range(of: "://") {
            let rest = text[scheme.upperBound...]
            let host = rest.prefix { $0 != "/" }
            guard let at = host.lastIndex(of: "@") else { return text }
            return String(text[..<scheme.upperBound]) + String(rest[rest.index(after: at)...])
        }
        // git@github.com:you/app
        if text.hasPrefix("git@") { return text }
        return text.firstIndex(of: ":").map { String(text[...$0]) + mark } ?? text
    }

    /// A tool, argument or action name as the caller wrote it, unless it isn't a name at all.
    static func name(_ text: String) -> String {
        let isName = !text.isEmpty && text.count <= 40 && text.unicodeScalars.allSatisfy {
            $0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil || $0 == "_" || $0 == "-")
        }
        return isName ? text : "?"
    }

    /// Long enough for any real command; a file pasted into a heredoc is cut.
    static let commandLimit = 16_000

    static func short(_ text: String, limit: Int = 200) -> String {
        text.count <= limit ? text : text.prefix(limit) + mark
    }
}

/// The call log at `~/Library/Logs/minirun/calls.jsonl`: one JSON line per tool call and per
/// finished job. Only this Mac's user can read it, and nothing is sent anywhere.
///
/// At `limit` bytes the file becomes `calls.1.jsonl`, replacing the one before, so the two never
/// take much more than twice that. `minirun serve` and a one-off `minirun call` both write here,
/// so the file is locked for each line.
public final class CallLog: @unchecked Sendable {
    private let url: URL
    private let limit: Int
    /// Lines are written here one at a time, so a tool call never waits for the disk.
    private let queue = DispatchQueue(label: "minirun.call-log", qos: .utility)

    public init(url: URL, limit: Int = 10_000_000) {
        self.url = url
        self.limit = limit
    }

    public static var defaultURL: URL {
        URL(fileURLWithPath: LaunchAgent.logPath).deletingLastPathComponent().appendingPathComponent("calls.jsonl")
    }

    /// Adds a line soon. One that can't be written (a full disk, say) is dropped.
    public func append(_ entry: CallLogEntry) {
        queue.async { self.write(entry) }
    }

    /// Waits for the lines added so far, before the process exits.
    public func flush() {
        queue.sync {}
    }

    /// Where the previous lines go when `url` is full.
    static func previous(_ url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("1").appendingPathExtension(url.pathExtension)
    }

    private func write(_ entry: CallLogEntry) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard var file = openLocked() else { return }
        defer { close(file.fd) }
        if file.size > 0, file.size + line.count > limit {
            _ = rename(url.path, Self.previous(url).path)
            guard let fresh = openLocked() else { return }
            close(file.fd)
            file = fresh
        }
        let written = line.withUnsafeBytes { bytes in
            #if canImport(Darwin)
            Darwin.write(file.fd, bytes.baseAddress, bytes.count)
            #else
            Glibc.write(file.fd, bytes.baseAddress, bytes.count)
            #endif
        }
        // The disk filled up mid-line: take the part back, or the next line would run on from it.
        if written > 0, written < line.count { _ = ftruncate(file.fd, off_t(file.size)) }
    }

    /// Opens the log with an exclusive lock, which closing it ends. If another process moved the
    /// file away while this one waited for the lock, opens the new one.
    private func openLocked() -> (fd: Int32, size: Int)? {
        for _ in 0..<5 {
            let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return nil }
            var opened = stat(), current = stat()
            if flock(fd, LOCK_EX) == 0, fstat(fd, &opened) == 0, stat(url.path, &current) == 0, opened.st_ino == current.st_ino {
                // It may have been made by hand, or copied from elsewhere.
                if opened.st_mode & 0o077 != 0 { _ = fchmod(fd, 0o600) }
                return (fd, Int(opened.st_size))
            }
            close(fd)
        }
        return nil
    }

    /// The lines since `start`, oldest file first. Lines that can't be read are skipped.
    public static func read(_ url: URL, since start: Date) -> [(line: String, entry: CallLogEntry)] {
        let from = CallLogEntry.stamp(start)
        let decoder = JSONDecoder()
        return [previous(url), url].flatMap { file -> [(line: String, entry: CallLogEntry)] in
            guard let data = try? Data(contentsOf: file) else { return [] }
            return data.split(separator: 0x0A).compactMap { line in
                guard let entry = try? decoder.decode(CallLogEntry.self, from: Data(line)), entry.at >= from else { return nil }
                return (String(decoding: line, as: UTF8.self), entry)
            }
        }
    }
}
