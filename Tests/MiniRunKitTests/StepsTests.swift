import XCTest
@testable import MiniRunKit

/// A screen that does what a test tells it to, on a clock only `sleep` and reads move.
private final class FakeDriver: StepDriver, @unchecked Sendable {
    let platform: StepPlatform
    var time = 0.0
    /// The elements under the root. Rebuilt on every read, so it can depend on `time`.
    var screen: (FakeDriver) -> [JSONValue]
    var app: (name: String, pid: Int)? = ("Hello", 10)
    var log: [String] = []
    var onAction: (FakeDriver, String) throws -> Void = { _, _ in }
    var onRead: (FakeDriver) throws -> Void = { _ in }
    /// Changes an action starts, which show up after a while.
    private var pending: [(at: Double, change: (FakeDriver) -> Void)] = []
    private(set) var reads = 0
    private(set) var taps: [StepTap] = []

    init(_ platform: StepPlatform = .simulator, screen: @escaping (FakeDriver) -> [JSONValue] = { _ in [] }) {
        self.platform = platform
        self.screen = screen
    }

    func later(_ delay: Double, _ change: @escaping (FakeDriver) -> Void) { pending.append((time + delay, change)) }

    private func advance(_ seconds: Double) {
        time += seconds
        let due = pending.filter { $0.at <= time }
        pending.removeAll { $0.at <= time }
        due.forEach { $0.change(self) }
    }

    func readScreen() async throws -> Data {
        reads += 1
        advance(0.05)
        try onRead(self)
        let frame: JSONValue = ["x": 0, "y": 0, "width": 400, "height": 800]
        var root: [String: JSONValue] = ["type": "Window", "AXLabel": "Hello", "frame": frame, "children": .array(screen(self))]
        if let app { root.merge(["type": "Application", "AXLabel": .string(app.name), "pid": JSONValue(app.pid)]) { $1 } }
        return JSONValue.array([.object(root)]).encoded()
    }

    private func act(_ what: String) throws {
        log.append(what)
        try onAction(self, what)
    }
    func tap(_ tap: StepTap) async throws {
        taps.append(tap)
        try act("tap \(Int(tap.x)),\(Int(tap.y))")
    }
    func type(_ text: String) async throws { try act("type \(text)") }
    func pressKey(_ key: String) async throws { try act("key \(key)") }
    func swipe(from: (x: Double, y: Double), to: (x: Double, y: Double)) async throws { try act("swipe \(Int(from.x)),\(Int(from.y)) \(Int(to.x)),\(Int(to.y))") }
    func openURL(_ url: String) async throws { try act("open \(url)") }
    func sleep(_ seconds: Double) async throws {
        try Task.checkCancellation()
        advance(seconds)
    }
    func now() -> Double { time }
}

private func element(_ type: String, _ label: String? = nil, id: String? = nil, value: String? = nil, at frame: (Double, Double, Double, Double) = (100, 100, 200, 40),
                     enabled: Bool = true, _ extra: [String: JSONValue] = [:], children: [JSONValue] = []) -> JSONValue {
    var node: [String: JSONValue] = [
        "type": .string(type), "AXLabel": JSONValue(label), "AXUniqueId": JSONValue(id), "AXValue": JSONValue(value), "enabled": .bool(enabled),
        "frame": ["x": .number(frame.0), "y": .number(frame.1), "width": .number(frame.2), "height": .number(frame.3)],
    ]
    if !children.isEmpty { node["children"] = .array(children) }
    return .object(node.merging(extra) { $1 })
}

private func tree(_ nodes: JSONValue..., bounds: Bool = true) -> ScreenTree {
    var root: [String: JSONValue] = ["type": "Application", "AXLabel": "Hello", "pid": 10, "children": .array(nodes)]
    if bounds { root["frame"] = ["x": 0, "y": 0, "width": 400, "height": 800] }
    return ScreenTree(json: JSONValue.array([.object(root)]).encoded())!
}

final class StepParsingTests: XCTestCase {
    private func problem(_ json: String, _ platform: StepPlatform = .simulator, file: StaticString = #filePath, line: UInt = #line) -> String {
        do {
            _ = try Step.parse(try JSONValue.parse(json), platform: platform)
            XCTFail("expected an error", file: file, line: line)
            return ""
        } catch { return error.localizedDescription }
    }

