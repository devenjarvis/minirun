import Foundation
import MiniRunKit
import MiniRunMac
import MiniRunSim

/// All MCP tools minirun exposes, with their handlers.
public final class ToolRegistry: @unchecked Sendable {
    public typealias Handler = @Sendable (ToolArguments) async throws -> ToolResult

    public struct Tool: Sendable {
        public let definition: ToolDefinition
        public let handler: Handler
    }

    /// The settings, which `reload_config` can change while minirun runs.
    public let liveConfig: LiveConfig
    /// The settings as of now. Read it at each use rather than keeping a copy, so reloads apply.
    public var config: MiniRunConfig { liveConfig.current }
    public let jobs: JobStore
    let geometry = ScreenGeometryCache()
    /// Which booted simulator is reserved for which repo and branch.
    let claims = SimulatorClaimStore(url: SimulatorClaimStore.defaultURL)
    /// One simulator pick at a time, so two sessions can't both take the same one. Boots run
    /// outside it (see `SimulatorBoots`).
    let allocation = KeyedLock()
    let boots = SimulatorBoots()
    /// Simulators with a job running or a viewer watching, which idle shutdown leaves alone.
    let activity = SimulatorActivity()
    /// The simulators from the last `simctl list`, so a call naming a booted one by UDID can skip it.
    let knownDevices = KnownDevices()
    /// One sync/build at a time per checkout.
    let checkouts = KeyedLock()
    /// Folders run_command is running in, so a checkout isn't deleted under it.
    let commandFolders = SimulatorActivity()
    /// The macOS apps minirun launched, by Mac app id. Simulators and Mac apps share `activity`.
    let macApps = MacAppStore(url: MacAppStore.defaultURL)
    /// One macOS test run at a time: UI tests take over the Mac's mouse and keyboard.
    let macTests = KeyedLock()
    /// One launch or quit at a time per Mac app id, so two calls can't both spawn a copy.
    let macLaunches = KeyedLock()
    /// The window each Mac app's live view is showing, by Mac app id, so the viewer's clicks and
    /// input go to the window the person sees.
    let streamedMacWindows = StreamedMacWindows()
    /// The platform each scheme was found to build for, so builds without `platform` don't ask
    /// xcodebuild every time.
    let detectedPlatforms = DetectedPlatforms()
    /// Set while running a call that came from a live viewer (not an MCP client).
    @TaskLocal static var fromViewer: Bool = false
    let liveMouse = LiveMouse()
    /// What's been shared through the Worker. Kept in a file even for a one-off `minirun call`,
    /// so the storage limit counts every upload.
    let media = MediaLedger(url: MediaLedger.defaultURL)
    let recordings = ScreenRecordings()
    /// Launch checks waiting for the workflow's script, by their log.
    let hooks = JobHooks()
    /// What was called, for `minirun calls`. A one-off `minirun call` writes to it too.
    public let callLog: CallLog
    private(set) var tools: [String: Tool] = [:]
    private var order: [String] = []
    let logsDirectory: URL

    public convenience init(config: MiniRunConfig) {
        self.init(config: LiveConfig(config))
    }

