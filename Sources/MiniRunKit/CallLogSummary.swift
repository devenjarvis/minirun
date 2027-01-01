import Foundation

/// What `minirun calls` prints: how often each tool is called, how it goes, what `run_command` is
/// used for, and which branches the calls were for.
public struct CallLogSummary: Equatable, Sendable {
    public struct Timing: Equatable, Sendable {
        public var name: String
        public var count: Int
        public var failed: Int
        public var medianMs: Int
        public var p90Ms: Int

        init(name: String, entries: [CallLogEntry]) {
            self.name = name
            count = entries.count
            failed = entries.filter(\.failed).count
            let sorted = entries.map(\.ms).sorted()
            medianMs = CallLogSummary.percentile(sorted, 50)
            p90Ms = CallLogSummary.percentile(sorted, 90)
        }
    }

    public struct Count: Equatable, Sendable {
        public var name: String
        public var count: Int
    }

    public struct Program: Equatable, Sendable {
        public var name: String
        public var count: Int
        /// The most common command lines, cut to fit.
        public var commands: [Count]
    }

    public var sources: [Count]
    /// By number of calls, most first. So are the others.
    public var tools: [Timing]
    /// Finished jobs by the tool that started them: a call returns before a long job ends.
    public var jobs: [Timing]
    public var programs: [Program]
    public var labels: [Count]

    public init(_ entries: [CallLogEntry]) {
        let calls = entries.filter { $0.event == .call }
        sources = Self.counts(calls.map(\.source.rawValue))
        tools = Self.timings(calls, by: { $0.tool ?? "?" })

        // get_job and the like name only a job, so look up what started it. A job can end, and be
        // logged, before the call that started it returns.
        let followUps: Set<String> = ["get_job", "job_log", "cancel_job"]
        var starters: [String: CallLogEntry] = [:]
        for call in calls where !followUps.contains(call.tool ?? "") {
            if let job = call.job { starters[job] = call }
        }
        jobs = Self.timings(entries.filter { $0.event == .job }, by: { $0.job.flatMap { starters[$0]?.tool } ?? "?" })
        labels = Self.counts(calls.compactMap { call in call.label ?? call.job.flatMap { starters[$0]?.label } })

        let commands = calls.filter { $0.tool == "run_command" }.compactMap { $0.args?["command"]?.stringValue }
        programs = Dictionary(grouping: commands, by: Self.program).map { name, commands in
            Program(name: name, count: commands.count, commands: Array(Self.counts(commands.map(Self.oneLine)).prefix(3)))
        }.sorted { ($1.count, $0.name) < ($0.count, $1.name) }
    }

    private static func timings(_ entries: [CallLogEntry], by name: (CallLogEntry) -> String) -> [Timing] {
        Dictionary(grouping: entries, by: name).map { Timing(name: $0.key, entries: $0.value) }
            .sorted { ($1.count, $0.name) < ($0.count, $1.name) }
    }

    private static func counts(_ names: [String]) -> [Count] {
        Dictionary(grouping: names, by: { $0 }).map { Count(name: $0.key, count: $0.value.count) }
            .sorted { ($1.count, $0.name) < ($0.count, $1.name) }
    }

    /// The smallest value that at least `percent` of the values don't exceed.
    static func percentile(_ sorted: [Int], _ percent: Int) -> Int {
        guard !sorted.isEmpty else { return 0 }
        return sorted[max(0, (sorted.count * percent + 99) / 100 - 1)]
    }

    private static func oneLine(_ command: String) -> String {
        let words = command.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return CallRedaction.short(words, limit: 100)
    }

    // MARK: Programs

    /// Set things up for the program a command line is about.
    private static let setup: Set<String> = [
        "cd", "pushd", "popd", "export", "unset", "set", "source", ".", "echo", "printf", "sleep", "true", ":", "mkdir",
        "for", "done", "fi", "esac", "}", ")",
    ]
    /// Come before the program in the same command.
    private static let prefixes: Set<String> = [
        "sudo", "env", "time", "nohup", "exec", "command", "if", "then", "else", "elif", "while", "until", "do", "!", "{", "(",
    ]

