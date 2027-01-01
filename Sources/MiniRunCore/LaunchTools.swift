import Darwin
import Foundation
import MiniRunKit
import MiniRunSim

/// check_launch: `minirun ci launch`. Builds an app, opens it on a simulator and says whether it
/// came up and stayed up.
extension ToolRegistry {
    func registerLaunchCheck() {
        let source = Self.sourceProperties
        registerUnlisted(ToolDefinition(
            name: "check_launch",
            description: "For minirun ci launch: build an iOS app, install it on a simulator without its earlier data, launch it, and fail if it doesn't open or stay up.",
            properties: source.merging(Self.deviceProperty) { a, _ in a }.merging(Self.waitProperty) { a, _ in a }.merging([
                "configuration": Schema.string("Build configuration (default Debug)."),
                "extra_args": Schema.stringArray("Extra xcodebuild arguments."),
                "runtime": Schema.string("The iOS version to use, e.g. 26.0, or 26 for any 26."),
                "launch_arguments": Schema.stringArray("Arguments passed to the app at launch."),
                "expect": Schema.stringArray("Ids, labels or values of elements that have to come up."),
                "expect_timeout_seconds": Schema.number("How long they may take (default 30).", minimum: 1, maximum: LaunchCheck.maxTimeout),
                "settle_seconds": Schema.number("How long the app has to stay up after that (default 5).", minimum: 1, maximum: LaunchCheck.maxSettle),
                "update_from": Schema.string("An older commit (SHA): open its build first, then install the new one over it and open that."),
                "expect_old": Schema.stringArray("What the older build has to show (default: the same)."),
                "hook": Schema.boolean("Wait for minirun ci to run its hook before and after each opening."),
                "timeout_seconds": Schema.integer("Stop the build after this long (default 3600).", minimum: 60, maximum: 7200),
                "stall_seconds": Schema.integer("Stop the build if it prints nothing for this long (default 900).", minimum: 60, maximum: 3600),
            ]) { a, _ in a }
        )) { [self] args in
            let workspace = try workspaceLabel(args)
            if MacAppID.isMacDevice(args.string("device")) || (args.string("platform") ?? "ios") != "ios" {
                throw ToolError("The launch check opens iOS apps on a simulator only.")
            }
            let check = LaunchCheck(
                expect: args.strings("expect"),
                timeout: min(LaunchCheck.maxTimeout, args.double("expect_timeout_seconds") ?? LaunchCheck.defaultTimeout),
                settle: min(LaunchCheck.maxSettle, args.double("settle_seconds") ?? LaunchCheck.defaultSettle)
            )
            let updateFrom = args.string("update_from")
            if let updateFrom {
                guard CIRun.isCommit(updateFrom) else { throw ToolError("update_from must be a commit SHA (hex), not \(updateFrom).") }
                guard args.string("repo") != nil, args.string("ref") != nil else { throw ToolError("update_from needs repo and ref, to check out both commits.") }
            }
            // Its own name also for two in the same second: the log is what a hook's answer goes by.
            let log = newLogURL("launch-" + UUID().uuidString.prefix(8).lowercased())
            return await runAsJob(args, title: "launch check \(workspace)", log: log) { [self] in try await releasingCI(workspace) {
                let booted = Set(try await simulators().devices.filter(\.isBooted).map(\.udid))
                // onlyOwn: this deletes the app and its data on it.
                let (sim, note) = try await workspaceDevice(args, workspace: workspace, onlyOwn: true, waiting: { XcodeBuild.appendLog(log, $0) })
                if let runtime = args.string("runtime"), !SimulatorPicker.runs(runtime, on: sim) {
                    throw ToolError("\(sim.name) runs \(sim.runtimeName), not iOS \(runtime). Leave device out, or name one that does.")
                }
                // Left running, one with an iOS version this job asked for would be handed to the
                // next build that asked for none.
                let isGuest = args.string("runtime") != nil && !booted.contains(sim.udid)
                let result: Result<ToolResult, Error>
                do { result = .success(try await launchCheck(args, workspace: workspace, on: (sim, note), check: check, log: log)) } catch { result = .failure(error) }
                if isGuest { await Task.detached { [self] in await shutDownGuest(sim.udid, workspace: workspace) }.value }
                return try result.get()
            } }
        }
    }

