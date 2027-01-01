import Foundation

/// An app that was just launched, as `LaunchCheck` needs to see it: in a simulator, or a fake.
public protocol LaunchDriver: Sendable {
    /// Whether the process that was launched still runs. Not "an app of that name": one that
    /// crashed and was started again is a crash.
    func isRunning() async -> Bool
    /// The accessibility tree of what's in front, as AXe-shaped JSON.
    func readScreen() async throws -> Data
    /// Throws when the job is cancelled.
    func sleep(_ seconds: Double) async throws
    /// Seconds on a clock that only moves forward.
    func now() -> Double
}

extension LaunchDriver {
    public func sleep(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
    public func now() -> Double { ProcessInfo.processInfo.systemUptime }
}

/// Whether an app opens: what's expected comes up in time, and the app is still there a little later.
public struct LaunchCheck: Equatable, Sendable {
    /// Ids, labels or values that have to be on the screen, all at once.
    public var expect: [String]
    /// How long they have to come up.
    public var timeout: Double
    /// How long the app has to stay up after that.
    public var settle: Double

    public static let defaultTimeout = 30.0, maxTimeout = 300.0
    public static let defaultSettle = 5.0, maxSettle = 60.0
    static let poll = 0.5
    /// How long the last look may take to find the app as it was.
    static let recheckTime = 10.0
    /// Starts the line of a result that says where the picture of a failed launch is.
    public static let screenshotPrefix = "Screenshot: "

    /// That path, for `minirun ci launch` to hand to the workflow.
    public static func screenshot(inResult text: String) -> String? {
        text.split(separator: "\n").first { $0.hasPrefix(screenshotPrefix + "/") }.map { String($0.dropFirst(screenshotPrefix.count)) }
    }

    public init(expect: [String], timeout: Double = defaultTimeout, settle: Double = defaultSettle) {
        self.expect = expect
        self.timeout = timeout
        self.settle = settle
    }

    public enum Outcome: Equatable, Sendable {
        /// What happened, for the log.
        case opened(String)
        /// It isn't running any more. There's probably a crash report.
        case gone(String)
        /// It runs, but isn't showing what it should.
        case wrong(String)
    }

    /// Throws only when cancelled. `pid` is the process that was launched.
    public func run(pid: Int, driver: any LaunchDriver) async throws -> Outcome {
        let started = driver.now()
        var last: ScreenTree?
        var trouble: String?
        while true {
            guard await driver.isRunning() else { return .gone("The app quit or crashed \(Self.seconds(driver.now() - started)) after it was launched" + missing(in: last)) }
            do {
                guard let tree = ScreenTree(json: try await driver.readScreen()) else { throw ToolError("the accessibility tree came back empty.") }
                trouble = nil
                last = tree
                // The home screen shows the app's name too, so what's there counts only in the app.
                if tree.app?.pid == pid, notFound(in: tree).isEmpty { break }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                trouble = error.localizedDescription
            }
            guard driver.now() - started < timeout else { return .wrong(whatIsWrong(last, pid: pid, trouble: trouble)) }
            try await driver.sleep(Self.poll)
        }
        let opened = driver.now()
        while driver.now() - opened < settle {
            try await driver.sleep(min(Self.poll, max(0.01, settle - (driver.now() - opened))))
            guard await driver.isRunning() else {
                return .gone("The app opened, then quit or crashed \(Self.seconds(driver.now() - opened)) later.")
            }
        }
        // And it has to still show it: one that hangs or goes blank keeps running. A few tries,
        // because one read can fail on a busy Mac. A prompt from iOS may have come over it by now.
        let recheck = driver.now()
        while true {
            guard await driver.isRunning() else { return .gone("The app opened, then quit or crashed \(Self.seconds(driver.now() - opened)) later.") }
            do {
                guard let tree = ScreenTree(json: try await driver.readScreen()) else { throw ToolError("the accessibility tree came back empty.") }
                trouble = nil
                last = tree
                if tree.systemPrompt != nil || (tree.app?.pid == pid && notFound(in: tree).isEmpty) { break }
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                trouble = error.localizedDescription
            }
            guard driver.now() - recheck < Self.recheckTime else {
                let after = Self.seconds(driver.now() - opened)
                if let trouble { return .wrong("The app opened, but \(after) later the screen couldn't be read, so it may hang: \(trouble)") }
                if let front = last?.app, front.pid != pid { return .wrong("The app opened, but \(after) later \(front.description) was in front.") }
                return .wrong("The app opened, but \(after) later it no longer showed " + (last.map { notFound(in: $0) } ?? expect).map(Self.quoted).joined(separator: ", ") + ".")
            }
            try await driver.sleep(Self.poll)
        }
        let what = expect.isEmpty ? "" : " showing " + expect.map(Self.quoted).joined(separator: ", ")
        return .opened("Opened in \(Self.seconds(opened - started))\(what), and still running \(Self.seconds(settle)) later.")
    }

