import Foundation
import MiniRunCore
import MiniRunKit
import MiniRunSim

let usage = """
minirun \(MiniRun.version) — lets Claude build, run and demo iOS apps on this Mac.

Usage:
  minirun serve                         Connect to the relay and serve tools (run by launchd)
  minirun setup --relay URL --token T   Save relay settings to ~/.config/minirun/config.json
        [--device "iPhone 17 Pro"] [--allow-shell] [--workspaces DIR]
        [--release-team ID]             Let `minirun ci testflight` sign for this Apple team
  minirun worker deploy                 Deploy or update the Cloudflare Worker (see `minirun worker help`)
  minirun agent install|uninstall       Run `minirun serve` from this binary at login (a LaunchAgent)
  minirun status [--json]               Show what the running `minirun serve` is doing
  minirun reload                        Make the running `minirun serve` re-read config.json
  minirun doctor [--json]               Check Xcode, simulators and the relay settings
  minirun tools                         Print the MCP tool definitions as JSON
  minirun call TOOL ['{"json":"args"}'] Run one tool locally (images are saved to /tmp)
  minirun calls [--days N] [--json]     Show which tools were called, how long they took and what
        failed in the last N days (default 7); --json prints the log's lines
  minirun ci build|test|swift-test|sync|launch   Run a CI job's build, tests or launch check
        through minirun serve: [--scheme S] [--project P] ...  (see `minirun ci --help`)
  minirun ci testflight                 Archive, sign and check an app, and with --upload send it to TestFlight
        --team ID --bundle-id ID ...    (see `minirun ci testflight --help`)
  minirun version
"""

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("error: \(message)\n".utf8))
    exit(1)
}