    func testReadsEveryAction() throws {
        let json = """
        [{"action":"tap","target":"signIn"}, {"action":"tap","x":10,"y":20.5}, {"action":"type","text":" hi ","target":"name","submit":true},
         {"action":"press_key","key":"return"}, {"action":"swipe","direction":"up"}, {"action":"open_url","url":"myapp://x"},
         {"action":"expect","target":"a","text":"b","timeout_seconds":0.5}, {"action":"expect_gone","text":"Loading","target":null}]
        """
        let steps = try Step.parse(JSONValue.parse(json), platform: .simulator)
        XCTAssertEqual(steps.map(\.action), [
            .tap(target: "signIn"), .tapPoint(x: 10, y: 20.5), .type(text: " hi ", target: "name", submit: true),
            .pressKey("return"), .swipe(.up), .openURL("myapp://x"), .expect(target: "a", text: "b"), .expectGone(target: nil, text: "Loading"),
        ])
        XCTAssertEqual(steps.map(\.timeout), [5, 5, 5, 5, 5, 5, 0.5, 5])
        XCTAssertEqual(steps[2].summary, "type 4 characters into \"name\" and press return")
        XCTAssertEqual(steps[6].summary, "expect \"a\" showing \"b\"")
    }

    func testSaysWhichStepIsWrong() {
        XCTAssertTrue(problem("null").contains("must be a list"))
        XCTAssertTrue(problem("[]").contains("empty"))
        XCTAssertTrue(problem("[" + Array(repeating: #"{"action":"tap","target":"a"}"#, count: 51).joined(separator: ",") + "]").contains("at most 50"))
        let second = problem(#"[{"action":"tap","target":"a"},{"action":"click","target":"b"}]"#)
        XCTAssertTrue(second.hasPrefix("Step 2: unknown action \"click\""), second)
        XCTAssertTrue(second.hasSuffix("Nothing was run."), second)
        XCTAssertTrue(problem(#"["tap"]"#).contains("must be an object"))
        XCTAssertTrue(problem(#"[{"target":"a"}]"#).contains("no `action`"))
        XCTAssertTrue(problem(#"[{"action":"tap"}]"#).contains("tap needs `target`"))
        XCTAssertTrue(problem(#"[{"action":"tap","x":3}]"#).contains("`y`"))
        XCTAssertTrue(problem(#"[{"action":"tap","target":"a","x":3,"y":4}]"#).contains("not both"))
        XCTAssertTrue(problem(#"[{"action":"tap","id":"a"}]"#).contains("Put an id, label or value in `target`"))
        XCTAssertTrue(problem(#"[{"action":"type"}]"#).contains("needs `text`"))
        XCTAssertTrue(problem(#"[{"action":"press_key","key":"f5"}]"#).contains("unknown key"))
        XCTAssertTrue(problem(#"[{"action":"swipe","direction":"sideways"}]"#).contains("Use up, down"))
        XCTAssertTrue(problem(#"[{"action":"open_url","url":"example"}]"#).contains("scheme"))
        XCTAssertTrue(problem(#"[{"action":"expect"}]"#).contains("needs `target`"))
        XCTAssertTrue(problem(#"[{"action":"expect","text":"a","timeout_seconds":500}]"#).contains("0 to 120"))
    }

    func testTextASimulatorCantType() throws {
        let message = problem(#"[{"action":"type","text":"café"}]"#)
        XCTAssertTrue(message.contains("character 4 of `text`"), message)
        XCTAssertTrue(message.contains("set_pasteboard"), message)
        XCTAssertFalse(message.contains("caf"), message)
        XCTAssertEqual(Step.untypeable("a\tb"), 2)
        XCTAssertNil(Step.untypeable("aZ09 ~!\"\\\n"))
        XCTAssertNoThrow(try Step.parse(JSONValue.parse(#"[{"action":"type","text":"café 🎉"}]"#), platform: .mac))
    }

    func testMacKeys() {
        XCTAssertNoThrow(try Step.parse(JSONValue.parse(#"[{"action":"press_key","key":"cmd+shift+n"},{"action":"press_key","key":"f5"}]"#), platform: .mac))
        XCTAssertTrue(problem(#"[{"action":"press_key","key":"wat"}]"#, .mac).hasPrefix("Step 1:"))
    }

    func testSwipePath() {
        let up = Step.swipePath("up", width: 400, height: 800)
        XCTAssertEqual([up.from.x, up.from.y, up.to.x, up.to.y], [200, 640, 200, 160])
        let right = Step.swipePath("right", width: 400, height: 800)
        XCTAssertEqual([right.from.x, right.to.x], [80, 320])
    }
}

final class ScreenTreeTests: XCTestCase {
    private func label(_ tree: ScreenTree, _ target: String, partly: Bool = false) -> [String?]? {
        tree.matches(target, partly: partly)?.indices.map { tree.elements[$0].label }
    }

    func testMatchesIDThenLabelThenValue() {
        let screen = tree(
            element("Button", "by value", value: "Save"), element("Button", "Save"), element("Button", "by id", id: "Save"), element("Button", "SAVE")
        )
        XCTAssertEqual(label(screen, "Save"), ["by id"])
        XCTAssertEqual(label(screen, "save"), ["by id"]) // ignoring case, still id first
        XCTAssertEqual(label(screen, "SAVE"), ["SAVE"]) // exact beats any case-insensitive match
        XCTAssertEqual(label(tree(element("Button", "x", value: "1")), "1"), ["x"])
    }

    func testPartialAndTypographicMatches() {
        let screen = tree(element("Button", "Don’t Allow"), element("StaticText", "Taps: 12", id: "countLabel"))
        XCTAssertEqual(label(screen, "Don't Allow"), ["Don’t Allow"])
        XCTAssertNil(label(screen, "taps"))
        XCTAssertEqual(label(screen, "taps", partly: true), ["Taps: 12"])
        XCTAssertNil(label(screen, "count", partly: true)) // not by part of an id
    }

    func testTheAppAndWindowArentTargets() {
        XCTAssertNil(label(tree(), "Hello", partly: true))
        let window = ScreenTree(json: JSONValue.array([element("Window", "Notes", children: [element("StaticText", "Notes", at: (120, 105, 40, 10))])]).encoded())!
        XCTAssertEqual(label(window, "Notes"), ["Notes", "Notes"])
        XCTAssertEqual(tapped(window, "Notes"), "StaticText 140,110")
    }

    private func tapped(_ screen: ScreenTree, _ target: String) -> String {
        switch screen.tapChoice(target) {
        case .found(let found): return "\(screen.elements[found.index].type) \(Int(found.x)),\(Int(found.y))"
        case .ambiguous(let indices): return "ambiguous \(indices.count)"
        case .missing: return "missing"
        case .disabled: return "disabled"
        case .noSize: return "no size"
        case .offScreen(_, let direction): return "off \(direction)"
        }
    }

    func testTapChoosesTheControl() {
        XCTAssertEqual(tapped(tree(element("Button", "Save", children: [element("StaticText", "Save")])), "Save"), "Button 200,120")
        // A title that says the same as the button.
        XCTAssertEqual(tapped(tree(element("StaticText", "Save", at: (0, 0, 50, 20)), element("Button", "Save")), "Save"), "Button 200,120")
        XCTAssertEqual(tapped(tree(element("Group", "Save", children: [element("StaticText", "Save")])), "Save"), "Group 200,120")
        // A cell and the button that fills it.
        XCTAssertEqual(tapped(tree(element("Cell", "Row", children: [element("Button", "Row")])), "Row"), "Cell 200,120")
        XCTAssertEqual(tapped(tree(element("Button", "Delete"), element("Button", "Delete", at: (100, 200, 200, 40))), "Delete"), "ambiguous 2")
        XCTAssertEqual(tapped(tree(element("StaticText", "a"), element("StaticText", "a", at: (0, 300, 10, 10))), "a"), "ambiguous 2")
        // Two controls in the same place that aren't one inside the other.
        XCTAssertEqual(tapped(tree(element("Button", "Go"), element("Button", "Go")), "Go"), "ambiguous 2")
    }

    func testTapOnSwitches() {
        // A row-wide switch is tapped at its end, where the switch is.
        XCTAssertEqual(tapped(tree(element("Switch", "Wi-Fi", value: "1", at: (0, 100, 400, 40))), "Wi-Fi"), "Switch 369,120")
        let toggle = element("CheckBox", nil, at: (350, 100, 50, 40), ["role_description": "switch"])
        XCTAssertEqual(tapped(tree(element("Cell", nil, children: [element("StaticText", "Pinned", id: "pinned"), toggle])), "Pinned"), "StaticText 200,120")
        XCTAssertEqual(tapped(tree(element("Cell", nil, children: [element("StaticText", "Pinned"), toggle])), "Pinned"), "CheckBox 375,120")
        XCTAssertEqual(tapped(tree(element("Cell", "Row", children: [toggle])), "Row"), "CheckBox 375,120")
        XCTAssertEqual(tapped(tree(element("Cell", "Row", children: [toggle, element("Switch", "b")])), "Row"), "ambiguous 2")
    }

    func testThingsThatCantBeTapped() {
        XCTAssertEqual(tapped(tree(element("Button", "Go", enabled: false)), "Go"), "disabled")
        XCTAssertEqual(tapped(tree(element("Button", "Go", at: (0, 0, 0, 0))), "Go"), "no size")
        XCTAssertEqual(tapped(tree(element("Button", "Go", at: (0, 900, 100, 40))), "Go"), "off up")
        XCTAssertEqual(tapped(tree(element("Button", "Go", at: (0, -100, 100, 40))), "Go"), "off down")
        XCTAssertEqual(tapped(tree(element("Button", "Go", at: (500, 0, 100, 40))), "Go"), "off left")
        XCTAssertEqual(tapped(tree(element("Button", "Go", at: (0, 900, 100, 40)), bounds: false), "Go"), "Button 50,920")
        XCTAssertEqual(tapped(tree(), "Go"), "missing")
    }

    func testClosest() {
        let screen = tree(element("Button", "Sign In with Apple", id: "appleButton"), element("Button", "Sing in", children: [element("StaticText", "Sing in")]), element("Button", "Cancel"))
        XCTAssertEqual(screen.closest(to: "Sign in").map { screen.elements[$0].summary }, [#"Button "Sign In with Apple" id=appleButton"#, #"Button "Sing in""#])
        XCTAssertEqual(screen.closest(to: "zzzzzzzzzz"), [])
        XCTAssertEqual(ScreenTree.editDistance("kitten", "sitting"), 3)
    }

    func testChanges() {
        let before = tree(element("StaticText", "Taps: 0", id: "count"), element("Button", "Go"), element("Switch", "Wi-Fi", value: "0", at: (0, 0, 10, 10)), element("StaticText", "old", at: (0, 500, 50, 10)))
        XCTAssertEqual(before.changes(since: before), [])
        let after = tree(element("StaticText", "Taps: 1", id: "count"), element("Button", "Go", enabled: false), element("Switch", "Wi-Fi", value: "1", at: (0, 0, 10, 10)), element("StaticText", "new", at: (0, 500, 70, 10)))
        XCTAssertEqual(after.changes(since: before), [
            #"changed: StaticText id=count "Taps: 0" → "Taps: 1""#,
            #"changed: Button "Go" now disabled"#,
            #"changed: Switch "Wi-Fi" value "0" → "1""#,
            #"changed: StaticText "old" → "new""#,
        ])
        XCTAssertEqual(tree(element("Button", "Go", at: (0, 0, 10, 10))).changes(since: tree(element("Button", "Go"))), ["moved: the same elements are in other places"])
    }

    func testANewIDAloneIsNoChange() {
        let changes = tree(element("Button", "Deny", id: "b"), element("Cell", "New", at: (0, 300, 400, 40))).changes(since: tree(element("Button", "Deny", id: "a")))
        XCTAssertEqual(changes, [#"appeared: Cell "New""#])
    }

    func testChangesAreShortOnANewScreen() {
        func screen(_ name: String, _ count: Int) -> ScreenTree {
            tree(element("Group", nil, at: (0, 0, 400, 800), children: (0..<count).map { element("Cell", "\(name) \($0)", at: (0, Double($0) * 10, 10, 10)) }))
        }
        let changes = screen("b", 40).changes(since: screen("a", 7))
        XCTAssertEqual(changes, [
            #"appeared: Cell "b 0", Cell "b 1", Cell "b 2", Cell "b 3", Cell "b 4" and 35 more"#,
            #"gone: Cell "a 0", Cell "a 1", Cell "a 2", Cell "a 3", Cell "a 4" and 2 more"#,
        ])
    }

    func testReadsTheMacShape() {
        let json = #"[{"type":"Window","role":"AXWindow","AXLabel":"Hello","frame":{"x":0,"y":0,"width":360,"height":240},"children":[{"type":"TextField","role":"AXTextField","AXIdentifier":"nameField","AXValue":"","focused":true,"enabled":true}]}]"#
        let screen = ScreenTree(json: Data(json.utf8))!
        XCTAssertNil(screen.app)
        XCTAssertEqual(screen.elements[1].id, "nameField")
        XCTAssertTrue(screen.elements[1].focused)
        XCTAssertNil(ScreenTree(json: Data("nope".utf8)))
    }
}

final class StepRunnerTests: XCTestCase {
    private func run(_ driver: FakeDriver, _ steps: [Step.Action], timeout: Double = 5) async throws -> StepReport {
        try await StepRunner.run(steps.map { Step(action: $0, timeout: timeout) }, on: "iPhone", driver: driver)
    }

    /// HelloApp: a count, a button that adds to it a little later, and a field with a greeting.
    private func hello() -> FakeDriver {
        final class State { var count = 0, name = "", shown = 0 }
        let state = State()
        let driver = FakeDriver { _ in [
            element("StaticText", "Taps: \(state.shown)", id: "countLabel", at: (100, 50, 200, 40)),
            element("Button", "Tap me", id: "tapButton", at: (100, 100, 200, 40), children: [element("StaticText", "Tap me", at: (110, 110, 50, 20))]),
            element("TextField", "Name", id: "nameField", value: state.name.isEmpty ? nil : state.name, at: (100, 200, 200, 40)),
            element("StaticText", state.name.isEmpty ? "Hello!" : "Hello, \(state.name)!", id: "greeting", at: (100, 300, 200, 40)),
        ] }
        driver.onAction = { driver, what in
            if what == "tap 200,120" { state.count += 1; driver.later(0.4) { _ in state.shown = state.count } }
            if what.hasPrefix("type ") { state.name += what.dropFirst(5) }
        }
        return driver
    }

    func testAFlowThatWorks() async throws {
        let driver = hello()
        let report = try await run(driver, [
            .expect(target: "countLabel", text: "Taps: 0"), .tap(target: "tapButton"), .expect(target: "Taps: 1", text: nil),
            .type(text: "Claude", target: "nameField", submit: true), .expect(target: nil, text: "hello, claude"), .expectGone(target: "Hello!", text: nil),
        ])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertEqual(driver.log, ["tap 200,120", "tap 200,220", "type Claude", "key return"])
        XCTAssertEqual(report.text, """
        All 6 steps are done on iPhone.
        1. expect "countLabel" showing "Taps: 0": found StaticText "Taps: 0" id=countLabel
        2. tap "tapButton": tapped Button "Tap me" id=tapButton at (200, 120)
           changed: StaticText id=countLabel "Taps: 0" → "Taps: 1"
        3. expect "Taps: 1": found StaticText "Taps: 1" id=countLabel
        4. type 6 characters into "nameField" and press return: tapped TextField "Name" id=nameField at (200, 220) and typed
           changed: TextField id=nameField value "" → "‹6 characters typed›"
           changed: StaticText id=greeting "Hello!" → "Hello, ‹6 characters typed›!"
        5. expect "hello, claude": found StaticText "Hello, ‹6 characters typed›!" id=greeting
        6. expect_gone "Hello!": not on screen
        """)
        XCTAssertEqual(driver.taps.first?.query, .id("tapButton"))
    }

    func testStopsAtTheFirstMissingTarget() async throws {
        let driver = hello()
        let report = try await run(driver, [.pressKey("tab"), .tap(target: "tapButtn"), .type(text: "secret", target: nil, submit: false), .tap(target: "greeting")], timeout: 1)
        XCTAssertFalse(report.succeeded)
        XCTAssertEqual(driver.log, ["key tab"])
        XCTAssertEqual(report.text, """
        Stopped at step 2 of 4, tap "tapButtn": nothing on screen has the id, label or value "tapButtn" after waiting 1 s. Closest: Button "Tap me" id=tapButton.
        The last step that did something changed nothing on screen, so it may not have worked.

        Done:
        1. press_key tab: pressed; nothing changed on screen

        Not run: 3. type 6 characters; 4. tap "greeting"

        On screen now:
        Application "Hello" (0,0 400x800)
          StaticText "Taps: 0" id=countLabel (100,50 200x40)
          Button "Tap me" id=tapButton (100,100 200x40)
            StaticText "Tap me" (110,110 50x20)
          TextField "Name" id=nameField (100,200 200x40)
          StaticText "Hello!" id=greeting (100,300 200x40)
        """)
    }

    /// As on a real iPhone: groups within groups, and the keyboard below the screen's edge.
    func testLeavesOutWhatSaysNothing() async throws {
        let driver = FakeDriver { driver in
            var nodes = [element("Group", nil, at: (0, 0, 400, 800), children: [
                element("Group", nil, at: (0, 0, 400, 800), children: [element("TextField", "Name", at: (100, 200, 200, 40))]),
            ])]
            if !driver.log.isEmpty { nodes.append(element("Group", nil, at: (0, 800, 400, 300), children: [element("Button", "q", at: (4, 810, 39, 54))])) }
            return nodes
        }
        let report = try await run(driver, [.tap(target: "Name"), .expect(target: "Saved", text: nil)], timeout: 1)
        XCTAssertTrue(report.text.contains("nothing changed on screen"), report.text)
        XCTAssertTrue(report.text.hasSuffix("""
        On screen now:
        Application "Hello" (0,0 400x800)
          TextField "Name" (100,200 200x40)
        (1 more off screen; describe_ui lists them)
        """), report.text)
    }

    func testWaitsForATargetToAppearAndStopMoving() async throws {
        let driver = FakeDriver { driver in
            driver.time < 2 ? [] : [element("Button", "Next", at: (max(0, 400 - (driver.time - 2) * 800), 100, 100, 40))]
        }
        let report = try await run(driver, [.tap(target: "Next")])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertEqual(driver.log, ["tap 50,120"])
        XCTAssertLessThan(driver.time, 4.5)
    }

    func testAmbiguousTapListsTheMatches() async throws {
        let driver = FakeDriver { _ in [element("Button", "Delete", id: "a"), element("Button", "Delete", id: "b", at: (100, 200, 200, 40))] }
        var report = try await run(driver, [.tap(target: "Delete")])
        XCTAssertEqual(driver.log, [])
        XCTAssertTrue(report.text.contains(#"""
        "Delete" could be any of these 2, so nothing was tapped. Use the id of the one you mean as `target`.
           Button "Delete" id=a (100,100 200x40)
           Button "Delete" id=b (100,200 200x40)
        """#), report.text)
        XCTAssertLessThan(driver.time, 2.5) // it doesn't wait the whole timeout for that
        report = try await run(driver, [.expect(target: "Delete", text: nil)])
        XCTAssertTrue(report.succeeded, report.text)
    }

    func testDisabledAndOffScreenTargets() async throws {
        let driver = FakeDriver { driver in [element("Button", "Save", enabled: driver.time > 3), element("Button", "Terms", at: (0, 900, 100, 40))] }
        var report = try await run(driver, [.tap(target: "Save")], timeout: 1)
        XCTAssertTrue(report.text.contains(#"Button "Save" (100,100 200x40) is disabled, and still was after waiting 1 s. Nothing was tapped."#), report.text)
        report = try await run(driver, [.tap(target: "Save")])
        XCTAssertTrue(report.succeeded, report.text)
        report = try await run(driver, [.tap(target: "Terms")], timeout: 0)
        XCTAssertTrue(report.text.contains(#"is off the screen, so it can't be tapped. Put a swipe step with direction "up" before this one."#), report.text)
        report = try await run(driver, [.expect(target: "Terms", text: nil)], timeout: 0)
        XCTAssertTrue(report.text.contains(#""Terms" is off the screen: "#), report.text)
        report = try await run(driver, [.expectGone(target: "Terms", text: nil)], timeout: 0)
        XCTAssertTrue(report.succeeded, report.text)
        report = try await run(driver, [.tapPoint(x: 10, y: 850)])
        XCTAssertTrue(report.text.contains("(10, 850) is outside the 400x800 screen"), report.text)

        let mac = FakeDriver(.mac) { _ in [element("Button", "Terms", at: (0, 900, 100, 40))] }
        report = try await run(mac, [.tap(target: "Terms")], timeout: 0)
        XCTAssertTrue(report.text.contains(#"Call scroll with direction "down" first."#), report.text)
    }

    func testExpectMessages() async throws {
        let driver = hello()
        var report = try await run(driver, [.expect(target: "countLabel", text: "Taps: 9")], timeout: 1)
        XCTAssertTrue(report.text.contains(#""countLabel" is there but doesn't show that after waiting 1 s. It's StaticText "Taps: 0" id=countLabel (100,50 200x40)."#), report.text)
        report = try await run(driver, [.expectGone(target: nil, text: "Taps")], timeout: 1)
        XCTAssertTrue(report.text.contains(#""Taps" is still on screen after waiting 1 s: StaticText "Taps: 0""#), report.text)
        report = try await run(driver, [.expect(target: nil, text: "Helo!")], timeout: 0)
        XCTAssertTrue(report.text.contains(#""Helo!" isn't on screen. Closest: StaticText "Hello!" id=greeting."#), report.text)
        XCTAssertFalse(report.text.contains("changed nothing"), report.text)
    }

    func testExpectGoneWaits() async throws {
        let driver = FakeDriver { $0.time < 2 ? [element("StaticText", "Loading…")] : [] }
        let report = try await run(driver, [.expectGone(target: "loading", text: nil)])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertEqual(driver.time, 2, accuracy: 0.3)
    }

    func testAScreenThatNeverSettles() async throws {
        let driver = FakeDriver { [element("StaticText", "\($0.time)", id: "clock"), element("Button", "Go", at: (0, 200, 100, 40))] }
        let report = try await run(driver, [.tap(target: "Go"), .tap(target: "Go")])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertTrue(report.text.contains("(still changing after 2 s)"), report.text)
        XCTAssertEqual(driver.log.count, 2)
        XCTAssertLessThan(driver.time, 6)
    }

    func testASlowChangeIsSeen() async throws {
        let driver = FakeDriver { _ in [element("Button", "Go")] }
        driver.onAction = { driver, _ in driver.later(0.7) { $0.screen = { _ in [element("StaticText", "Done")] } } }
        let report = try await run(driver, [.tap(target: "Go")])
        XCTAssertTrue(report.text.contains(#"appeared: StaticText "Done""#), report.text)
    }

    func testStopsWhenTheAppChanges() async throws {
        let driver = hello()
        driver.onAction = { driver, _ in driver.app = ("Springboard", 1) }
        var report = try await run(driver, [.tap(target: "tapButton"), .tap(target: "greeting")])
        XCTAssertFalse(report.succeeded)
        XCTAssertEqual(driver.log.count, 1)
        XCTAssertTrue(report.text.hasPrefix(#"Stopped after step 1 of 2, tap "tapButton": the app in front changed from "Hello" (pid 10) to "Springboard" (pid 1)."#), report.text)
        XCTAssertTrue(report.text.contains("1. tap \"tapButton\": tapped Button"), report.text)
        XCTAssertTrue(report.text.contains("Not run: 2."), report.text)
        XCTAssertTrue(report.text.contains("Application \"Springboard\""), report.text)

        let crashed = hello()
        crashed.onAction = { driver, _ in driver.app = ("Hello", 11) }
        report = try await run(crashed, [.tap(target: "tapButton")])
        XCTAssertTrue(report.text.contains(#""Hello" was restarted (pid 10 is now 11), so it probably crashed."#), report.text)
    }

    /// The tree of a real permission prompt: the home screen's process in front, with a sheet.
    func testPermissionPromptsCanBeAnswered() async throws {
        func asking() -> FakeDriver {
            let driver = hello()
            let hello = driver.screen
            driver.onAction = { driver, what in
                guard what.hasPrefix("tap") else { return }
                if driver.app?.pid == 10, driver.log.count == 1 {
                    driver.app = (" ", 1)
                    driver.screen = { _ in [element("Sheet", "Allow “Hello” to use your location?", at: (40, 260, 320, 360), children: [element("Button", "Allow Once", at: (57, 458, 288, 48))])] }
                } else { driver.app = ("Hello", 10); driver.screen = hello }
            }
            return driver
        }
        var report = try await run(asking(), [.tap(target: "tapButton"), .tap(target: "Allow Once"), .tap(target: "greeting")])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertTrue(report.text.contains("iOS is asking: \"Allow “Hello” to use your location?\""), report.text)

        // Nobody answers it.
        report = try await run(asking(), [.tap(target: "tapButton"), .tap(target: "greeting")], timeout: 1)
        XCTAssertTrue(report.text.hasPrefix("Stopped at step 2 of 2, tap \"greeting\": nothing on screen"), report.text)
        XCTAssertTrue(report.text.contains("Button \"Allow Once\""), report.text)

        // A flow can start on it, but a crash back to the home screen still stops one.
        let driver = asking()
        _ = try await run(driver, [.tap(target: "tapButton")])
        report = try await run(driver, [.tap(target: "Allow Once"), .tap(target: "greeting")])
        XCTAssertTrue(report.succeeded, report.text)
        driver.onAction = { driver, _ in driver.app = (" ", 1); driver.screen = { _ in [element("Button", "Safari")] } }
        report = try await run(driver, [.tap(target: "tapButton"), .tap(target: "Safari")])
        XCTAssertTrue(report.text.hasPrefix("Stopped after step 1 of 2"), report.text)
    }

    func testOpenURLMayChangeTheApp() async throws {
        let driver = hello()
        let hello = driver.screen
        driver.onAction = { driver, what in
            // Safari takes a moment, and "Back to Hello" goes back.
            if what.hasPrefix("open") { driver.later(3) { $0.app = ("Safari", 20); $0.screen = { [element("StaticText", "Example")] + hello($0) } } }
            if what.hasPrefix("tap") { driver.app = ("Hello", 10) }
        }
        var report = try await run(driver, [.openURL("https://example.com"), .expect(target: "Example", text: nil), .tap(target: "tapButton"), .tap(target: "greeting")])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertTrue(report.text.contains(#"in front now: "Hello" (pid 10)"#), report.text)
        XCTAssertFalse(report.text.contains("example.com"))

        driver.onAction = { driver, what in if what.hasPrefix("tap") { driver.app = ("Mail", 30) } else { driver.app = ("Safari", 20) } }
        report = try await run(driver, [.openURL("https://example.com"), .tap(target: "tapButton")])
        XCTAssertTrue(report.text.contains(#"from "Safari" (pid 20) to "Mail" (pid 30)"#), report.text)
    }

    func testMacAppThatQuits() async throws {
        let driver = FakeDriver(.mac) { _ in [element("Button", "Quit")] }
        driver.app = nil
        driver.onAction = { driver, _ in driver.onRead = { _ in throw StepAppGone("Hello isn't running.") } }
        let report = try await run(driver, [.tap(target: "Quit"), .expect(target: "x", text: nil)])
        XCTAssertTrue(report.text.hasPrefix("Stopped after step 1 of 2, tap \"Quit\": Hello isn't running."), report.text)
        XCTAssertFalse(report.text.contains("On screen now"), report.text)
    }

    func testFailedReadsAndActions() async throws {
        let driver = hello()
        driver.onRead = { if $0.time < 1 { throw ToolError("busy") } }
        var report = try await run(driver, [.expect(target: "greeting", text: nil)])
        XCTAssertTrue(report.succeeded, report.text)
        driver.onRead = { _ in throw ToolError("No permission.") }
        report = try await run(driver, [.expect(target: "greeting", text: nil)])
        XCTAssertTrue(report.text.contains("the screen couldn't be read: No permission."), report.text)
        driver.onRead = { _ in }
        driver.onAction = { _, _ in throw ToolError("The HID is gone.") }
        report = try await run(driver, [.pressKey("tab")])
        XCTAssertTrue(report.text.hasPrefix("Stopped at step 1 of 1, press_key tab: The HID is gone."), report.text)
        XCTAssertTrue(report.text.contains("On screen now"), report.text)
    }

    func testSwipeCrossesTheScreen() async throws {
        let driver = hello()
        _ = try await run(driver, [.swipe(.up)])
        XCTAssertEqual(driver.log, ["swipe 200,640 200,160"])
    }

    func testTypedTextStaysOut() async throws {
        let driver = hello()
        let report = try await run(driver, [.type(text: "hunter2", target: nil, submit: false), .type(text: "ab", target: nil, submit: false), .expect(target: "greeting", text: nil)])
        XCTAssertTrue(report.succeeded, report.text)
        XCTAssertFalse(report.text.contains("hunter2"), report.text)
    }

    func testStopsAtTheTimeLimit() async throws {
        let driver = hello()
        let report = try await run(driver, Array(repeating: .expectGone(target: "greeting", text: nil), count: 2), timeout: 400)
        XCTAssertTrue(report.text.contains("longer than 5 minutes"), report.text)
        XCTAssertLessThan(driver.time, 302)
    }

    func testCancelling() async throws {
        let driver = hello()
        driver.onAction = { _, _ in withUnsafeCurrentTask { $0?.cancel() } }
        let task = Task { try await StepRunner.run([Step(action: .tap(target: "tapButton"), timeout: 5), Step(action: .tap(target: "tapButton"), timeout: 5)], on: "iPhone", driver: driver) }
        do {
            _ = try await task.value
            XCTFail("it should have been cancelled")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(driver.log.count, 1)
    }
}