    private func notFound(in tree: ScreenTree) -> [String] {
        expect.filter { target in !(tree.matches(target)?.indices.contains { tree.isVisible($0) } ?? false) }
    }

    private func missing(in tree: ScreenTree?) -> String {
        guard let tree else { return "." }
        let left = notFound(in: tree)
        return left.isEmpty ? "." : ", before showing " + left.map(Self.quoted).joined(separator: ", ") + "."
    }

    private func whatIsWrong(_ tree: ScreenTree?, pid: Int, trouble: String?) -> String {
        let waited = "After \(Self.seconds(timeout))"
        guard let tree else { return "\(waited) the screen still couldn't be read: \(trouble ?? "no reason given")" }
        if let prompt = tree.systemPrompt { return "\(waited) iOS was asking something over the app: \(Self.quoted(prompt))." }
        guard tree.app?.pid == pid else { return "\(waited) the app was running but not in front. \(tree.app?.description ?? "Nothing known") was." }
        let left = notFound(in: tree)
        let near = left.flatMap { tree.closest(to: $0, limit: 2) }.map { tree.elements[$0].summary }
        return "\(waited) the app hadn't shown " + left.map(Self.quoted).joined(separator: ", ") + "."
            + (near.isEmpty ? "" : " Closest: " + near.joined(separator: ", ") + ".")
    }

    private static func quoted(_ text: String) -> String { "\"\(ScreenElement.short(text))\"" }
    static func seconds(_ value: Double) -> String { value < 10 ? String(format: "%.1fs", value) : "\(Int(value.rounded()))s" }
}

/// What macOS wrote down about a crash, from a `.ips` file: a line of JSON, then more JSON. A
/// simulator's apps are processes of the Mac, so their reports are in the Mac's own folder.
public struct CrashReport: Equatable, Sendable {
    public var pid: Int
    public var process: String
    public var summary: String

    public init?(ips text: String) {
        guard let split = text.firstIndex(of: "\n"), let body = try? JSONValue.parse(String(text[text.index(after: split)...])),
              let pid = body["pid"]?.intValue else { return nil }
        self.pid = pid
        process = body["procName"]?.stringValue ?? "?"
        var lines: [String] = []
        let exception = body["exception"]
        lines.append([exception?["type"]?.stringValue, exception?["signal"]?.stringValue.map { "(\($0))" }, body["termination"]?["indicator"]?.stringValue]
            .compactMap { $0 }.joined(separator: " "))
        // What the program said as it died: Swift's "Fatal error: …" is here.
        for (_, said) in (body["asi"]?.objectValue ?? [:]).sorted(by: { $0.key < $1.key }) {
            lines += (said.arrayValue ?? []).compactMap(\.stringValue).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        let images = body["usedImages"]?.arrayValue ?? []
        if let threads = body["threads"]?.arrayValue, let index = body["faultingThread"]?.intValue, threads.indices.contains(index) {
            for frame in (threads[index]["frames"]?.arrayValue ?? []).prefix(15) {
                let image = frame["imageIndex"]?.intValue.flatMap { images.indices.contains($0) ? images[$0]["name"]?.stringValue : nil } ?? "?"
                let place = frame["symbol"]?.stringValue ?? "+\(frame["imageOffset"]?.intValue ?? 0)"
                let source = frame["sourceFile"]?.stringValue.map { " (\($0):\(frame["sourceLine"]?.intValue ?? 0))" } ?? ""
                lines.append("  \(image)  \(place)\(source)")
            }
        }
        summary = lines.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    public static var folder: String { MiniRunConfig.home + "/Library/Logs/DiagnosticReports" }

    /// The report for `pid` among those written since `start`, or nil if there's none (yet).
    public static func find(pid: Int, since start: Date, folder: String = folder) -> (path: String, report: CrashReport)? {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".ips") }
        for path in files.map({ folder + "/" + $0 }) {
            guard let written = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date, written >= start,
                  let data = FileManager.default.contents(atPath: path),
                  let report = CrashReport(ips: String(decoding: data, as: UTF8.self)), report.pid == pid else { continue }
            return (path, report)
        }
        return nil
    }
}
