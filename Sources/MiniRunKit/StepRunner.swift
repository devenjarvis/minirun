import Foundation

/// Where a step taps, and the element there if it was found by name.
public struct StepTap: Equatable, Sendable {
    /// What finds this element and no other, for a driver that presses elements rather than points.
    public enum Query: Equatable, Sendable { case id(String), label(String) }

    public var x: Double
    public var y: Double
    public var query: Query?
    /// Found by name, not given as a point.
    public var isElement = false
    /// Switches need their touch held a moment (see SimulatorDriver.tap).
    public var isSwitch = false
}

/// What the steps are run on: a simulator or a Mac app, or a fake in tests.
public protocol StepDriver: Sendable {
    var platform: StepPlatform { get }
    /// The accessibility tree, as AXe-shaped JSON.
    func readScreen() async throws -> Data
    func tap(_ tap: StepTap) async throws
    func type(_ text: String) async throws
    func pressKey(_ key: String) async throws
    func swipe(from: (x: Double, y: Double), to: (x: Double, y: Double)) async throws
    func openURL(_ url: String) async throws
    /// Throws when the job is cancelled.
    func sleep(_ seconds: Double) async throws
    /// Seconds on a clock that only moves forward.
    func now() -> Double
}

extension StepDriver {
    public func sleep(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }
    public func now() -> Double { ProcessInfo.processInfo.systemUptime }
}

/// Thrown by a driver whose app isn't running any more, so there's no point in reading again.
public struct StepAppGone: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// How a run of steps went, written for the agent that asked for it.
public struct StepReport: Equatable, Sendable {
    public var succeeded: Bool
    public var text: String
}

/// Runs the steps of a `run_steps` call one after another, and stops at the first surprise.
public struct StepRunner {
    /// Before the first look after a step: taps take a moment to show.
    static let firstLook = 0.3
    static let pollInterval = 0.15
    /// How long the screen may stay as it was before "nothing changed" is believed.
    static let quietTime = 0.8
    /// How long to wait for the screen to stop changing: some never do (a clock, an animation).
    static let settleCap = 2.0
    /// How long a screen that can't be read, or a name with several matches, gets to sort itself
    /// out. Both happen in the middle of a transition.
    static let graceTime = 1.5
    /// The longest one call may run.
    public static let maxSeconds = 300.0

    private let steps: [Step]
    private let driver: any StepDriver
    private let started: Double
    /// The last screen read, and whether it had stopped changing.
    private var tree: ScreenTree?
    private var json = Data()
    private var isSettled = false
    /// The app that must stay in front. Nil until the first step that acts, and after open_url,
    /// which is meant to change it.
    private var app: ScreenTree.App?
    /// Apps that were in front earlier in the flow: going back to one is no surprise.
    private var knownApps: [ScreenTree.App] = []
    /// What the steps typed, kept out of the result.
    private var typed: [String] = []
    private var done: [String] = []
    /// What the current step did, once it has: then a stop comes after the step, not in it.
    private var acted: String?
    private var lastActionChangedNothing = false

    private struct Stop: Error {
        var reason: String
        /// The screen that was read is out of date, or none was.
        var readAgain = false
    }

    private init(steps: [Step], driver: any StepDriver) {
        self.steps = steps
        self.driver = driver
        started = driver.now()
    }

    /// Runs `steps` on `name`. Throws only when cancelled; everything else is in the report.
    public static func run(_ steps: [Step], on name: String, driver: any StepDriver) async throws -> StepReport {
        var runner = StepRunner(steps: steps, driver: driver)
        return try await runner.run(on: name)
    }

    private mutating func run(on name: String) async throws -> StepReport {
        for (index, step) in steps.enumerated() {
            try Task.checkCancellation()
            acted = nil
            do {
                if driver.now() - started >= Self.maxSeconds { throw Stop(reason: outOfTime) }
                let line = try await perform(step)
                done.append("\(index + 1). \(line)")
            } catch {
                let stop: Stop
                if let known = error as? Stop { stop = known } else {
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    stop = Stop(reason: error.localizedDescription, readAgain: true)
                }
                return try await failure(stop, at: index)
            }
        }
        let count = steps.count == 1 ? "The step is done" : "All \(steps.count) steps are done"
        return StepReport(succeeded: true, text: "\(count) on \(name).\n" + done.joined(separator: "\n"))
    }