    private func launchCheck(_ args: ToolArguments, workspace: String, on early: EarlySimulator, check: LaunchCheck, log: URL) async throws -> ToolResult {
        let (sim, note) = early
        let updateFrom = args.string("update_from")
        // The checkout is held to the end, hooks and all: another job of the same branch has the
        // same simulator, and would replace the app in the middle of this.
        return try await whileUsing(sim.udid) { try await withCheckout(args, log: log) { () async throws -> ToolResult in
            let place = "\(sim.name) (\(sim.runtimeName), \(sim.udid))"
            let arguments = args.strings("launch_arguments"), hook = args.bool("hook") == true
            var lines: [String] = []
            var old: (bundle: String, commit: String)?
            if let updateFrom {
                var older = args.raw
                older["commit"] = .string(updateFrom)
                var check = check
                if args.raw["expect_old"] != nil { check.expect = args.strings("expect_old") }
                let (_, bundle, commit) = try await installForLaunch(ToolArguments(.object(older)), workspace: workspace, on: (sim, note), log: log, fresh: true)
                old = (bundle, commit)
                if hook { try await runHook(.oldInstalled, bundle, on: sim, log: log) }
                let report = try await openAndCheck(bundle, on: sim, arguments: arguments, check: check, log: log)
                lines.append("The older build (\(updateFrom.prefix(10))): \(report.opened ? "opened" : "FAILED")\n\(report.text)")
                guard report.opened else { return .error("\(bundle) on \(place)\n" + lines.joined(separator: "\n")) }
                try await Simctl.terminate(sim.udid, bundleID: bundle)
                if hook { try await runHook(.oldOpened, bundle, on: sim, log: log) }
            }
            let (output, bundle, _) = try await installForLaunch(args, workspace: workspace, on: (sim, note), log: log, fresh: updateFrom == nil, over: old)
            if hook { try await runHook(.newInstalled, bundle, on: sim, log: log) }
            let report = try await openAndCheck(bundle, on: sim, arguments: arguments, check: check, log: log)
            lines.append((updateFrom == nil ? "" : "The new build, installed over it: ") + (report.opened ? "opened" : "FAILED") + "\n" + report.text)
            if report.opened, hook {
                try await Simctl.terminate(sim.udid, bundleID: bundle)
                try await runHook(.newOpened, bundle, on: sim, log: log)
            }
            lines = ["\(bundle) on \(place)"] + lines + [describe(output, log: log)] + [note].compactMap { $0 }
            return ToolResult([.text(lines.joined(separator: "\n"))], isError: !report.opened)
        } }
    }

    private func shutDownGuest(_ udid: String, workspace: String) async {
        _ = try? await allocation.withLock("simulators") { () async throws -> Void in
            // Another job of this branch may be using it by now.
            guard await !busySimulators().contains(udid), await claims.claim(udid)?.label == workspace else { return }
            try await Simctl.shutdown(udid)
            await claims.release(udid)
            await SimulatorDriver.shared.reset(udid: udid)
            await geometry.invalidate(udid: udid)
        }
    }

    /// Waits while `minirun ci` runs the workflow's script. Throws if the script failed.
    private func runHook(_ stage: ControlProtocol.JobHook.Stage, _ bundle: String, on sim: XcodeParsing.SimDevice, log: URL) async throws {
        let hook = ControlProtocol.JobHook(
            stage: stage, udid: sim.udid, bundleID: bundle,
            // Asked each time: installing over an app may move both.
            app: try await Simctl.container(sim.udid, bundleID: bundle, "app"), data: try await Simctl.container(sim.udid, bundleID: bundle, "data")
        )
        if let failure = try await hooks.wait(log.path, for: hook) { throw ToolError("The hook failed (\(stage.rawValue)): \(failure)") }
    }

    /// Builds the commit the call names and installs it. With `fresh`, the app and its data go
    /// first. With `over`, it has to be an update of that one. Call inside `withCheckout`.
    private func installForLaunch(
        _ args: ToolArguments, workspace: String, on early: EarlySimulator, log: URL, fresh: Bool, over old: (bundle: String, commit: String)? = nil
    ) async throws -> (output: XcodeBuild.BuildOutput, bundle: String, commit: String) {
        var build = args.raw
        build["platform"] = "ios"
        var prepared = try await prepareBuild(ToolArguments(.object(build)), workspace: workspace, log: log, early: early)
        let commit = try await Shell.run("/usr/bin/git", ["rev-parse", "HEAD"], cwd: prepared.options.directory).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if let old, old.commit == commit {
            throw ToolError("update_from is the same commit as the one to check (\(commit.prefix(10))), so there's no update to try.")
        }
        if let timeout = args.int("timeout_seconds") { prepared.options.timeout = TimeInterval(timeout) }
        if let stall = args.int("stall_seconds") { prepared.options.stallTimeout = TimeInterval(stall) }
        let output = try await XcodeBuild.build(prepared.options)
        guard let product = output.product, let bundle = product.bundleIdentifier else {
            throw ToolError("Built \(output.scheme), but it doesn't produce an iOS app to launch.")
        }
        if let old, old.bundle != bundle {
            throw ToolError("The older build is \(old.bundle) and the new one \(bundle). iOS would install them side by side, so it isn't an update.")
        }
        let udid = early.device.udid
        if fresh {
            // Uninstalling an app that isn't there may be an error, and no problem. What counts is
            // that it's gone.
            try? await Simctl.uninstall(udid, bundleID: bundle)
            if (try? await Simctl.container(udid, bundleID: bundle, "app")) != nil {
                throw ToolError("Couldn't delete the \(bundle) from before, so this wouldn't start like a new install.")
            }
            // An app's keychain items outlive it.
            try await Simctl.resetKeychain(udid)
        }
        try await Simctl.install(udid, appPath: product.appPath)
        await claims.noteApp(udid, bundleID: bundle)
        return (output, bundle, commit)
    }

