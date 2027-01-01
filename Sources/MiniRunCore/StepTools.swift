import Foundation
import MiniRunKit
import MiniRunMac
import MiniRunSim

/// run_steps: a whole flow in one call. MiniRunKit's StepRunner does the work; here are the
/// simulator and the Mac app it does it on, through the same functions the single tools use.
extension ToolRegistry {
    private static let stepSchema: JSONValue = [
        "type": "object",
        "properties": [
            "action": Schema.string("What to do.", enum: Step.actions),
            "target": Schema.string("tap, type, expect, expect_gone: the element's accessibility id, label or value, as describe_ui shows it."),
            "x": Schema.number("tap: x in points, instead of target."),
            "y": Schema.number("tap: y in points."),
            "text": Schema.string("type: the text to type. expect, expect_gone: text on the screen; with target, text that element shows."),
            "submit": Schema.boolean("type: press Return afterwards."),
            "key": Schema.string("press_key: return, delete, tab, escape, space, up, down, left or right. On a Mac app also others, and shortcuts like \"cmd+s\"."),
            "direction": Schema.string("swipe: the way the finger moves; \"up\" shows what's further down.", enum: Step.Direction.allCases.map(\.rawValue)),
            "url": Schema.string("open_url: a web page or deep link."),
            "timeout_seconds": Schema.number("How long to wait for target or text (default \(Int(Step.defaultTimeout))).", minimum: 0, maximum: Step.maxTimeout),
        ],
        "required": ["action"],
        "additionalProperties": false,
    ]

    func registerStepTools() {
        register(ToolDefinition(
            name: "run_steps",
            description: "Run a whole flow in one call: taps, typing and checks, one after another, e.g. " +
                "[{action: \"tap\", target: \"loginButton\"}, {action: \"type\", target: \"emailField\", text: \"a@b.co\"}, {action: \"expect\", target: \"Welcome\"}]. " +
                "Prefer it to separate tap and type_text calls once you've seen the screen, and put an expect after each step that matters. " +
                "Each step waits for its target, then for the screen to settle, and reports what changed. " +
                "It stops at the first thing that goes wrong (a target that's missing, ambiguous or disabled, an expect that fails, the app crashing or another app coming to the front) " +
                "and returns what was done, why it stopped, the UI tree and a screenshot, so you can fix it in the next call. " +
                "All steps are checked before the first runs. At most \(Step.maxSteps) steps and \(Int(StepRunner.maxSeconds / 60)) minutes. " +
                "Runs as a job: if it's still going after wait_seconds you get a job_id for get_job.",
            properties: Self.deviceProperty.merging(Self.macProperties) { a, _ in a }.merging(Self.waitProperty) { a, _ in a }.merging([
                "steps": ["type": "array", "items": Self.stepSchema, "description": "The steps, in order."],
                "screenshot": Schema.boolean("Return a picture of the final screen (default true). When a step fails you always get one."),
            ]) { a, _ in a },
            required: ["steps"]
        )) { [self] args in
            let isMac = MacAppID.isMacDevice(args.string("device"))
            let steps = try Step.parse(args.raw["steps"], platform: isMac ? .mac : .simulator)
            let count = steps.count == 1 ? "1 step" : "\(steps.count) steps"
            let screenshot = args.bool("screenshot") ?? true
            if isMac {
                let session = try await macApp(args)
                let window = macWindow(args)
                let driver = MacStepDriver(session: session, pid: session.pid!, window: window, input: try macInput(args))
                return await runAsJob(args, title: "run \(count) on \(session.name)", log: nil) { [self] in
                    try await whileUsingMac(session.id) {
                        try await stepResult(steps, on: session.name, driver: driver, screenshot: screenshot) {
                            try await macScreenshotContent(session, window: window)
                        }
                    }
                }
            }
            let sim = try await self.device(args)
            return await runAsJob(args, title: "run \(count) on \(sim.name)", log: nil) { [self] in
                try await whileUsing(sim.udid) {
                    try await stepResult(steps, on: sim.name, driver: SimulatorStepDriver(udid: sim.udid), screenshot: screenshot) {
                        try await screenshotContent(udid: sim.udid)
                    }
                }
            }
        }
    }