    private var outOfTime: String { "the steps together took longer than \(Int(Self.maxSeconds / 60)) minutes, the most one call may run. Send the rest in another call." }

    // MARK: One step

    /// Does one step and returns its line for the result.
    private mutating func perform(_ step: Step) async throws -> String {
        switch step.action {
        case .tap(let target):
            let tap = try await find(target, timeout: step.timeout)
            return try await act(step) { driver, _ in
                try await driver.tap(tap.tap)
                return tap.note
            }
        case .tapPoint(let x, let y):
            return try await act(step) { driver, tree in
                if let bounds = tree.bounds, x < bounds.x || y < bounds.y || x >= bounds.x + bounds.width || y >= bounds.y + bounds.height {
                    throw Stop(reason: "(\(Int(x)), \(Int(y))) is outside the \(Int(bounds.width))x\(Int(bounds.height)) \(driver.platform == .mac ? "window" : "screen"). Nothing was tapped.")
                }
                try await driver.tap(StepTap(x: x, y: y))
                return "tapped"
            }
        case .type(let text, let target, let submit):
            var note = "typed"
            var before: ScreenTree?
            if let target {
                let tap = try await find(target, timeout: step.timeout)
                before = tree
                // Let the field take focus, or the first characters are lost.
                _ = try await act(step) { driver, _ in
                    try await driver.tap(tap.tap)
                    return tap.note + ", but typed nothing"
                }
                acted = nil
                note = tap.note + " and typed"
            }
            typed.append(text)
            let line = note
            return try await act(step, since: before) { driver, _ in
                try await driver.type(text)
                if submit { try await driver.pressKey("return") }
                return line
            }
        case .pressKey(let key):
            return try await act(step) { driver, _ in
                try await driver.pressKey(key)
                return "pressed"
            }
        case .swipe(let direction):
            return try await act(step) { driver, tree in
                guard let bounds = tree.bounds else { throw Stop(reason: "the size of the \(driver.platform == .mac ? "window" : "screen") isn't known, so there's no telling where to swipe.") }
                let path = Step.swipePath(direction.rawValue, width: bounds.width, height: bounds.height)
                try await driver.swipe(from: path.from, to: path.to)
                return "swiped"
            }
        case .openURL(let url):
            return try await act(step, changesApp: true) { driver, _ in
                try await driver.openURL(url)
                return "opened"
            }
        case .expect(let target, let text):
            return try await expect(step, target: target, text: text, present: true)
        case .expectGone(let target, let text):
            return try await expect(step, target: target, text: text, present: false)
        }
    }

    /// Runs `action`, waits for the screen to settle and says what changed since `since` (the
    /// screen just before, if not given).
    private mutating func act(_ step: Step, since: ScreenTree? = nil, changesApp: Bool = false,
                              _ action: (any StepDriver, ScreenTree) async throws -> String) async throws -> String {
        let current: ScreenTree
        if let tree { current = tree } else { current = try await read() }
        // Under a prompt from iOS there's no telling which app it is yet.
        if app == nil, current.systemPrompt == nil { app = current.app }
        let before = since ?? current
        if changesApp { remember(app) }
        let note = try await action(driver, current)
        if changesApp { app = nil }
        acted = "\(step.summary): \(note)"
        try await settle(from: current)

        guard let after = tree else { return "\(step.summary): \(note)" }
        var changes = after.changes(since: before)
        lastActionChangedNothing = changes.isEmpty
        if changes.isEmpty { return "\(step.summary): \(note); nothing changed on screen" }
        if let was = before.app, let now = after.app, !now.isSame(as: was) {
            changes.insert(after.systemPrompt.map { "iOS is asking: \"\(ScreenElement.short($0))\"" } ?? "in front now: \(now.description)", at: 0)
        }
        if !isSettled { changes.append("(still changing after \(Self.seconds(Self.settleCap)))") }
        return ([("\(step.summary): \(note)")] + changes.map { "   " + hideTyped($0) }).joined(separator: "\n")
    }