    private func openAndCheck(
        _ bundle: String, on sim: XcodeParsing.SimDevice, arguments: [String], check: LaunchCheck, log: URL
    ) async throws -> (opened: Bool, text: String) {
        let started = Date()
        let printed = Simctl.AppOutput(udid: sim.udid)
        defer { printed.delete() }
        let launched = try await Simctl.launch(sim.udid, bundleID: bundle, arguments: arguments, printingTo: printed)
        guard let pid = Int(launched), pid > 0 else { throw ToolError("Launching \(bundle) gave no process id.") }
        await SimulatorDriver.shared.forgetCoordinateMapping(udid: sim.udid)
        let outcome = try await check.run(pid: pid, driver: SimulatorLaunchDriver(udid: sim.udid, pid: pid_t(pid)))
        var lines: [String]
        let crashed: Bool
        switch outcome {
        case .opened(let text): return (true, text)
        case .gone(let text): (lines, crashed) = ([text], true)
        case .wrong(let text): (lines, crashed) = ([text], false)
        }
        if let picture = try? await SimulatorDriver.shared.screenshotJPEG(udid: sim.udid, scale: 0.5) {
            let path = log.deletingPathExtension().path + ".jpg"
            Self.deleteOldScreenshots(in: logsDirectory)
            if (try? picture.data.write(to: URL(fileURLWithPath: path))) != nil { lines.append(LaunchCheck.screenshotPrefix + path) }
        }
        let (stdout, stderr) = printed.read()
        // Swift's "Fatal error: …" is here, and not in the crash report.
        let said = stderr.split(separator: "\n").suffix(10)
        if !said.isEmpty { lines += ["The last it printed to stderr:"] + said.map { "  " + Shell.tail(String($0), limit: 500) } }
        if crashed {
            if let crash = try await crashReport(pid: pid, since: started) {
                lines += ["Crash report: \(crash.path)", crash.report.summary]
            } else {
                lines.append("No crash report came within \(Self.crashReportSeconds)s. It may have quit by itself, or the report is late: look in ~/Library/Logs/DiagnosticReports.")
            }
        }
        XcodeBuild.appendLog(log, "\nWhat the app printed:\n\(stdout)\n\(stderr)\n")
        if let process = await Simctl.executableName(sim.udid, bundleID: bundle),
           let logged = try? await Simctl.logs(sim.udid, process: process, seconds: Int(Date().timeIntervalSince(started)) + 5, filter: nil) {
            XcodeBuild.appendLog(log, "\nWhat \(process) logged:\n\(logged)\n")
        }
        return (false, lines.joined(separator: "\n"))
    }

    /// Nothing else deletes them.
    static func deleteOldScreenshots(in folder: URL, now: Date = Date()) {
        for file in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard file.pathExtension == "jpg", file.lastPathComponent.contains("-launch-"),
                  let written = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(written) > 7 * 86_400 else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }

    private static let crashReportSeconds = 45

    /// macOS writes the report some time after the crash: 26 seconds has been seen.
    private func crashReport(pid: Int, since start: Date) async throws -> (path: String, report: CrashReport)? {
        for _ in 0..<Self.crashReportSeconds {
            if let found = CrashReport.find(pid: pid, since: start) { return found }
            try await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return nil
    }
}

private struct SimulatorLaunchDriver: LaunchDriver {
    let udid: String
    let pid: pid_t

    /// A simulator's apps are ordinary processes of the Mac.
    func isRunning() async -> Bool { kill(pid, 0) == 0 }
    func readScreen() async throws -> Data { try await SimulatorDriver.shared.describeUI(udid: udid) }
}

/// Jobs that wait for `minirun ci` to run a script on its side, by their log's path: a job doesn't
/// know its own id.
actor JobHooks {
    private var pending: [String: ControlProtocol.JobHook] = [:]
    private var answers: [String: String?] = [:]

    /// A script gets this long. After that `minirun ci` is probably gone, and the simulator is needed.
    static let limit: TimeInterval = 600

    func waiting(_ log: String) -> ControlProtocol.JobHook? { pending[log] }

    /// Returns why the script failed, or nil.
    func wait(_ log: String, for hook: ControlProtocol.JobHook, limit: TimeInterval = limit, poll: TimeInterval = 0.2) async throws -> String? {
        pending[log] = hook
        defer {
            pending[log] = nil
            answers[log] = nil
        }
        let deadline = Date(timeIntervalSinceNow: limit)
        while answers[log] == nil {
            guard Date() < deadline else { return "nothing came back from it in \(Int(limit / 60)) minutes." }
            try await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000))
        }
        return answers[log] ?? nil
    }

    func resume(_ log: String, failure: String?) -> Bool {
        // Not waiting any more from here, so a second look at the job doesn't run the script again.
        guard pending.removeValue(forKey: log) != nil else { return false }
        answers[log] = .some(failure)
        return true
    }
}
