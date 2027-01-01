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
            try await refuseOthersSimulator(args.string("device"), workspace: workspace)
            let log = newLogURL("launch")
            return await runAsJob(args, title: "launch check \(workspace)", log: log) { [self] in try await releasingCI(workspace) {
                let (sim, note) = try await workspaceDevice(args, workspace: workspace, waiting: { XcodeBuild.appendLog(log, $0) })
                if let runtime = args.string("runtime"), !SimulatorPicker.runs(runtime, on: sim) {
                    throw ToolError("\(sim.name) runs \(sim.runtimeName), not iOS \(runtime). Leave device out, or name one that does.")
                }
                return try await whileUsing(sim.udid) { () async throws -> ToolResult in
                    let place = "\(sim.name) (\(sim.runtimeName), \(sim.udid))"
                    let arguments = args.strings("launch_arguments"), hook = args.bool("hook") == true
                    var lines: [String] = []
                    if let updateFrom {
                        var older = args.raw
                        older["commit"] = .string(updateFrom)
                        var check = check
                        if args.raw["expect_old"] != nil { check.expect = args.strings("expect_old") }
                        let (_, bundle) = try await installForLaunch(ToolArguments(.object(older)), workspace: workspace, on: (sim, note), log: log, fresh: true)
                        if hook { try await runHook(.oldInstalled, bundle, on: sim, log: log) }
                        let report = try await openAndCheck(bundle, on: sim, arguments: arguments, check: check, log: log)
                        lines.append("The older build (\(updateFrom.prefix(10))): \(report.opened ? "opened" : "FAILED")\n\(report.text)")
                        guard report.opened else { return .error("\(bundle) on \(place)\n" + lines.joined(separator: "\n")) }
                        try await Simctl.terminate(sim.udid, bundleID: bundle)
                        if hook { try await runHook(.oldOpened, bundle, on: sim, log: log) }
                    }
                    let (output, bundle) = try await installForLaunch(args, workspace: workspace, on: (sim, note), log: log, fresh: updateFrom == nil)
                    if hook { try await runHook(.newInstalled, bundle, on: sim, log: log) }
                    let report = try await openAndCheck(bundle, on: sim, arguments: arguments, check: check, log: log)
                    lines.append((updateFrom == nil ? "" : "The new build, installed over it: ") + (report.opened ? "opened" : "FAILED") + "\n" + report.text)
                    if report.opened, hook {
                        try await Simctl.terminate(sim.udid, bundleID: bundle)
                        try await runHook(.newOpened, bundle, on: sim, log: log)
                    }
                    lines = ["\(bundle) on \(place)"] + lines + [describe(output, log: log)] + [note].compactMap { $0 }
                    return ToolResult([.text(lines.joined(separator: "\n"))], isError: !report.opened)
                }
            } }
        }
    }

    /// A simulator named by UDID is otherwise handed over whoever it's reserved for, and this
    /// deletes the app and its data on it.
    private func refuseOthersSimulator(_ device: String?, workspace: String) async throws {
        guard let device, let owner = await claims.claim(device.uppercased())?.label, owner != workspace else { return }
        throw ToolError("Simulator \(device) is reserved for \(owner). Leave device out and minirun picks one for \(workspace).")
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

    /// Builds the commit the call names and installs it. With `fresh`, the app and its data go first.
    private func installForLaunch(
        _ args: ToolArguments, workspace: String, on early: EarlySimulator, log: URL, fresh: Bool
    ) async throws -> (XcodeBuild.BuildOutput, bundle: String) {
        // Hold the checkout through the install, so another build can't replace the .app first.
        try await withCheckout(args, log: log) { () async throws -> (XcodeBuild.BuildOutput, bundle: String) in
            var build = args.raw
            build["platform"] = "ios"
            var prepared = try await prepareBuild(ToolArguments(.object(build)), workspace: workspace, log: log, early: early)
            if let timeout = args.int("timeout_seconds") { prepared.options.timeout = TimeInterval(timeout) }
            if let stall = args.int("stall_seconds") { prepared.options.stallTimeout = TimeInterval(stall) }
            let output = try await XcodeBuild.build(prepared.options)
            guard let product = output.product, let bundle = product.bundleIdentifier else {
                throw ToolError("Built \(output.scheme), but it doesn't produce an iOS app to launch.")
            }
            let udid = early.device.udid
            // Uninstalling an app that isn't there is an error, and no problem.
            if fresh { try? await Simctl.uninstall(udid, bundleID: bundle) }
            try await Simctl.install(udid, appPath: product.appPath)
            await claims.noteApp(udid, bundleID: bundle)
            return (output, bundle)
        }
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