    /// Waits for something to be on screen, or not to be.
    private mutating func expect(_ step: Step, target: String?, text: String?, present: Bool) async throws -> String {
        let deadline = self.deadline(step.timeout)
        while true {
            let current: ScreenTree
            if let tree { current = tree } else { current = try await read() }
            let found = Self.showing(target, text, in: current)
            if let found, present {
                let element = hideTyped(current.elements[found].summary)
                return "\(step.summary): found \(element)"
            }
            if found == nil, !present { return "\(step.summary): not on screen" }
            if driver.now() >= deadline {
                try checkTime()
                throw Stop(reason: missed(step, target, text, found: found, in: current))
            }
            try await driver.sleep(Self.pollInterval)
            _ = try await read()
        }
    }

    /// The visible element that shows what an expect step asks for.
    private static func showing(_ target: String?, _ text: String?, in tree: ScreenTree) -> Int? {
        if let target, let text {
            let wanted = ScreenTree.fold(text)
            return tree.matches(target, partly: true)?.indices.first { index in
                tree.isVisible(index) && tree.elements[index].texts.contains { ScreenTree.fold($0).contains(wanted) }
            }
        }
        return tree.matches(target ?? text ?? "", partly: true)?.indices.first { tree.isVisible($0) }
    }

    private func missed(_ step: Step, _ target: String?, _ text: String?, found: Int?, in tree: ScreenTree) -> String {
        let waited = step.timeout > 0 ? " after waiting \(Self.seconds(step.timeout))" : ""
        let what = Step.what(target, text)
        if let found { return "\(what) is still on screen\(waited): \(hideTyped(tree.elements[found].summaryWithFrame))." }
        if let target, text != nil, let index = tree.matches(target, partly: true)?.indices.first(where: { tree.isVisible($0) }) {
            return "\"\(ScreenElement.short(target))\" is there but doesn't show that\(waited). It's \(hideTyped(tree.elements[index].summaryWithFrame))."
        }
        if let index = tree.matches(target ?? text ?? "", partly: true)?.indices.first {
            return "\(what) is off the screen: \(hideTyped(tree.elements[index].summaryWithFrame)). \(scrollHint(to: index, in: tree))"
        }
        return "\(what) isn't on screen\(waited)." + closest(to: target ?? text ?? "", in: tree)
    }

    // MARK: Finding what to tap

    /// Waits for `target` to be there, enabled and in one place, and returns where to tap it.
    private mutating func find(_ target: String, timeout: Double) async throws -> (tap: StepTap, note: String) {
        let deadline = self.deadline(timeout)
        // A screen that had settled can be trusted. Otherwise the element may still be sliding in,
        // and has to be in the same place twice.
        var trusted = isSettled && tree != nil
        var previous: ScreenTree.TapTarget?
        var ambiguousSince: Double?
        while true {
            let current: ScreenTree
            if let tree { current = tree } else { current = try await read() }
            let choice = current.tapChoice(target)
            let now = driver.now()
            if case .found(let found) = choice {
                if trusted || previous.map({ $0.x == found.x && $0.y == found.y }) == true || now >= deadline {
                    let element = current.elements[found.index]
                    return (Self.tap(found, in: current), "tapped \(hideTyped(element.summary)) at (\(Int(found.x)), \(Int(found.y)))")
                }
                previous = found
            } else {
                previous = nil
            }
            if case .ambiguous = choice { ambiguousSince = ambiguousSince ?? now } else { ambiguousSince = nil }
            if now >= deadline || ambiguousSince.map({ now - $0 >= Self.graceTime }) == true {
                try checkTime()
                throw Stop(reason: refusal(choice, target, timeout: timeout, in: current))
            }
            trusted = false
            try await driver.sleep(Self.pollInterval)
            _ = try await read()
        }
    }

    private static func tap(_ found: ScreenTree.TapTarget, in tree: ScreenTree) -> StepTap {
        let element = tree.elements[found.index]
        var tap = StepTap(x: found.x, y: found.y, isElement: true, isSwitch: element.isSwitch)
        // Ignoring case, as MacAccessibility.matches does.
        func isUnique(_ text: String, _ key: (ScreenElement) -> String?) -> Bool {
            tree.elements.filter { key($0)?.lowercased() == text.lowercased() }.count == 1
        }
        if let id = element.id, isUnique(id, { $0.id }) { tap.query = .id(id) }
        else if let label = element.label, isUnique(label, { $0.label }) { tap.query = .label(label) }
        return tap
    }

