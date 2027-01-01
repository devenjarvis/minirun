import XCTest
@testable import MiniRunKit

final class CallLogTests: XCTestCase {
    let started = Date(timeIntervalSince1970: 1_800_000_000)
    private var folder: URL!

    override func setUp() {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-calls-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
    }

    func entry(
        _ tool: String, _ arguments: JSONValue = [:], result: ToolResult = .text("ok"), source: CallSource = .agent,
        reservedFor: String? = nil, ms: Int = 1500, after: TimeInterval = 0
    ) -> CallLogEntry {
        let start = started.addingTimeInterval(after)
        return CallLogEntry(
            tool: tool, arguments: arguments, result: result, source: source, reservedFor: reservedFor,
            config: MiniRunConfig(), started: start, ended: start.addingTimeInterval(Double(ms) / 1000)
        )
    }

    func json(_ entry: CallLogEntry) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(entry), as: UTF8.self)
    }

    // MARK: Entries

    func testACall() {
        let call = entry("build", ["repo": "you/app", "ref": "fix", "scheme": "App", "wait_seconds": 45])
        XCTAssertEqual(call.at, "2027-01-15T08:00:00.000Z")
        XCTAssertEqual(call.event, .call)
        XCTAssertEqual(call.tool, "build")
        XCTAssertEqual(call.label, "you/app@fix")
        XCTAssertEqual(call.ms, 1500)
        XCTAssertFalse(call.failed)
        XCTAssertNil(call.error)
        XCTAssertEqual(call.args, ["repo": "you/app", "ref": "fix", "scheme": "App", "wait_seconds": 45])
        XCTAssertNil(call.hidden)
    }

    func testLabels() {
        XCTAssertEqual(entry("build", ["repo": "https://github.com/you/app.git", "ref": "fix"]).label, "you/app@fix")
        XCTAssertEqual(entry("boot_simulator", ["label": "you/app@fix"]).label, "you/app@fix")
        // What the device is reserved for joins a tap to its branch; the tap's own label is screen text.
        let tap = entry("tap", ["device": "AAAA-1", "label": "Log in"], reservedFor: "you/app@fix")
        XCTAssertEqual(tap.label, "you/app@fix")
        XCTAssertEqual(tap.device, "AAAA-1")
        XCTAssertNil(entry("tap", ["label": "Log in"]).label)
        // The call's own repo wins.
        XCTAssertEqual(entry("run_tests", ["repo": "you/app", "ref": "b", "device": "AAAA-1"], reservedFor: "you/app@a").label, "you/app@b")
    }

    func testJobs() async throws {
        let ended = Ended()
        let store = JobStore(onEnd: { ended.add(CallLogEntry($0)) })
        let good = await CallSource.$current.withValue(.ci) { await store.start(title: "build you/app@fix", logPath: nil) { .text("ok") } }
        _ = await store.wait(good, seconds: 5)
        let bad = await store.start(title: "tests you/app@fix", logPath: nil) { .error("secret") }
        _ = await store.wait(bad, seconds: 5)
        let stopped = await store.start(title: "$ sleep 60", logPath: nil) {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            return .text("ok")
        }
        try await store.cancel(stopped)
        // Its task still unwinds; that isn't a second end.
        try await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(ended.all.map(\.job), [good, bad, stopped])
        XCTAssertEqual(ended.all.map(\.status), ["succeeded", "failed", "cancelled"])
        XCTAssertEqual(ended.all.map(\.failed), [false, true, false])
        XCTAssertEqual(ended.all.map(\.source), [.ci, .agent, .agent])
        XCTAssertEqual(ended.all.map(\.title), ["build you/app@fix", "tests you/app@fix", "$ sleep 60"])
        XCTAssertEqual(Set(ended.all.map(\.event)), [.job])
    }

    private final class Ended: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [CallLogEntry] = []
        func add(_ entry: CallLogEntry) { lock.withLock { entries.append(entry) } }
        var all: [CallLogEntry] { lock.withLock { entries } }
    }

    // MARK: Redaction

    /// Each of these arguments may hold a secret, so "hunter2" must not be anywhere in the line,
    /// whether the call worked or failed with an error that repeats it.
    func testSecretArgumentsAreLoggedByNameOnly() throws {
        let calls: [(String, [String: JSONValue], hidden: [String])] = [
            ("type_text", ["text": "hunter2", "submit": true], ["text"]),
            ("set_pasteboard", ["text": "hunter2"], ["text"]),
            ("tap", ["value": "hunter2"], ["value"]),
            ("tap", ["label": "hunter2"], ["label"]),
            ("tap", ["id": "hunter2", "window": "hunter2"], ["id", "window"]),
            ("press_key", ["key": "hunter2"], ["key"]),
            ("press_menu_item", ["path": ["File", "hunter2"]], ["path"]),
            ("press_menu_item", ["path": "hunter2"], ["path"]),
            ("launch_app", ["arguments": ["-token", "hunter2"], "environment": ["TOKEN": "hunter2"], "bundle_id": "com.you.app"], ["arguments", "environment"]),
            ("build_and_run", ["launch_arguments": ["hunter2"], "extra_args": ["KEY=hunter2"]], ["extra_args", "launch_arguments"]),
            ("screenshot", ["caption": "hunter2", "share": true], ["caption"]),
            ("app_logs", ["contains": "hunter2"], ["contains"]),
            ("some_new_tool", ["command": "hunter2", "label": "hunter2", "url": ["hunter2"], "steps": "hunter2"], ["command", "label", "steps", "url"]),
            // The wrong type for an allowed argument.
            ("tap", ["device": ["a": "hunter2"]], ["device"]),
            ("run_tests", ["filter": [["hunter2"]]], ["filter"]),
        ]
        for (tool, arguments, hidden) in calls {
            for result in [ToolResult.text("hunter2"), .error("No luck with hunter2 or HUNTER2, sorry.")] {
                let call = entry(tool, .object(arguments), result: result)
                XCTAssertEqual(call.hidden, hidden, tool)
                XCTAssertNil(try json(call).range(of: "hunter2", options: .caseInsensitive), tool)
                if result.isError { XCTAssertEqual(call.error, "No luck with … or …, sorry.", tool) }
            }
        }
    }

    func testNamesThatArentNames() throws {
        let call = entry("hunter2 is my password", ["hunter2 again": 1, "pässword": 1])
        XCTAssertEqual(call.tool, "?")
        XCTAssertEqual(call.hidden, ["?", "?"])
    }

    func testCoordinatesAreHidden() {
        let call = entry("tap", ["x": 120, "y": 640.5, "screenshot": true], result: .error("(120, 640) is outside window 1."))
        XCTAssertEqual(call.args, ["screenshot": true])
        XCTAssertEqual(call.hidden, ["x", "y"])
        XCTAssertEqual(call.error, "(…, 640) is outside window 1.")
        // Far beyond an Int64.
        XCTAssertEqual(entry("tap", ["x": 1e300], result: .error("no")).hidden, ["x"])
    }

    func testCommandsAreLoggedInFull() {
        let command = "cd App && TOKEN=x swift test --filter \"A b\"\ngit log"
        XCTAssertEqual(entry("run_command", ["command": .string(command)]).args?["command"], .string(command))
        let long = String(repeating: "x", count: 20_000)
        XCTAssertEqual(entry("run_command", ["command": .string(long)]).args?["command"]?.stringValue?.count, CallRedaction.commandLimit + 1)
    }

    func testURLs() {
        let cases = [
            "https://example.com/a/b": "https://example.com/a/b",
            "https://example.com/a?token=hunter2&x=1": "https://example.com/a?…",
            "https://example.com/a#access_token=hunter2": "https://example.com/a?…",
            "https://me:hunter2@example.com/a?b": "https://example.com/a?…",
            "https://me:hunter2@example.com": "https://example.com",
            "myapp://open/item@2?code=hunter2": "myapp://open/item@2?…",
            "tel:5551234": "tel:…",
            "data:text/plain,hunter2": "data:…",
        ]
        for (raw, shown) in cases {
            let call = entry("open_url", ["url": .string(raw)], result: .error("simctl openurl AAAA \(raw) exited with code 1:\nmore"))
            XCTAssertEqual(call.args?["url"], .string(shown))
            XCTAssertEqual(call.error, "simctl openurl AAAA \(shown) exited with code 1:")
        }
        // A token in a clone URL, which git repeats.
        let clone = entry("sync_repo", ["repo": "https://x:hunter2@github.com/you/app"], result: .error("fatal: can't read https://x:hunter2@github.com/you/app.git/info"))
        XCTAssertEqual(clone.args?["repo"], "https://github.com/you/app")
        XCTAssertEqual(clone.label, "you/app")
        XCTAssertEqual(clone.error, "fatal: can't read https://github.com/you/app.git/info")
        XCTAssertEqual(entry("sync_repo", ["repo": "git@github.com:you/app.git"]).args?["repo"], "git@github.com:you/app.git")
    }

    func testStepsKeepOnlyTheirActions() throws {
        let steps: JSONValue = [
            ["action": "tap", "target": "hunter2"],
            ["action": "type_text", "text": "hunter2", "nested": ["deep": ["hunter2"]]],
            ["action": "hunter2 typed in the wrong place"],
            ["target": "hunter2"],
            "hunter2",
        ]
        let call = entry("run_steps", ["device": "AAAA-1", "steps": steps], result: .error("Step 1 (tap hunter2) failed."))
        XCTAssertEqual(call.args?["steps"], ["count": 5, "actions": ["tap", "type_text", "?", "?", "?"]])
        XCTAssertEqual(call.error, "Step 1 (tap …) failed.")
        XCTAssertNil(try json(call).range(of: "hunter2"))
    }

    /// Errors quote what's on the screen, which isn't in the arguments.
    func testQuotedTextIsCutFromErrors() {
        func error(_ text: String, _ arguments: JSONValue = [:]) -> String? { entry("tap", arguments, result: .error(text)).error }
        XCTAssertEqual(error("No element with label \"Bob\" in window 1 (\"Bob's letter\"). Call describe_ui."), "No element with label …). Call describe_ui.")
        XCTAssertEqual(error("No accessibility element matched label 'Bob's \"big\" day'. It isn't there."), "No accessibility element matched label …. It isn't there.")
        XCTAssertEqual(error("Found Button “Delete Bob”, but it's disabled."), "Found Button …, but it's disabled.")
        XCTAssertEqual(error("No element with label \"Bob\nSmith\" here."), "No element with label …")
        XCTAssertEqual(error("The app isn't running. Can't tap."), "The app isn't running. Can't tap.")
    }

    func testPartsOfHiddenText() {
        func error(_ text: String, _ arguments: JSONValue) -> String? { entry("press_key", arguments, result: .error(text)).error }
        XCTAssertEqual(error("Unknown key hunter in cmd+hunter.", ["key": "cmd+hunter"]), "Unknown key … in ….")
        XCTAssertEqual(error("Can't type second line here", ["text": "first\nsecond line\n"]), "Can't type … here")
        XCTAssertEqual(error("Can't type a in a word", ["text": "a"]), "Can't type … in … word")
        XCTAssertEqual(error("Can't type (.*) $1", ["text": "(.*)"]), "Can't type … $1")
    }

    func testErrorsOfJobsAndLongErrors() {
        let job = JobStore.Job(id: "job_1", title: "$ make", startedAt: started, finishedAt: started, status: .failed)
        let result = ToolResult([.text("[job_1] $ make: failed in 3s"), .text("exit 2\nhunter2")], isError: true, job: JobInfo(job))
        let call = entry("run_command", ["command": "make"], result: result)
        XCTAssertEqual(call.error, "exit 2")
        XCTAssertEqual(call.job, "job_1")
        XCTAssertEqual(entry("get_job", ["job_id": "job_2"]).job, "job_2")
        XCTAssertEqual(entry("tap", result: .error(String(repeating: "x", count: 900))).error?.count, 201)
        XCTAssertEqual(entry("tap", result: .error("")).error, "")
    }

    // MARK: The file

    func testWritesPrivateLines() throws {
        let url = folder.appendingPathComponent("logs/calls.jsonl")
        let log = CallLog(url: url)
        let first = entry("run_command", ["command": "a\nb"]), second = entry("tap", after: 1)
        log.append(first)
        log.append(second)
        log.flush()
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8).split(separator: "\n").count, 2)
        XCTAssertEqual(CallLog.read(url, since: started).map(\.entry), [first, second])
        XCTAssertEqual(CallLog.read(url, since: started.addingTimeInterval(0.5)).map(\.entry), [second])
    }

    func testClosesAFileOthersCanRead() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("calls.jsonl")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data("not json\n".utf8), attributes: [.posixPermissions: 0o644]))
        let log = CallLog(url: url)
        log.append(entry("tap"))
        log.flush()
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        XCTAssertEqual(CallLog.read(url, since: started).count, 1)
    }

    func testRotates() throws {
        let url = folder.appendingPathComponent("calls.jsonl")
        let log = CallLog(url: url, limit: 2000)
        for index in 0..<100 { log.append(entry("tap", after: Double(index))) }
        log.flush()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["calls.1.jsonl", "calls.jsonl"])
        for file in [url, CallLog.previous(url)] { XCTAssertLessThanOrEqual(try Data(contentsOf: file).count, 2000) }
        let kept = CallLog.read(url, since: started).map(\.entry.at)
        XCTAssertGreaterThan(kept.count, 10)
        XCTAssertEqual(kept, (100 - kept.count..<100).map { CallLogEntry.stamp(started.addingTimeInterval(Double($0))) })
    }

    /// `minirun serve` and `minirun call` write to one file, and either may rotate it.
    func testTwoWritersLoseNothing() throws {
        let url = folder.appendingPathComponent("calls.jsonl")
        // Room for everything in the two files: it rotates once.
        let size = try json(entry("tap", after: 1)).utf8.count + 1
        let logs = [CallLog(url: url, limit: size * 250), CallLog(url: url, limit: size * 250)]
        DispatchQueue.concurrentPerform(iterations: 400) { index in
            logs[index % 2].append(entry("tap", after: Double(index)))
        }
        logs.forEach { $0.flush() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: CallLog.previous(url).path))
        XCTAssertEqual(Set(CallLog.read(url, since: started).map(\.entry.at)).count, 400)
    }

    func testAFailedWriteIsIgnored() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("file")
        try Data().write(to: file)
        let log = CallLog(url: file.appendingPathComponent("calls.jsonl"))
        log.append(entry("tap"))
        log.flush()
        XCTAssertTrue(CallLog.read(file.appendingPathComponent("calls.jsonl"), since: started).isEmpty)
    }

    // MARK: Summary

    func testSummary() {
        func running(_ id: String) -> JobInfo {
            JobInfo(JobStore.Job(id: id, title: "t", startedAt: started, status: .running))
        }
        var job = JobStore.Job(id: "job_1", title: "build you/app@fix", startedAt: started, finishedAt: started.addingTimeInterval(125), status: .failed)
        job.source = .ci
        let entries = [
            // Logged before the call that started it.
            CallLogEntry(job),
            entry("build", ["repo": "you/app", "ref": "fix"], result: ToolResult([.text("still running")], job: running("job_1")), source: .ci, ms: 45_000),
            entry("get_job", ["job_id": "job_1"]),
            entry("tap", reservedFor: "you/app@fix", ms: 100),
            entry("tap", result: .error("no"), ms: 200),
            entry("tap", ms: 300),
            entry("run_command", ["command": "git log"]),
            entry("run_command", ["command": "cd App && git  log"]),
            entry("run_command", ["command": "git log"]),
            entry("run_command", ["command": "swift --version", "repo": "you/other"]),
        ]
        let summary = CallLogSummary(entries)
        XCTAssertEqual(summary.sources, [.init(name: "agent", count: 8), .init(name: "ci", count: 1)])
        XCTAssertEqual(summary.tools.map(\.name), ["run_command", "tap", "build", "get_job"])
        XCTAssertEqual(summary.tools[1].failed, 1)
        XCTAssertEqual(summary.tools[1].medianMs, 200)
        XCTAssertEqual(summary.tools[1].p90Ms, 300)
        XCTAssertEqual(summary.jobs.map(\.name), ["build"])
        XCTAssertEqual(summary.jobs[0].failed, 1)
        XCTAssertEqual(summary.programs.map(\.name), ["git", "swift"])
        XCTAssertEqual(summary.programs[0].commands, [.init(name: "git log", count: 2), .init(name: "cd App && git log", count: 1)])
        XCTAssertEqual(summary.labels, [.init(name: "you/app@fix", count: 3), .init(name: "you/other", count: 1)])

        let text = summary.text(days: 7)
        XCTAssertTrue(text.hasPrefix("9 calls in the last 7 days: agent 8, ci 1\n"), text)
        let rows = text.split(separator: "\n").map { $0.split(separator: " ").joined(separator: " ") }
        XCTAssertTrue(rows.contains("tap 3 33% 200ms 300ms"), text)
        XCTAssertTrue(rows.contains("build 1 100% 2m 5s 2m 5s"), text)
        XCTAssertTrue(text.contains("    3  git\n        2x git log\n"), text)
        XCTAssertEqual(CallLogSummary([]).text(days: 1), "No calls logged in the last day.")
    }

    func testPercentiles() {
        XCTAssertEqual(CallLogSummary.percentile([], 50), 0)
        XCTAssertEqual(CallLogSummary.percentile([7], 90), 7)
        XCTAssertEqual(CallLogSummary.percentile(Array(1...10), 50), 5)
        XCTAssertEqual(CallLogSummary.percentile(Array(1...10), 90), 9)
    }

    func testPrograms() {
        let cases = [
            "git log --oneline | head": "git",
            "cd App && swift build 2>&1 | tail -5": "swift",
            "cd App 2>&1; git status": "git",
            "FOO=1 /usr/bin/xcrun simctl list": "xcrun",
            "export A='x; y' && sudo ./scripts/fix.sh": "fix.sh",
            "# look around\nls -la": "ls",
            "for f in *.swift; do wc -l $f; done": "wc",
            "if grep -q x y; then echo yes; fi": "grep",
            "(cd App && make)": "make",
            "swift \\\n  test": "swift",
            "echo hi": "echo",
            "\"/Applications/My App/tool\" x": "tool",
            "   ": "?",
            "'unclosed": "unclosed",
        ]
        for (command, program) in cases { XCTAssertEqual(CallLogSummary.program(command), program, command) }
    }
}
