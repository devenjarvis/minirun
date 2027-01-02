import Foundation
import MiniRunKit

/// `run_tests` with `shards` or `also_schemes`: builds once, then runs the tests on several
/// simulators at the same time. `TestShards` decides who runs what, and checks nothing was lost.
extension ToolRegistry {
    /// One simulator's part of the run.
    struct ShardReport: Sendable {
        var number: Int
        var device: XcodeParsing.SimDevice
        var passed = true
        var bundles: [String] = []
        /// The bundles' tests, as xcresulttool gives them.
        var nodes: [JSONValue] = []
        /// What each xcodebuild call ran.
        var ran: [[TestShards.Test]] = []
        /// Why it failed, when the result bundle won't say: it was stopped, or never started.
        var problems: [String] = []
        /// Schemes it had to start twice (see `TestShards.simulatorWasBusy`).
        var startedAgain: [String] = []
        var seconds: TimeInterval = 0
        /// The tests Xcode says there are, for schemes this one listed after its own tests.
        var listed: [String: [TestShards.Test]] = [:]
    }

    /// Call inside `withCheckout`, with a build prepared for a simulator.
    func shardedTests(_ args: ToolArguments, prepared: PreparedBuild, sim: XcodeParsing.SimDevice, workspace: String, log: URL) async throws -> ToolResult {
        let hold = ShardHold()
        let result: Result<ToolResult, Error>
        do {
            result = .success(try await whileUsing(sim.udid) {
                try await self.buildAndShard(args, prepared: prepared, first: sim, workspace: workspace, log: log, hold: hold)
            })
        } catch {
            result = .failure(error)
        }
        await letGo(hold, asked: args.string("runtime") != nil)
        return try result.get()
    }