func option(_ name: String, in args: [String]) -> String? {
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

@MainActor
func main() async {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let command = args.first else { print(usage); return }
    var config = MiniRunConfig.load()

    switch command {
    case "serve":
        do { try await Server.run(config: config) } catch { fail(error.localizedDescription) }

    case "setup":
        if let relay = option("--relay", in: args) {
            var normalized = relay.replacingOccurrences(of: "https://", with: "wss://").replacingOccurrences(of: "http://", with: "ws://")
            if !normalized.hasSuffix("/agent") { normalized = normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/agent" }
            config.relayURL = normalized
        }
        if let token = option("--token", in: args) { config.agentToken = token }
        if let device = option("--device", in: args) { config.defaultDevice = device }
        if let dir = option("--workspaces", in: args) { config.workspaceRoot = (dir as NSString).expandingTildeInPath }
        if args.contains("--release-team") {
            guard let team = option("--release-team", in: args), TestFlightRequest.isTeamID(team) else {
                fail("--release-team needs an Apple team ID: 10 capital letters and digits.")
            }
            if !config.releaseTeams.contains(team) { config.releaseTeams.append(team) }
        }
        if args.contains("--allow-shell") { config.allowShell = true }
        if args.contains("--no-shell") { config.allowShell = false }
        do { try config.save() } catch { fail("Could not save config: \(error.localizedDescription)") }
        print("Saved \(MiniRunConfig.configURL.path)")
        if let response = try? ControlProtocol.send(ControlProtocol.Request(command: "reload_config")), response.ok, let message = response.message {
            print("minirun serve: \(message)")
        }

    case "worker":
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        do { try await WorkerCommand.live(executable: executable).run(Array(args.dropFirst())) } catch { fail(error.localizedDescription) }

    case "agent":
        let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath().path
        switch args.dropFirst().first {
        case "install":
            do { try await LaunchAgent.install(program: executable) } catch { fail(error.localizedDescription) }
            print("Installed \(LaunchAgent.plistPath): launchd runs \(executable) serve now and at every login.")
        case "uninstall":
            await LaunchAgent.uninstall()
            print("Removed \(LaunchAgent.plistPath) and stopped minirun serve.")
        default:
            print(LaunchAgent.installedProgram().map { "The LaunchAgent runs \($0.isEmpty ? "(unreadable plist)" : $0) serve." } ?? "No LaunchAgent installed.")
            print("Usage: minirun agent install|uninstall")
        }

    case "status":
        let response: ControlProtocol.Response
        do {
            response = try ControlProtocol.send(ControlProtocol.Request(command: "status"))
        } catch {
            fail(notAnswering(error))
        }
        guard response.ok, let status = response.status else { fail(response.error ?? "minirun serve sent no status.") }
        print(args.contains("--json") ? ControlProtocol.encode(status) : status.summary())

    case "reload":
        let response: ControlProtocol.Response
        do {
            response = try ControlProtocol.send(ControlProtocol.Request(command: "reload_config"))
        } catch {
            fail(notAnswering(error))
        }
        guard response.ok else {
            fail(response.controlVersion == nil
                 ? "This minirun serve is too old to reload its settings. Restart it: \(Doctor.kickstart)"
                 : response.error ?? "minirun serve couldn't reload its settings.")
        }
        print(response.message ?? "Reloaded.")

    case "doctor":
        let doctor = Doctor(
            loadFrameworks: {
                do {
                    try await SimulatorDriver.shared.prepare()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            },
            serveStatus: { try? ControlProtocol.send(ControlProtocol.Request(command: "status")).status },
            // macOS grants Screen Recording and Accessibility per program, and this process runs
            // under Terminal's grants, so ask the daemon what it has.
            macPermissions: { try? ControlProtocol.send(ControlProtocol.Request(command: "status")).status?.macPermissions }
        )
        let checks = await doctor.checks(config: config)
        print(args.contains("--json") ? ControlProtocol.encode(checks) : Doctor.format(checks))

    case "tools":
        let registry = ToolRegistry(config: config)
        print(JSONValue.array(registry.definitions.map(\.json)).encodedString(pretty: true))

    case "call":
        guard args.count >= 2 else { fail("usage: minirun call TOOL [JSON]") }
        let arguments: JSONValue
        do { arguments = args.count >= 3 ? try JSONValue.parse(args[2]) : [:] } catch { fail("Arguments must be a JSON object.") }
        let registry = ToolRegistry(config: config)
        var result = await CallSource.$current.withValue(.cli) { await registry.call(args[1], arguments: arguments) }
        // Poll jobs to completion so scripts get the final answer.
        while let text = result.content.first.flatMap({ (item: ToolContent) -> String? in if case .text(let t) = item { return t } else { return nil } }),
              text.contains("is still running"), let range = text.range(of: #"job_[0-9a-f]{8}"#, options: .regularExpression) {
            result = await CallSource.$current.withValue(.cli) {
                await registry.call("get_job", arguments: ["job_id": .string(String(text[range])), "wait_seconds": .number(JobStore.maxWait)])
            }
        }
        registry.callLog.flush()
        for item in result.content {
            switch item {
            case .text(let text): print(text)
            case .image(let data, _):
                let path = NSTemporaryDirectory() + "minirun-\(UUID().uuidString.prefix(8)).jpg"
                try? data.write(to: URL(fileURLWithPath: path))
                print("[image saved to \(path)]")
            }
        }
        exit(result.isError ? 1 : 0)

    case "calls":
        let days = option("--days", in: args).map { Int($0) ?? 0 } ?? 7
        guard days > 0 else { fail("usage: minirun calls [--days N] [--json]") }
        let calls = CallLog.read(CallLog.defaultURL, since: Date(timeIntervalSinceNow: -Double(days) * 86_400))
        if args.contains("--json") {
            calls.forEach { print($0.line) }
        } else {
            print(CallLogSummary(calls.map(\.entry)).text(days: days))
        }

    case "ci":
        if args.dropFirst().first == "testflight" { exit(await runTestFlight(Array(args.dropFirst(2)), config: config)) }
        exit(runCI(Array(args.dropFirst())))

    case "version", "--version", "-v":
        print(MiniRun.version)

    case "help", "--help", "-h":
        print(usage)

    default:
        fail("Unknown command \(command).\n\n\(usage)")
    }
}

/// `minirun ci`: starts the job in `minirun serve` and follows it. SIGINT and SIGTERM (GitHub
/// cancelling the run) cancel the job, so its simulator is freed, and then follow it to its end.
func runCI(_ argv: [String]) -> Int32 {
    let environment = ProcessInfo.processInfo.environment
    let invocation: CIRun.Invocation
    do {
        invocation = try CIRun.parse(argv, environment: environment)
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        return 2
    }
    // A minute per poll: a status or job answer can wait on a busy daemon.
    let follower = CIFollower(
        send: { try ControlProtocol.send($0, timeout: 60) },
        output: { line in print(line); fflush(stdout) },
        stepSummary: environment["GITHUB_STEP_SUMMARY"],
        outputs: environment["GITHUB_OUTPUT"]
    )
    let started: ControlProtocol.JobReport
    do {
        started = try follower.start(invocation)
    } catch {
        print("::error title=minirun::\(error.localizedDescription)")
        return CIFollower.unavailable
    }

    let cancelled = Flag()
    var sources: [DispatchSourceSignal] = []
    for signo in [SIGINT, SIGTERM] {
        signal(signo, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signo, queue: .global())
        source.setEventHandler { cancelled.set() }
        source.resume()
        sources.append(source)
    }
    defer { sources.forEach { $0.cancel() } }
    return follower.follow(started, hook: invocation.hook.map { command in { runHook(command, $0, stop: $1) } }, cancelled: { cancelled.isSet })
}

/// The newest of something handed over from another task.
final class Latest<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    func set(_ value: Value) { lock.withLock { stored = value } }
    var value: Value? { lock.withLock { stored } }
}

/// `minirun ci testflight`: runs in this process and not in `minirun serve`, which never sees its
/// secrets. SIGINT and SIGTERM stop it, and it still deletes its keychain and the signed app.
@MainActor
func runTestFlight(_ argv: [String], config: MiniRunConfig) async -> Int32 {
    let environment = ProcessInfo.processInfo.environment
    TestFlightSecrets.removeFromEnvironment(environment)
    let outputs = Latest<StepOutputs>()
    let work = Task.detached { () async -> Int32 in
        defer { if let path = environment["GITHUB_OUTPUT"] { outputs.value?.write(to: path) } }
        do {
            let request = try TestFlightRequest.parse(argv, environment: environment, currentDirectory: FileManager.default.currentDirectoryPath)
            try request.checkAllowed(teams: config.releaseTeams)
            let secrets = try TestFlightSecrets(environment: environment)
            let text = try await TestFlightRun(request: request, secrets: secrets, output: { print($0); fflush(stdout) }, report: { outputs.set($0) }).run()
            print(text)
            return 0
        } catch {
            let text = error is CancellationError ? "Cancelled. Nothing was sent." : error.localizedDescription
            if argv.contains("-h") || argv.contains("--help") { print(text); return 0 }
            print(text)
            if environment["GITHUB_ACTIONS"] == "true" { print("::error title=minirun testflight::\(CIAnnotations.escapeData(String(text.prefix(900))))") }
            return CIFollower.failed
        }
    }
    var sources: [DispatchSourceSignal] = []
    for signo in [SIGINT, SIGTERM] {
        signal(signo, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: signo, queue: .global())
        source.setEventHandler { work.cancel() }
        source.resume()
        sources.append(source)
    }
    defer { sources.forEach { $0.cancel() } }
    return await work.value
}

/// Runs the workflow's script for `minirun ci launch`, with what it prints going straight to the
/// step's log. Returns why it failed, or nil.
func runHook(_ command: String, _ hook: ControlProtocol.JobHook, stop: () -> Bool) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    process.environment = ProcessInfo.processInfo.environment.merging(hook.environment) { _, new in new }
    process.standardInput = FileHandle.nullDevice
    do { try process.run() } catch { return "it couldn't be started: \(error.localizedDescription)" }
    // Shorter than the job waits, so it's this that says so.
    let deadline = Date(timeIntervalSinceNow: 540)
    while process.isRunning {
        let late = Date() > deadline
        if late || stop() {
            // What it started goes too, and nothing goes on before it's gone: it writes to the
            // app's files. Killed after 5 seconds.
            Shell.stop(process)
            process.waitUntilExit()
            return late ? "it took longer than 9 minutes." : "the run was cancelled."
        }
        Thread.sleep(forTimeInterval: 0.1)
    }
    return process.terminationStatus == 0 ? nil : "exit status \(process.terminationStatus)."
}

/// Set from a signal handler's queue, read by the follower.
final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set() { lock.withLock { value = true } }
    var isSet: Bool { lock.withLock { value } }
}

func notAnswering(_ error: Error) -> String {
    "minirun serve isn't answering (\(error.localizedDescription))\nStart it with: \(Doctor.kickstart)"
}

await main()