    private func refusal(_ choice: ScreenTree.TapChoice, _ target: String, timeout: Double, in tree: ScreenTree) -> String {
        let name = "\"\(ScreenElement.short(target))\""
        let waited = timeout > 0 ? " after waiting \(Self.seconds(timeout))" : ""
        func element(_ index: Int) -> String { hideTyped(tree.elements[index].summaryWithFrame) }
        switch choice {
        case .found: return "" // find() returned it
        case .missing:
            return "nothing on screen has the id, label or value \(name)\(waited)." + closest(to: target, in: tree)
        case .ambiguous(let indices):
            let ids = indices.compactMap { tree.elements[$0].id }
            let advice = Set(ids).count == indices.count ? "Use the id of the one you mean as `target`." : "Tap the one you mean with `x` and `y`."
            let list = indices.prefix(8).map { "   " + element($0) } + (indices.count > 8 ? ["   and \(indices.count - 8) more"] : [])
            return "\(name) could be any of these \(indices.count), so nothing was tapped. \(advice)\n" + list.joined(separator: "\n")
        case .disabled(let index):
            return "\(element(index)) is disabled\(timeout > 0 ? ", and still was\(waited)" : ""). Nothing was tapped."
        case .noSize(let index):
            return "\(element(index)) has no size on screen, so there's nowhere to tap."
        case .offScreen(let index, _):
            return "\(element(index)) is off the screen, so it can't be tapped. \(scrollHint(to: index, in: tree))"
        }
    }

    /// How to bring an element that's off the screen into it.
    private func scrollHint(to index: Int, in tree: ScreenTree) -> String {
        guard let bounds = tree.bounds, let frame = tree.elements[index].frame else { return "" }
        let isBelow = frame.midY >= bounds.y + bounds.height, isAbove = frame.midY < bounds.y
        let isRight = frame.midX >= bounds.x + bounds.width
        if driver.platform == .mac {
            // A swipe is a mouse drag there.
            return "Call scroll with direction \"\(isBelow ? "down" : isAbove ? "up" : isRight ? "right" : "left")\" first."
        }
        return "Put a swipe step with direction \"\(isBelow ? "up" : isAbove ? "down" : isRight ? "left" : "right")\" before this one."
    }

    private func closest(to target: String, in tree: ScreenTree) -> String {
        let near = tree.closest(to: target).map { index in
            hideTyped(tree.elements[index].summary) + (tree.isVisible(index) ? "" : " (off the screen)")
        }
        return near.isEmpty ? "" : " Closest: " + near.joined(separator: ", ") + "."
    }

    // MARK: Reading the screen

    /// Reads the tree, giving a failed read a few more tries, and checks the app is still the one
    /// the steps are for.
    @discardableResult
    private mutating func read() async throws -> ScreenTree {
        let giveUp = driver.now() + Self.graceTime
        while true {
            try Task.checkCancellation()
            do {
                let data = try await driver.readScreen()
                guard let new = ScreenTree(json: data) else { throw ToolError("the accessibility tree came back empty or garbled.") }
                tree = new
                json = data
                isSettled = false
                try checkApp(new)
                return new
            } catch let gone as StepAppGone {
                tree = nil
                throw Stop(reason: gone.message)
            } catch let stop as Stop {
                throw stop
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                guard driver.now() < giveUp else {
                    tree = nil
                    throw Stop(reason: "the screen couldn't be read: \(error.localizedDescription)")
                }
                try await driver.sleep(Self.pollInterval)
            }
        }
    }

    private mutating func checkApp(_ new: ScreenTree) throws {
        guard let expected = app, let front = new.app, !front.isSame(as: expected) else { return }
        // A permission prompt is over the app, not instead of it. Steps can answer it; if none
        // does, the next target isn't found and the prompt is in the result.
        if new.systemPrompt != nil { return }
        if knownApps.contains(where: { $0.isSame(as: front) }) {
            remember(expected)
            app = front
            return
        }
        if let name = expected.name, front.name == name, let pid = expected.pid, let newPid = front.pid {
            throw Stop(reason: "\"\(name)\" was restarted (pid \(pid) is now \(newPid)), so it probably crashed. app_logs shows what it printed.", readAgain: true)
        }
        throw Stop(
            reason: "the app in front changed from \(expected.description) to \(front.description). " +
                "If that's what you wanted, carry on from here in another call. If not, the app may have crashed or quit: app_logs shows what it printed, and launch_app starts it again.",
            readAgain: true
        )
    }