    private func buildAndShard(
        _ args: ToolArguments, prepared: PreparedBuild, first: XcodeParsing.SimDevice, workspace: String, log: URL, hold: ShardHold
    ) async throws -> ToolResult {
        let started = Date()
        let asked = max(1, min(TestShards.limit, args.int("shards") ?? 1))
        let divided = TestShards.divide(extraArgs: prepared.options.extraArgs)
        let only = args.strings("only_testing") + divided.only, skip = args.strings("skip_testing") + divided.skip
        var options = prepared.options
        options.extraArgs = divided.build

        // Simulators start while the build runs, and until it's done one may still come free.
        let built = Flag()
        async let others = shardSimulators(
            asked - 1, like: first, workspace: workspace, anyModel: args.string("device") == nil, until: built, hold: hold, log: log
        )
        var builds: [XcodeBuild.TestBuild], notes: [String]
        do {
            (builds, notes) = try await XcodeBuild.buildForTesting(options, alsoSchemes: args.strings("also_schemes"))
        } catch {
            built.set()
            throw error
        }
        let buildSeconds = Date().timeIntervalSince(started)
        built.set()
        let devices = [first] + (await others)
        try Task.checkCancellation()
        // A scheme that only_testing leaves nothing of isn't run at all: without a limit, all of it would.
        if !only.isEmpty { builds.removeAll { TestShards.about(only, targets: $0.targets).isEmpty } }
        if builds.isEmpty { throw ToolError(Self.noTests(only: only)) }

        let run = ShardRun(
            options: options, extraArgs: divided.test, only: only, skip: skip, builds: builds,
            deadline: started.addingTimeInterval(options.timeout), stamp: ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-"), log: log
        )
        let testing = Date()
        let timesFile = TestTimes.file(checkout: options.directory, root: config.workspaceRoot)
        var listed: [String: [TestShards.Test]] = [:]
        var plan: [[TestShards.Run]]
        if devices.count == 1 {
            // Nothing to split, so nothing to lose.
            plan = [builds.map { TestShards.Run(scheme: $0.scheme, isRest: true) }]
        } else {
            let times = TestTimes(file: timesFile)
            var tests: [TestShards.Test] = [], unknown: [XcodeBuild.TestBuild] = []
            for build in builds {
                let known = TestShards.selected(times.tests(scheme: build.scheme, targets: build.targets), only: only, skip: skip)
                if known.isEmpty { unknown.append(build) } else { tests += known }
            }
            // The first time there's nothing to split by, so Xcode is asked now instead of afterwards.
            try await withThrowingTaskGroup(of: [(String, [TestShards.Test])].self) { group in
                for (index, device) in devices.enumerated() {
                    let mine = unknown.enumerated().filter { $0.offset % devices.count == index }.map(\.element)
                    group.addTask {
                        var found: [(String, [TestShards.Test])] = []
                        for build in mine { found.append((build.scheme, try await run.list(build, on: device))) }
                        return found
                    }
                }
                for try await found in group {
                    for (scheme, all) in found {
                        listed[scheme] = all
                        tests += all
                    }
                }
            }
            plan = TestShards.plan(tests, shards: devices.count, userOnly: only)
            if plan.isEmpty { throw ToolError(Self.noTests(only: only)) }
        }

        let describe = plan.indices.map { "  \($0 + 1). \(devices[$0].name) (\(devices[$0].udid))" }.joined(separator: "\n")
        XcodeBuild.appendLog(log, "\nBuilt in \(JobStore.format(buildSeconds)). Testing on \(plan.count) simulator\(plan.count == 1 ? "" : "s"):\n\(describe)\n")
        let toList = ListQueue(devices.count == 1 ? [] : builds.filter { listed[$0.scheme] == nil })
        var reports: [ShardReport] = []
        await withTaskGroup(of: ShardReport.self) { group in
            for (index, runs) in plan.enumerated() {
                let device = devices[index]
                group.addTask { await self.runShard(index + 1, of: plan.count, runs: runs, on: device, run: run, toList: toList) }
            }
            // One at a time, so the shards' logs don't mix in the job's.
            for await report in group {
                reports.append(report)
                for path in run.logs(shard: report.number) {
                    XcodeBuild.appendLog(log, "\n===== Shard \(report.number) of \(plan.count), \(report.device.name): \(report.passed ? "passed" : "FAILED") in \(JobStore.format(report.seconds)) =====\n")
                    XcodeBuild.appendLog(log, (try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
                }
            }
        }
        try Task.checkCancellation()
        reports.sort { $0.number < $1.number }
        for report in reports { listed.merge(report.listed) { a, _ in a } }
        return await shardedResult(
            reports, builds: builds, run: run, listed: listed, split: devices.count > 1, timesFile: timesFile, asked: asked,
            buildSeconds: buildSeconds, testSeconds: Date().timeIntervalSince(testing), notes: notes + [prepared.note].compactMap { $0 }
        )
    }

    /// Runs one shard's tests. Then, on a simulator that has nothing left to do while others still test,
    /// asks Xcode which tests there are. Never throws: the others go on, and the report says what failed.
    private func runShard(_ number: Int, of count: Int, runs: [TestShards.Run], on device: XcodeParsing.SimDevice, run: ShardRun, toList: ListQueue) async -> ShardReport {
        var report = ShardReport(number: number, device: device)
        let started = Date()
        // As for a run on one simulator: before, so that what this one leaves can still be looked at.
        _ = await Task.detached { SimulatorFiles.clear(udid: device.udid) }.value
        for part in runs where !Task.isCancelled {
            guard let build = run.builds.first(where: { $0.scheme == part.scheme }) else { continue }
            do {
                let bundle = run.bundle(scheme: part.scheme, shard: number)
                var result = try await run.test(build, part: part, on: device, shard: number)
                var found = await XcodeBuild.xcresult(["get", "test-results", "tests", "--path", bundle, "--compact"])
                if !result.succeeded, !result.timedOut, !Task.isCancelled,
                   TestShards.simulatorWasBusy(output: result.stdout + result.stderr, ran: found.map { TestShards.ran($0, scheme: part.scheme) } ?? []) {
                    report.startedAgain.append(part.scheme)
                    try? FileManager.default.removeItem(atPath: bundle)
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    result = try await run.test(build, part: part, on: device, shard: number, again: true)
                    found = await XcodeBuild.xcresult(["get", "test-results", "tests", "--path", bundle, "--compact"])
                }
                if let tests = found {
                    report.bundles.append(bundle)
                    report.nodes += tests["testNodes"]?.arrayValue ?? []
                    report.ran.append(TestShards.ran(tests, scheme: part.scheme))
                } else if result.succeeded {
                    report.passed = false
                    report.problems.append("xcodebuild said \(part.scheme) passed, but left no result that can be read.")
                }
                if !result.succeeded {
                    report.passed = false
                    if result.timedOut || report.bundles.last != bundle {
                        report.problems.append(XcodeBuild.failureReport("Tests for \(part.scheme)", result: result, options: run.options))
                    }
                }
            } catch {
                report.passed = false
                report.problems.append(error.localizedDescription)
            }
        }
        await Simctl.allowAccessibility(device.udid)
        report.seconds = Date().timeIntervalSince(started)
        while !Task.isCancelled, let build = await toList.next() {
            do {
                report.listed[build.scheme] = try await run.list(build, on: device)
            } catch {
                XcodeBuild.appendLog(run.logFile(shard: number, what: "list-\(build.scheme)"), "\n\(error.localizedDescription)\n")
            }
        }
        return report
    }

    private func shardedResult(
        _ reports: [ShardReport], builds: [XcodeBuild.TestBuild], run: ShardRun, listed: [String: [TestShards.Test]], split: Bool, timesFile: String, asked: Int,
        buildSeconds: TimeInterval, testSeconds: TimeInterval, notes: [String]
    ) async -> ToolResult {
        var passed = reports.allSatisfy(\.passed)
        var problems = reports.flatMap { report in report.problems.map { "✗ Shard \(report.number) (\(report.device.name), \(report.device.udid)): \($0)" } }
        let bundles = reports.flatMap(\.bundles)
        let ran = reports.flatMap(\.ran)

        // One result for everything.
        var bundle = bundles.first
        if bundles.count > 1 {
            let merged = run.bundle(scheme: builds.map(\.scheme).joined(separator: "+"), shard: nil)
            let result = try? await Shell.run("/usr/bin/xcrun", ["xcresulttool", "merge"] + bundles + ["--output-path", merged], timeout: 300)
            bundle = result?.succeeded == true ? merged : nil
            if bundle == nil { XcodeBuild.appendLog(run.log, "\nCouldn't merge the shards' results: \(result?.tail(1000) ?? "xcresulttool didn't start")\n") }
        }
        // A merged bundle counts every test, but lists only one scheme's.
        let tests: JSONValue = ["testNodes": .array(reports.flatMap(\.nodes))]
        var summary = ""
        for path in bundle.map({ [$0] }) ?? bundles {
            let totals = await XcodeBuild.xcresult(["get", "test-results", "summary", "--path", path, "--compact"])
            summary += (summary.isEmpty ? "" : "\n") + TestReport.text(summary: totals, tests: bundle == nil ? nil : tests)
        }

        // What ran against what there is. xcodebuild doesn't say when it was asked for a test it couldn't find.
        var checked = ""
        let count = Set(ran.flatMap { $0 }.map { $0.scheme + "/" + $0.id }).count
        if split {
            let missing = builds.map(\.scheme).filter { listed[$0] == nil }
            if !missing.isEmpty {
                passed = false
                problems.append("✗ Xcode couldn't list the tests in \(missing.joined(separator: ", ")), so there's no telling whether all of them ran. The log says why.")
            }
            let all = listed.values.flatMap { $0 }
            let found = TestShards.check(listed: all, ran: ran)
            if !found.lost.isEmpty {
                passed = false
                let some = found.lost.prefix(20).joined(separator: ", ") + (found.lost.count > 20 ? " and \(found.lost.count - 20) more" : "")
                problems.append("✗ \(found.lost.count) of \(all.count) tests didn't run: \(some)")
            }
            if missing.isEmpty, found.lost.isEmpty { checked = "All \(all.count) tests Xcode lists for this build ran." }
            if !found.twice.isEmpty { checked += (checked.isEmpty ? "" : " ") + "\(found.twice.count) ran on more than one simulator: \(found.twice.prefix(5).joined(separator: ", "))." }
        }
        let unmatched = passed ? TestShards.unmatched(only: run.only, listed: ran.flatMap { $0 }) : []
        if count > 0, !unmatched.isEmpty {
            passed = false
            problems.append("✗ No test matches only_testing \(unmatched.joined(separator: ", ")).")
        }
        if count == 0, passed {
            passed = false
            problems.append("✗ " + Self.noTests(only: run.only))
        }

        // For the next run's split.
        if split || run.only.isEmpty {
            var times = TestTimes(file: timesFile)
            for build in builds {
                let mine = ran.flatMap { $0 }.filter { $0.scheme == build.scheme }
                let complete = reports.allSatisfy(\.passed) && run.only.isEmpty && run.skip.isEmpty
                if !mine.isEmpty { times.record(mine, scheme: build.scheme, complete: complete) }
            }
            do { try times.write(file: timesFile) } catch { XcodeBuild.appendLog(run.log, "\nCouldn't keep the tests' times: \(error.localizedDescription)\n") }
        }

        let schemes = builds.map(\.scheme).joined(separator: " and ")
        var lines = ["Scheme\(builds.count == 1 ? "" : "s") \(schemes): \(passed ? "passed" : "FAILED") on \(reports.count) simulator\(reports.count == 1 ? "" : "s")"]
        lines += problems
        // Every test that ran can have passed in a run that failed.
        if !passed, summary.hasPrefix("Result: Passed — ") { summary = "Of the tests that ran: " + summary.dropFirst("Result: Passed — ".count) }
        if !summary.isEmpty { lines.append(summary) }
        lines.append("Built once in \(JobStore.format(buildSeconds)), tested in \(JobStore.format(testSeconds)):")
        lines += reports.map { report in
            "  \(report.number). \(report.device.name) (\(report.device.runtimeName), \(report.device.udid)): \(report.ran.reduce(0) { $0 + $1.count }) tests in \(JobStore.format(report.seconds))\(report.passed ? "" : ", FAILED")"
        }
        for report in reports where !report.startedAgain.isEmpty {
            lines.append("Shard \(report.number) had to start \(report.startedAgain.joined(separator: " and ")) twice: the simulator was still replacing the app, and no test had run.")
        }
        if reports.count < asked { lines.append("You asked for \(asked) shards. There was room or work for \(reports.count).") }
        if !checked.isEmpty { lines.append(checked) }
        lines.append("Result bundle\(bundle == nil && bundles.count > 1 ? "s" : ""): " + (bundle.map { [$0] } ?? bundles).joined(separator: ", "))
        lines.append("Log: \(run.log.path)")
        var pictures: [ToolContent] = []
        for path in passed ? [] : bundles where pictures.isEmpty { pictures = await testPictures(resultBundle: path, log: run.log) }
        // The merged one has everything. After a failure the shards' stay: xcresulttool finds tests in them more easily.
        if passed, bundle != nil, bundles.count > 1 { for path in bundles { try? FileManager.default.removeItem(atPath: path) } }
        return ToolResult([.text((lines + notes).joined(separator: "\n"))] + pictures, isError: !passed)
    }

    private static func noTests(only: [String]) -> String {
        "There are no tests to run" + (only.isEmpty ? "." : " that match only_testing \(only.joined(separator: ", ")).")
    }

    // MARK: Simulators

    /// "you/app@main shard 2". A CI workspace's is CI's too (`SimulatorClaim.isCI`).
    static func shardLabel(_ workspace: String, _ number: Int) -> String { "\(workspace) shard \(number)" }

    /// Up to `count` more simulators, each reserved and marked busy, and booted. Never waits for other
    /// work to finish: it takes what there is room for, until `built`, so a busy Mac gets fewer shards and
    /// two sharded runs can't each wait for what the other holds.
    private func shardSimulators(
        _ count: Int, like first: XcodeParsing.SimDevice, workspace: String, anyModel: Bool, until built: Flag, hold: ShardHold, log: URL
    ) async -> [XcodeParsing.SimDevice] {
        var found: [(allocation: Allocation, cleanup: SimulatorHandOver.Cleanup?)] = []
        while found.count < count, !Task.isCancelled {
            let last = built.isSet
            let label = Self.shardLabel(workspace, found.count + 2)
            do {
                if let next = try await spareSimulator(like: first, label: label, anyModel: anyModel, hold: hold) {
                    found.append(next)
                    continue
                }
            } catch {
                XcodeBuild.appendLog(log, "Couldn't get a simulator for another shard: \(error.localizedDescription)\n")
                break
            }
            if last { break }
            for _ in 0..<Int(Self.simulatorPollSeconds) where !built.isSet { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        // A new simulator's first boot can take minutes, which is longer than it would save.
        var ready: [XcodeParsing.SimDevice] = []
        var deadline: Date?
        for (allocation, cleanup) in found {
            let udid = allocation.device.udid
            while await boots.isBooting(udid), !Task.isCancelled {
                if built.isSet, deadline == nil { deadline = Date().addingTimeInterval(Self.shardBootSeconds) }
                if let deadline, Date() > deadline { break }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            guard !Task.isCancelled else { break }
            guard !(await boots.isBooting(udid)), let device = try? await allocation.ready() else {
                XcodeBuild.appendLog(log, "\(allocation.device.name) (\(udid)) didn't start in time, so there's one shard fewer.\n")
                continue
            }
            if let cleanup { _ = await clearSession(udid, cleanup) }
            ready.append(device)
        }
        return ready
    }

    /// How long after the build a simulator may still be starting.
    private static let shardBootSeconds: TimeInterval = 30

    private func spareSimulator(
        like first: XcodeParsing.SimDevice, label: String, anyModel: Bool, hold: ShardHold
    ) async throws -> (allocation: Allocation, cleanup: SimulatorHandOver.Cleanup?)? {
        try await allocation.withLock("simulators") { () async throws -> (allocation: Allocation, cleanup: SimulatorHandOver.Cleanup?)? in
            let (all, current) = try await simulators()
            guard let choice = SimulatorPicker.spare(
                like: first, label: label, anyModel: anyModel, devices: all, claims: current,
                maxBooted: config.maxBootedSimulators, busy: await busySimulators()
            ) else { return nil }
            let allocated = try await realize(choice, boot: true)
            let udid = allocated.device.udid
            let cleanup = SimulatorHandOver.cleanup(previous: await claims.claim(udid), to: label)
            await claims.reserve(udid, for: label)
            // Here, under the lock, and until `letGo`: nobody can take it in between.
            await activity.begin(udid)
            await hold.add(udid, label: label, started: allocated.boot != nil)
            return (allocated, cleanup)
        }
    }

    /// Ends the shards' reservations, whether the run finished, failed or was cancelled. The simulators
    /// stay booted for the next job, except those started for an iOS version the job asked for (see
    /// `withoutLeavingGuests`).
    private func letGo(_ hold: ShardHold, asked runtime: Bool) async {
        for held in await hold.all {
            await activity.end(held.udid)
            await claims.touch(held.udid)
            if runtime, held.started {
                // Not in this task: if the job was cancelled, its commands would be stopped too.
                await Task.detached { await self.shutDownGuest(held.udid, workspace: held.label) }.value
            } else {
                await releaseCI(held.label, finished: Date())
            }
        }
    }
}

/// The simulators a sharded run holds besides its first.
actor ShardHold {
    private(set) var all: [(udid: String, label: String, started: Bool)] = []
    func add(_ udid: String, label: String, started: Bool) { all.append((udid, label, started)) }
}

/// Schemes whose tests still have to be listed: each goes to the next simulator with nothing to do.
private actor ListQueue {
    private var builds: [XcodeBuild.TestBuild]
    init(_ builds: [XcodeBuild.TestBuild]) { self.builds = builds }
    func next() -> XcodeBuild.TestBuild? { builds.isEmpty ? nil : builds.removeFirst() }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

/// What the shards of one run share, and where each keeps its own files.
private struct ShardRun: Sendable {
    var options: XcodeBuild.Options
    /// The caller's extra arguments for testing.
    var extraArgs: [String]
    var only: [String]
    var skip: [String]
    var builds: [XcodeBuild.TestBuild]
    var deadline: Date
    var stamp: String
    var log: URL

    func bundle(scheme: String, shard: Int?) -> String {
        options.directory + "/.minirun/results/\(scheme)-\(stamp)\(shard.map { "-shard\($0)" } ?? "").xcresult"
    }

    /// Next to the job's log: shards start together, and would mix in one file.
    func logFile(shard: Int, what: String) -> URL {
        URL(fileURLWithPath: log.deletingPathExtension().path + "-shard\(shard)-\(what).log")
    }

    private static let again = "-again"

    func logs(shard: Int) -> [String] {
        builds.flatMap { [logFile(shard: shard, what: $0.scheme), logFile(shard: shard, what: $0.scheme + Self.again), logFile(shard: shard, what: "list-\($0.scheme)")] }
            .map(\.path).filter { FileManager.default.fileExists(atPath: $0) }
    }

    private func arguments(_ build: XcodeBuild.TestBuild, on device: XcodeParsing.SimDevice) -> [String] {
        ["xcodebuild", "test-without-building", "-xctestrun", build.xctestrun, "-destination", BuildPlatform.ios.destination(udid: device.udid)]
    }

    func test(_ build: XcodeBuild.TestBuild, part: TestShards.Run, on device: XcodeParsing.SimDevice, shard: Int, again: Bool = false) async throws -> ShellResult {
        let file = logFile(shard: shard, what: part.scheme + (again ? Self.again : ""))
        let argv = arguments(build, on: device) + ["-resultBundlePath", bundle(scheme: part.scheme, shard: shard)]
            + part.flags(userOnly: TestShards.about(only, targets: build.targets), userSkip: TestShards.about(skip, targets: build.targets)) + XcodeBuild.testDefaults(extraArgs: extraArgs) + extraArgs
        XcodeBuild.appendLog(file, "$ xcrun " + argv.joined(separator: " ") + "\n")
        return try await Shell.run(
            "/usr/bin/xcrun", argv, cwd: options.directory, timeout: max(60, deadline.timeIntervalSinceNow), stallTimeout: options.stallTimeout, logURL: file
        )
    }

    /// The tests Xcode would run without any split. Once more if it fails: it opens the app to ask it.
    func list(_ build: XcodeBuild.TestBuild, on device: XcodeParsing.SimDevice) async throws -> [TestShards.Test] {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-tests-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: output) }
        var problem = ""
        for _ in 1...2 {
            try Task.checkCancellation()
            try? FileManager.default.removeItem(at: output)
            let result = try await Shell.run(
                "/usr/bin/xcrun",
                arguments(build, on: device) + ["-enumerate-tests", "-test-enumeration-style", "flat", "-test-enumeration-format", "json", "-test-enumeration-output-path", output.path]
                    + TestShards.Run(scheme: build.scheme, isRest: true)
                        .flags(userOnly: TestShards.about(only, targets: build.targets), userSkip: TestShards.about(skip, targets: build.targets)),
                cwd: options.directory, timeout: 180
            )
            do {
                guard result.succeeded else { throw ToolError(result.tail(1500)) }
                return try TestShards.listed(JSONValue.parse(Data(contentsOf: output))).map { TestShards.Test(scheme: build.scheme, id: $0) }
            } catch {
                problem = error.localizedDescription
            }
        }
        throw ToolError("Couldn't list the tests in \(build.scheme): \(problem)")
    }
}