    /// The program a command line is mostly about: the first that isn't just setup, so
    /// `cd App && FOO=1 /usr/bin/git log | head` is "git". A guess, not a shell parser.
    static func program(_ command: String) -> String {
        var fallback: String?
        for words in segments(command) {
            guard let word = words.first(where: { !prefixes.contains($0) && !isAssignment($0) }), !word.hasPrefix("#") else { continue }
            // The end of "(cd App && make)".
            let bare = word.hasSuffix(")") ? String(word.dropLast()) : word
            let name = bare.split(separator: "/").last.map(String.init) ?? word
            if !setup.contains(name) { return CallRedaction.short(name, limit: 40) }
            fallback = fallback ?? name
        }
        return fallback ?? "?"
    }

    private static func isAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        return word[..<equals].allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    /// The words of each command on the line, split at `&&`, `||`, `;`, `|`, `&` and newlines
    /// outside quotation marks.
    private static func segments(_ command: String) -> [[String]] {
        var segments: [[String]] = [[]]
        var word = ""
        var quote: Character?
        var escaped = false
        func endWord() {
            if !word.isEmpty { segments[segments.count - 1].append(word) }
            word = ""
        }
        for character in command {
            if escaped {
                // A backslash at the end of a line continues it.
                if character.isNewline { endWord() } else { word.append(character) }
                escaped = false
            } else if character == "\\", quote != "'" {
                escaped = true
            } else if let open = quote {
                if character == open { quote = nil } else { word.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
            } else if character == "&", word.hasSuffix(">") {
                word.append(character) // 2>&1
            } else if character.isNewline || ";|&".contains(character) {
                endWord()
                segments.append([])
            } else if character.isWhitespace {
                endWord()
            } else if "(){}".contains(character), word.isEmpty {
                segments[segments.count - 1].append(String(character))
            } else {
                word.append(character)
            }
        }
        endWord()
        return segments.filter { !$0.isEmpty }
    }

    // MARK: Text

    public func text(days: Int) -> String {
        let period = "the last \(days == 1 ? "day" : "\(days) days")"
        let total = sources.reduce(0) { $0 + $1.count }
        guard total > 0 || !jobs.isEmpty else { return "No calls logged in \(period)." }
        var lines = ["\(total) call\(total == 1 ? "" : "s") in \(period): " + sources.map { "\($0.name) \($0.count)" }.joined(separator: ", ")]
        lines += Self.table("Tool", tools)
        lines += Self.table("Jobs started by", jobs)
        if !programs.isEmpty {
            lines += ["", "run_command, by program"]
            for program in programs.prefix(15) {
                lines.append("\(Self.left(program.count))  \(program.name)")
                lines += program.commands.map { "        \($0.count)x \($0.name)" }
            }
            if programs.count > 15 { lines.append("       and \(programs.count - 15) more") }
        }
        if !labels.isEmpty {
            lines += ["", "Calls by branch"]
            lines += labels.prefix(30).map { "\(Self.left($0.count))  \($0.name)" }
            if labels.count > 30 { lines.append("       and \(labels.count - 30) more") }
        }
        return lines.joined(separator: "\n")
    }

    private static func table(_ title: String, _ rows: [Timing]) -> [String] {
        guard !rows.isEmpty else { return [] }
        let width = max(title.count, rows.map(\.name.count).max() ?? 0)
        func row(_ name: String, _ cells: [String]) -> String {
            name.padding(toLength: width, withPad: " ", startingAt: 0) + cells.map { left($0, 9) }.joined()
        }
        return ["", row(title, ["count", "failed", "median", "p90"])] + rows.map {
            row($0.name, ["\($0.count)", "\(Int((Double($0.failed) / Double($0.count) * 100).rounded()))%", duration($0.medianMs), duration($0.p90Ms)])
        }
    }

    private static func left(_ count: Int) -> String { left("\(count)", 5) }

    private static func left(_ text: String, _ width: Int) -> String {
        String(repeating: " ", count: max(0, width - text.count)) + text
    }

    static func duration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms)ms" }
        if ms < 10_000 { return "\(ms / 1000).\(ms % 1000 / 100)s" }
        return JobStore.format(Double(ms) / 1000)
    }
}