    private func stepResult(_ steps: [Step], on name: String, driver: any StepDriver, screenshot: Bool,
                            picture: () async throws -> [ToolContent]) async throws -> ToolResult {
        let report = try await StepRunner.run(steps, on: name, driver: driver)
        var content: [ToolContent] = [.text(report.text)]
        if screenshot || !report.succeeded {
            do {
                content += try await picture()
            } catch {
                // The steps ran; an app that quit, or a Mac app with no window, has nothing to show.
                content.append(.text("No screenshot: \(error.localizedDescription)"))
            }
        }
        return ToolResult(content, isError: !report.succeeded)
    }
}

private struct SimulatorStepDriver: StepDriver {
    let udid: String
    let platform = StepPlatform.simulator

    func readScreen() async throws -> Data {
        try await SimulatorDriver.shared.describeUI(udid: udid)
    }

    func tap(_ tap: StepTap) async throws {
        _ = try await SimulatorDriver.shared.tap(udid: udid, x: tap.x, y: tap.y, isSwitch: tap.isSwitch)
    }

    func type(_ text: String) async throws {
        try await SimulatorDriver.shared.typeText(udid: udid, text: text)
    }

    func pressKey(_ key: String) async throws {
        try await SimulatorDriver.shared.pressKey(udid: udid, name: key)
    }

    func swipe(from: (x: Double, y: Double), to: (x: Double, y: Double)) async throws {
        try await SimulatorDriver.shared.swipe(udid: udid, from: from, to: to)
    }

    func openURL(_ url: String) async throws {
        try await Simctl.openURL(udid, url: url)
    }
}

private struct MacStepDriver: StepDriver {
    let session: MacAppSession
    let pid: Int32
    let window: MacWindowSelector
    let input: MacInputPath?
    let platform = StepPlatform.mac

    func readScreen() async throws -> Data {
        guard MacAppDriver.isRunning(session) else {
            throw StepAppGone("\(session.name) isn't running any more: it quit or crashed. app_logs shows what it printed, and launch_app with this device starts it again.")
        }
        return try await MacAppDriver.shared.describeUI(pid: pid, window: window).json
    }

    /// An element is pressed through Accessibility, as the tap tool does with an id or label. One
    /// without a name of its own, or a point, goes the way the tap tool takes x and y.
    func tap(_ tap: StepTap) async throws {
        if let query = tap.query {
            let element: MacElementQuery
            switch query {
            case .id(let id): element = .id(id)
            case .label(let label): element = .label(label)
            }
            _ = try await MacAppDriver.shared.press(pid: pid, window: window, query: element)
            return
        }
        let path: MacInputPath
        if let input { path = input } else { path = await MacAppDriver.shared.inputPath(pid: pid) }
        if tap.isElement || path == .pid,
           try await MacAppDriver.shared.pressElement(pid: pid, window: window, x: tap.x, y: tap.y) != nil { return }
        try await MacAppDriver.shared.click(pid: pid, window: window, x: tap.x, y: tap.y, path: input)
    }

    func type(_ text: String) async throws {
        try await MacAppDriver.shared.typeText(pid: pid, text: text, path: input)
    }

    func pressKey(_ key: String) async throws {
        let (key, modifiers) = try MacToolSupport.keyAndModifiers(key: key, modifiers: [])
        try await MacAppDriver.shared.pressKey(pid: pid, key: key, modifiers: modifiers, path: input)
    }

    func swipe(from: (x: Double, y: Double), to: (x: Double, y: Double)) async throws {
        try await MacAppDriver.shared.drag(pid: pid, window: window, from: from, to: to, duration: 0.4, path: input)
    }

    func openURL(_ url: String) async throws {
        _ = try await MacAppDriver.shared.openURL(url, pid: pid, bundleID: session.bundleID, appPath: session.appPath)
    }
}