    /// `jobRecords` is where jobs are kept across restarts; only `minirun serve` passes one, so a
    /// one-off `minirun call` doesn't touch its records.
    public init(config: LiveConfig, jobRecords: URL? = nil) {
        liveConfig = config
        let callLog = CallLog(url: CallLog.defaultURL)
        self.callLog = callLog
        jobs = JobStore(recordURL: jobRecords, onEnd: { callLog.append(CallLogEntry($0)) })
        logsDirectory = URL(fileURLWithPath: MiniRunConfig.home + "/Library/Logs/minirun/jobs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logsDirectory, withIntermediateDirectories: true)
        registerSimulatorTools()
        registerStepTools()
        registerAppTools()
        registerCodeTools()
        registerMacTools()
        registerMediaTools()
        registerLaunchCheck()
    }

    public var definitions: [ToolDefinition] { order.compactMap { tools[$0]?.definition } }

    /// Runs a tool and adds it to the call log. A viewer's calls aren't logged: they're a person's
    /// touches and typing, and there can be many a second.
    public func call(_ name: String, arguments: JSONValue) async -> ToolResult {
        if Self.fromViewer { return await run(name, arguments: arguments) }
        let started = Date()
        // Before the call, which may end the reservation.
        let reservedFor = await reservation(of: ToolArguments(arguments).string("device"))
        let result = await run(name, arguments: arguments)
        callLog.append(CallLogEntry(
            tool: name, arguments: arguments, result: result, source: CallSource.current,
            reservedFor: reservedFor, config: config, started: started
        ))
        return result
    }

    /// The label a simulator (by UDID) or Mac app is reserved for.
    private func reservation(of device: String?) async -> String? {
        guard let device else { return nil }
        if MacAppID.isMacDevice(device) { return await macApps.session(device)?.label }
        return await claims.claim(device.uppercased())?.label
    }

    private func run(_ name: String, arguments: JSONValue) async -> ToolResult {
        guard let tool = tools[name] else { return .error("Unknown tool \(name).") }
        do {
            return try await tool.handler(ToolArguments(arguments))
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func register(_ definition: ToolDefinition, _ handler: @escaping Handler) {
        registerUnlisted(definition, handler)
        order.append(definition.name)
    }

    /// A tool for `minirun ci` that Claude isn't told about: it has others for the same work, and
    /// every definition costs each session some of its context.
    func registerUnlisted(_ definition: ToolDefinition, _ handler: @escaping Handler) {
        tools[definition.name] = Tool(definition: definition, handler: handler)
    }

    /// The simulator a tool call acts on: `device` if given, else the only booted one.
    /// Fails with a list of booted simulators rather than guessing when several are running.
    func device(_ args: ToolArguments, boot: Bool = true) async throws -> XcodeParsing.SimDevice {
        if let query = args.string("device"), MacAppID.isMacDevice(query) {
            throw ToolError("\(query) is a Mac app, and this call needs a simulator.")
        }
        // An exact UDID that's booted (not still booting) needs no picking: skip simctl, which
        // costs ~100ms on every tap from the live view.
        if let query = args.string("device"), let known = await knownDevices[query],
           await SimulatorDriver.shared.isBooted(udid: known.udid), await boots.task(known.udid) == nil {
            await claims.touch(known.udid)
            return known.booted
        }
        let (all, current) = try await simulators()
        let choice = SimulatorPicker.target(
            query: args.string("device"), workspace: nil, devices: all,
            claims: current, preferredName: config.defaultDevice, maxBooted: config.maxBootedSimulators,
            busy: await busySimulators()
        )
        let device = try await realize(choice, boot: boot).ready()
        await claims.touch(device.udid)
        return device
    }

    /// The simulator for a build of `workspace` ("owner/app@ref"), reserved for it. Uses the one
    /// already reserved for this workspace, an unreserved booted one, or boots a separate one; with
    /// no room to boot, takes one reserved for other work that nobody is using (see
    /// `SimulatorPicker.target`). If every simulator is in use it waits up to
    /// `simulatorWaitSeconds` for one, calling `waiting` once, rather than failing straight away.
    /// The pick and reservation happen under the allocation lock; waiting for a boot doesn't.
    /// With `onlyOwn`, a `device` named by UDID is refused when it's reserved for other work.
    func workspaceDevice(_ args: ToolArguments, workspace: String, onlyOwn: Bool = false, waiting: (@Sendable (String) -> Void)? = nil) async throws -> (device: XcodeParsing.SimDevice, note: String?) {
        enum Pick { case got(Allocation, SimulatorHandOver.Cleanup?), full(String) }
        let started = Date()
        var announced = false
        while true {
            let pick = try await allocation.withLock("simulators") { () async throws -> Pick in
                let (all, current) = try await simulators()
                let choice = SimulatorPicker.target(
                    query: args.string("device"), workspace: workspace, devices: all,
                    claims: current, preferredName: config.defaultDevice, maxBooted: config.maxBootedSimulators,
                    busy: await busySimulators(), runtime: args.string("runtime")
                )
                if case .full(let message) = choice { return .full(message) }
                // One named by `device` may run another version. `choice` is right about the rest.
                if let runtime = args.string("runtime"), case .use(let named, _) = choice, !SimulatorPicker.runs(runtime, on: named) {
                    throw ToolError("\(named.name) runs \(named.runtimeName), not iOS \(runtime). Leave device out, or name one that does.")
                }
                if onlyOwn, args.string("device") != nil, case .use(let named, _) = choice, let owner = current[named.udid]?.label, owner != workspace {
                    throw ToolError("Simulator \(named.name) (\(named.udid)) is reserved for \(owner). Leave device out and minirun picks one for \(workspace).")
                }
                var allocated = try await realize(choice, boot: true)
                let previousClaim = await claims.claim(allocated.device.udid)
                let cleanup = SimulatorHandOver.cleanup(previous: previousClaim, to: workspace)
                if let previous = await claims.reserve(allocated.device.udid, for: workspace) {
                    allocated.note = [allocated.note, "It was reserved for \(previous); it's now reserved for \(workspace)."].compactMap { $0 }.joined(separator: " ")
                }
                return .got(allocated, cleanup)
            }
            switch pick {
            case .got(var allocated, let cleanup):
                let waited = Int(Date().timeIntervalSince(started))
                if announced { allocated.note = ["Waited \(waited)s for a simulator.", allocated.note].compactMap { $0 }.joined(separator: " ") }
                let device = try await allocated.ready()
                if let cleanup, let cleared = await clearSession(device.udid, cleanup) {
                    allocated.note = [allocated.note, cleared].compactMap { $0 }.joined(separator: " ")
                }
                return (device, allocated.note)
            case .full(let message):
                guard Date().timeIntervalSince(started) < Self.simulatorWaitSeconds else {
                    throw ToolError("Waited \(Int(Self.simulatorWaitSeconds / 60)) min for a simulator. " + message)
                }
                if !announced {
                    announced = true
                    waiting?("Every simulator is in use (\(config.maxBootedSimulators) may run at once). Waiting up to \(Int(Self.simulatorWaitSeconds / 60)) min for one to come free…\n")
                }
                try await Task.sleep(nanoseconds: UInt64(Self.simulatorPollSeconds * 1_000_000_000))
            }
        }
    }

    /// Clears what another repo's session left on a simulator it's handing over: that app, the
    /// permissions apps were granted and the keychain. About a second, against a reboot for
    /// `simctl erase`. Returns a sentence for the result, or nil if nothing could be cleared.
    func clearSession(_ udid: String, _ cleanup: SimulatorHandOver.Cleanup) async -> String? {
        var cleared: [String] = []
        if let bundleID = cleanup.bundleID, (try? await Simctl.uninstall(udid, bundleID: bundleID)) != nil {
            cleared.append("removed \(bundleID)")
            await claims.forgetApp(udid)
        }
        if (try? await Simctl.resetPrivacy(udid)) != nil { cleared.append("reset permissions") }
        if (try? await Simctl.resetKeychain(udid)) != nil { cleared.append("cleared the keychain") }
        guard !cleared.isEmpty else { return nil }
        let from = cleanup.from.map { " from \($0)" } ?? ""
        return "Cleared the last session\(from): " + cleared.joined(separator: ", ") + "."
    }

    /// How long a build waits for a simulator when every one is in use, and how often it looks.
    static let simulatorWaitSeconds: TimeInterval = 10 * 60
    static let simulatorPollSeconds: TimeInterval = 5

    /// Simulators with a job, live view, recording or boot in progress: never taken from their owner.
    func busySimulators() async -> Set<String> {
        (await activity.busy).union(await boots.booting).union(await recordings.recording)
    }

    /// Runs a CI job's `body`, then ends the reservation of the simulator it used, keeping it
    /// booted, so the next CI branch or session can take it at once instead of after the idle
    /// timeout. CI never comes back to a simulator after its job. Other workspaces just run `body`.
    func releasingCI<T>(_ workspace: String, _ body: () async throws -> T) async throws -> T {
        guard SimulatorClaim.isCI(workspace) else { return try await body() }
        do {
            let value = try await body()
            await releaseCI(workspace, finished: Date())
            return value
        } catch {
            await releaseCI(workspace, finished: Date())
            throw error
        }
    }

    /// Runs `body`, a CI job that may ask for an iOS version (`runtime`), then shuts down a simulator
    /// that was started for it. Left running, it would be handed to the next build that asked for
    /// no version, which would then be tested on this one without anybody knowing.
    func withoutLeavingGuests<T>(_ args: ToolArguments, workspace: String, _ body: () async throws -> T) async throws -> T {
        guard let runtime = args.string("runtime") else { return try await body() }
        let before = Set(try await simulators().devices.filter(\.isBooted).map(\.udid))
        let result: Result<T, Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        // Not in this task: if the job was cancelled, its commands would be stopped too.
        await Task.detached { [self] in
            guard let (devices, current) = try? await simulators() else { return }
            for device in devices where device.isBooted && !before.contains(device.udid) && SimulatorPicker.runs(runtime, on: device)
                && current[device.udid]?.label == workspace { await shutDownGuest(device.udid, workspace: workspace) }
        }.value
        return try result.get()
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

    /// Unreserves `workspace`'s simulators that aren't busy and weren't picked again after
    /// `finished` (another job of the same branch may have just taken one).
    func releaseCI(_ workspace: String, finished: Date) async {
        _ = try? await allocation.withLock("simulators") { () async -> Void in
            let busy = await busySimulators()
            for udid in await claims.reserved(for: workspace) where !busy.contains(udid) {
                guard let claim = await claims.claim(udid), claim.label == workspace, claim.updatedAt <= finished else { continue }
                await claims.unreserve(udid)
            }
        }
    }

    /// The available simulators and their reservations. A simulator that's still booting shows as
    /// booted, so picks count it as running and its reservation isn't dropped mid-boot.
    func simulators() async throws -> (devices: [XcodeParsing.SimDevice], claims: [String: SimulatorClaim]) {
        // Read the boots first: one that finishes in between then shows as booted either way.
        let booting = await boots.booting
        let listed = try await Simctl.devices().map { booting.contains($0.udid) ? $0.booted : $0 }
        await knownDevices.update(listed)
        let all = listed.filter { !SimulatorPicker.isTemplate($0) }
        let current = await claims.snapshot(booted: Set(all.filter(\.isBooted).map(\.udid)))
        return (all, current)
    }

    /// A simulator handed out by a pick, possibly still booting.
    struct Allocation {
        let device: XcodeParsing.SimDevice
        var note: String?
        let boot: Task<Void, Error>?

        /// Waits for the boot, if there is one, and returns the simulator.
        func ready() async throws -> XcodeParsing.SimDevice {
            try await boot?.value
            return device
        }
    }

    /// Carries out a picker decision: creates the simulator if needed and starts booting it. It
    /// doesn't wait for the boot, so callers can let go of the allocation lock first; call `ready()`
    /// on the result before using the simulator.
    func realize(_ choice: SimulatorPicker.Choice, boot: Bool) async throws -> Allocation {
        switch choice {
        case .failure(let message), .full(let message):
            throw ToolError(message)
        case .use(let device, let note):
            if let running = await boots.task(device.udid) { return Allocation(device: device, note: note, boot: running) }
            guard boot, !device.isBooted else { return Allocation(device: device, note: note, boot: nil) }
            let started = await startBoot(device.udid)
            return Allocation(device: device.booted, note: note, boot: started)
        case .create(let name, let like, let note):
            let udid: String
            var created = "Created \(name)"
            if let template = SimulatorPicker.template(for: like, in: await knownDevices.all) {
                udid = try await Simctl.clone(template, name: name)
                created += " from the template \(template.name)"
            } else {
                udid = try await Simctl.create(name: name, like: like)
            }
            let device = XcodeParsing.SimDevice(udid: udid, name: name, state: "Booted", runtime: like.runtime, isAvailable: true, deviceType: like.deviceType)
            let fullNote = [note, "\(created) because every \(SimulatorPicker.baseName(like.name)) was in use."].compactMap { $0 }.joined(separator: " ")
            let started = await startBoot(udid)
            return Allocation(device: device, note: fullNote, boot: started)
        }
    }

    private func startBoot(_ udid: String) async -> Task<Void, Error> {
        let config = self.config
        return await boots.start(udid) { [self] in
            // Before the boot: launchd_sim reads which services to leave off as it starts. If the
            // file can't be written the simulator just boots with everything, as before.
            _ = try? SlimSimulators.prepare(udid: udid, enabled: config.slimSimulators, keep: config.slimSimulatorKeep)
            try await Simctl.boot(udid)
            await SimulatorDriver.shared.reset(udid: udid)
            await geometry.invalidate(udid: udid)
        }
    }

    /// Runs `body` with the simulator marked busy, so idle shutdown leaves it alone however long a
    /// build or test takes, then counts it as just used.
    func whileUsing<T>(_ udid: String, _ body: () async throws -> T) async throws -> T {
        await activity.begin(udid)
        do {
            let value = try await body()
            await activity.end(udid)
            await claims.touch(udid)
            return value
        } catch {
            await activity.end(udid)
            await claims.touch(udid)
            throw error
        }
    }

    /// Checks every minute for simulators nobody has used in `idleShutdownMinutes` and shuts them
    /// down (see `IdleSimulators.plan`), and quits idle Mac apps minirun launched. Runs until
    /// cancelled. While `idleShutdownMinutes` is 0 it only forgets stale stopped Mac apps, but keeps
    /// checking in case a reload turns idle shutdown on.
    public func shutDownIdleSimulators(log: @escaping @Sendable (String) -> Void) async {
        if config.idleShutdownMinutes > 0 { log("Shutting down simulators and quitting Mac apps after \(config.idleShutdownMinutes) idle minutes") }
        while !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            // Stopped Mac apps are forgotten after a while even with idle shutdown off.
            await forgetStaleMacAppsOnce(log: log)
            guard config.idleShutdownMinutes > 0 else { continue }
            do {
                try await shutDownIdleSimulatorsOnce(log: log)
            } catch {
                log("Idle simulator check failed: \(error.localizedDescription)")
            }
            await quitIdleMacAppsOnce(log: log)
        }
    }

    /// After `minirun serve` starts: forgets the pids of Mac apps that quit while it wasn't
    /// running, or that now belong to another program, so it never signals a stranger. Then
    /// forgets stopped apps that are long unused (see `StaleMacApps`).
    public func reconcileMacApps(log: @Sendable (String) -> Void = { _ in }) async {
        await macApps.reconcile { session in MacAppDriver.isRunning(session) }
        await forgetStaleMacAppsOnce(log: log)
    }

    func shutDownIdleSimulatorsOnce(log: @Sendable (String) -> Void) async throws {
        let minutes = config.idleShutdownMinutes
        // Under the allocation lock so a pick can't hand out a simulator while it's shutting down.
        try await allocation.withLock("simulators") { () async throws -> Void in
            // A recording counts as use: it stops by itself, and the simulator is idle only after that.
            let busy = await busySimulators()
            let (all, current) = try await simulators()
            let booted = all.filter(\.isBooted)
            let names = Dictionary(booted.map { ($0.udid, $0.name) }, uniquingKeysWith: { a, _ in a })
            for action in IdleSimulators.plan(booted: booted, claims: current, busy: busy, idleAfter: Double(minutes) * 60) {
                switch action {
                case .unreserve(let udid):
                    await claims.unreserve(udid)
                    log("Released \(names[udid] ?? udid) (\(udid)): not used for \(minutes) min. Keeping it booted as a spare.")
                case .shutdown(let udid):
                    do {
                        try await Simctl.shutdown(udid)
                    } catch {
                        log("Couldn't shut down idle simulator \(udid): \(error.localizedDescription)")
                        continue
                    }
                    await claims.release(udid)
                    await SimulatorDriver.shared.reset(udid: udid)
                    await geometry.invalidate(udid: udid)
                    log("Shut down \(names[udid] ?? udid) (\(udid)): not used for \(minutes) min.")
                }
            }
        }
    }

    /// The booted simulators and recent jobs, for the status snapshot. Mac apps: `macAppStatus`.
    public func status() async -> (simulators: [ServeStatus.Simulator], simulatorError: String?, jobs: [ServeStatus.Job]) {
        let recent = await self.jobs.list().prefix(20).map { ServeStatus.Job($0) }
        let busy = await activity.busy
        let booting = await boots.booting
        let recording = await recordings.recording
        do {
            let (all, current) = try await simulators()
            let booted = all.filter(\.isBooted).map { device in
                ServeStatus.Simulator(
                    udid: device.udid, name: device.name, runtime: device.runtimeName,
                    booting: booting.contains(device.udid),
                    reservedFor: current[device.udid]?.label,
                    bundleID: current[device.udid]?.bundleID,
                    lastUsed: current[device.udid]?.updatedAt,
                    busy: busy.contains(device.udid),
                    viewerURL: config.viewerURL(device: device.udid),
                    recording: recording.contains(device.udid)
                )
            }
            return (booted, nil, recent)
        } catch {
            return ([], error.localizedDescription, recent)
        }
    }

    /// "UDID … — pass it as device" plus the live view link, for results that hand out a simulator.
    func deviceFooter(_ device: XcodeParsing.SimDevice) -> String {
        var text = "Simulator: \(device.name), UDID \(device.udid). Pass device: \"\(device.udid)\" on later calls so they reach this simulator."
        if let link = config.viewerURL(device: device.udid) { text += "\nLive view of this simulator for the user: \(link)" }
        return text
    }

    func newLogURL(_ label: String) -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let safe = label.map { $0.isLetter || $0.isNumber ? $0 : "-" }
        return logsDirectory.appendingPathComponent("\(stamp)-\(String(safe)).log")
    }

    /// Runs `work` as a job and waits `wait_seconds` (default 45, at most `JobStore.maxWait`) for it before returning.
    func runAsJob(_ args: ToolArguments, title: String, log: URL?, _ work: @escaping @Sendable () async throws -> ToolResult) async -> ToolResult {
        let id = await jobs.start(title: title, logPath: log?.path, work)
        let wait = JobStore.waitSeconds(args.double("wait_seconds"))
        return await jobs.report(id, waited: wait)
    }

    /// A screenshot sized so image pixels equal screen points, so coordinates can be used directly.
    func screenshotContent(udid: String, scale: Double? = nil, quality: Int = 70) async throws -> [ToolContent] {
        let size = await geometry.pointSize(udid: udid)
        let shot: (data: Data, width: Int, height: Int)
        if let scale {
            shot = try await SimulatorDriver.shared.screenshotJPEG(udid: udid, scale: scale, quality: quality)
        } else if let size {
            shot = try await SimulatorDriver.shared.screenshotJPEG(udid: udid, targetWidth: Int(size.width.rounded()), quality: quality)
        } else {
            shot = try await SimulatorDriver.shared.screenshotJPEG(udid: udid, scale: 1.0 / 3.0, quality: quality) // 3x screens: ≈ points
        }
        var note = "Screenshot \(shot.width)x\(shot.height)px."
        if let size {
            note += " Screen is \(Int(size.width))x\(Int(size.height)) points"
            note += abs(Double(shot.width) - size.width) < 2 ? " — image pixels equal points, so use them directly for tap/swipe." : "."
        }
        return [.image(data: shot.data, mimeType: "image/jpeg"), .text(note)]
    }
}

/// The window each Mac app's live view shows (window server ids, by Mac app id). Read from
/// synchronous code, so a lock rather than an actor.
final class StreamedMacWindows: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [String: UInt32] = [:]

    subscript(id: String) -> UInt32? {
        get { lock.withLock { windows[id.lowercased()] } }
        set { lock.withLock { windows[id.lowercased()] = newValue } }
    }
}

/// The platform a scheme builds for, as `XcodeBuild.detectPlatform` found it, per checkout,
/// project, scheme and arguments. An entry counts only while the project files are as they
/// were (`fingerprint`); `lastKnown` ignores that, for guessing before the checkout is synced.
actor DetectedPlatforms {
    private var entries: [String: (fingerprint: String, platform: BuildPlatform)] = [:]

    func platform(_ key: String, fingerprint: String?) -> BuildPlatform? {
        guard let fingerprint, let entry = entries[key], entry.fingerprint == fingerprint else { return nil }
        return entry.platform
    }

    func lastKnown(_ key: String) -> BuildPlatform? { entries[key]?.platform }

    func record(_ key: String, fingerprint: String?, platform: BuildPlatform) {
        guard let fingerprint else {
            entries[key] = nil
            return
        }
        entries[key] = (fingerprint, platform)
    }
}

/// The simulators `simctl` listed last, templates included, by UDID.
actor KnownDevices {
    private var devices: [String: XcodeParsing.SimDevice] = [:]
    private(set) var all: [XcodeParsing.SimDevice] = []

    subscript(udid: String) -> XcodeParsing.SimDevice? { devices[udid.uppercased()] }

    func update(_ list: [XcodeParsing.SimDevice]) {
        all = list
        devices = Dictionary(list.map { ($0.udid.uppercased(), $0) }, uniquingKeysWith: { a, _ in a })
    }
}

/// Remembers each simulator's screen size in points (from the accessibility root) and pixels.
actor ScreenGeometryCache {
    private var points: [String: (width: Double, height: Double)] = [:]

    func pointSize(udid: String) async -> (width: Double, height: Double)? {
        if let cached = points[udid] { return cached }
        guard let json = try? await SimulatorDriver.shared.describeUI(udid: udid),
              let size = XcodeParsing.screenPointSize(fromAccessibility: json) else { return nil }
        points[udid] = size
        return size
    }

    func invalidate(udid: String) {
        points[udid] = nil
    }
}