    private mutating func remember(_ app: ScreenTree.App?) {
        if let app, !knownApps.contains(where: { $0.isSame(as: app) }) { knownApps.append(app) }
    }

    /// Reads the screen until two reads in a row are the same. One that's still as it was before
    /// the action gets a little longer, in case the change is on its way.
    private mutating func settle(from before: ScreenTree) async throws {
        let start = driver.now()
        var last: ScreenTree?
        try await driver.sleep(Self.firstLook)
        while true {
            let new = try await read()
            let elapsed = driver.now() - start
            if new == last, new != before || elapsed >= Self.quietTime {
                isSettled = true
                return
            }
            if elapsed >= Self.settleCap { return }
            last = new
            try await driver.sleep(Self.pollInterval)
        }
    }

    /// When a wait that starts now ends: never later than the whole call may run.
    private func deadline(_ timeout: Double) -> Double { min(driver.now() + timeout, started + Self.maxSeconds) }

    /// Says so when a wait was cut short by the limit for the whole call.
    private func checkTime() throws {
        if driver.now() - started >= Self.maxSeconds { throw Stop(reason: outOfTime) }
    }

    // MARK: The result

    private mutating func failure(_ stop: Stop, at index: Int) async throws -> StepReport {
        let step = steps[index]
        var text = "Stopped \(acted == nil ? "at" : "after") step \(index + 1) of \(steps.count), \(step.summary): \(stop.reason)"
        if let acted { done.append("\(index + 1). \(acted)") }
        if lastActionChangedNothing, acted == nil, Self.looksForSomething(step) {
            text += "\nThe last step that did something changed nothing on screen, so it may not have worked."
        }
        if !done.isEmpty { text += "\n\nDone:\n" + done.joined(separator: "\n") }
        let rest = steps.enumerated().dropFirst(index + 1).map { "\($0.offset + 1). \($0.element.summary)" }
        if !rest.isEmpty { text += "\n\nNot run: " + rest.joined(separator: "; ") }

        if stop.readAgain {
            // Show where things ended up, whichever app that is.
            app = nil
            do {
                try await driver.sleep(Self.firstLook)
                try await read()
            } catch let error where !(error is Stop) { throw error } catch {}
        }
        if tree != nil {
            text += "\n\nOn screen now:\n" + XcodeParsing.summarizeAccessibility(json, brief: true)
                .replacingOccurrences(of: "(truncated; pass format=json for the full tree)", with: "(truncated; describe_ui with format \"json\" has the full tree)")
        }
        return StepReport(succeeded: false, text: text)
    }

    private static func looksForSomething(_ step: Step) -> Bool {
        switch step.action {
        case .tap, .expect, .expectGone: return true
        case .type(_, let target, _): return target != nil
        default: return false
        }
    }

    /// `text` without what the steps typed: it may be a password. Under 4 characters only a whole
    /// match counts, or every "a" on the screen would go.
    private func hideTyped(_ text: String) -> String {
        var hidden = text
        for secret in Set(typed).sorted(by: { ($0.count, $0) > ($1.count, $1) }) {
            let secret = ScreenElement.short(secret.trimmingCharacters(in: .whitespacesAndNewlines))
            guard !secret.isEmpty else { continue }
            let marker = "‹\(Step.count(secret)) typed›"
            if secret.count >= 4 {
                hidden = hidden.replacingOccurrences(of: secret, with: marker, options: .caseInsensitive)
            } else {
                hidden = hidden.replacingOccurrences(of: "\"\(secret)\"", with: "\"\(marker)\"", options: .caseInsensitive)
            }
        }
        return hidden
    }

    static func seconds(_ value: Double) -> String { value == value.rounded() ? "\(Int(value)) s" : "\(value) s" }
}
