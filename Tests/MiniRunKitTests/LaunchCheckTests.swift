import XCTest
@testable import MiniRunKit

final class LaunchCheckTests: XCTestCase {
    /// Shows one screen after another, a clock that moves only when slept on, and a time of death.
    final class Phone: LaunchDriver, @unchecked Sendable {
        var clock = 0.0
        var diesAt = Double.infinity
        /// From when on, and what. Nil can't be read.
        var screens: [(from: Double, json: String?)] = []
        func isRunning() async -> Bool { clock < diesAt }
        func readScreen() async throws -> Data {
            guard let json = screens.last(where: { $0.from <= clock })?.json else { throw ToolError("no screen") }
            return Data(json.utf8)
        }
        func sleep(_ seconds: Double) async throws { clock += seconds }
        func now() -> Double { clock }
    }

    static func screen(pid: Int, _ name: String? = "Hello", _ items: [String] = [], type: String = "Button") -> String {
        let children = items.map { #"{"type":"\#(type)","AXLabel":"\#($0)","frame":{"x":10,"y":10,"width":50,"height":50},"enabled":true}"# }
        return #"[{"type":"Application","pid":\#(pid),"AXLabel":\#(name.map { "\"\($0)\"" } ?? "null"),"frame":{"x":0,"y":0,"width":390,"height":844},"children":[\#(children.joined(separator: ","))]}]"#
    }

    let phone = Phone()
    private func run(_ expect: [String], timeout: Double = 10, settle: Double = 5) async throws -> LaunchCheck.Outcome {
        try await LaunchCheck(expect: expect, timeout: timeout, settle: settle).run(pid: 7, driver: phone)
    }

    func testOpensWhenAllOfItIsThereAndStays() async throws {
        phone.screens = [(0, nil), (1, Self.screen(pid: 1, "Home", ["Hello"])), (2, Self.screen(pid: 7, "Hello", ["Start"])), (3, Self.screen(pid: 7, "Hello", ["Start", "Map"]))]
        let outcome = try await run(["Start", "Map"])
        XCTAssertEqual(outcome, .opened(#"Opened in 3.0s showing "Start", "Map", and still running 5.0s later."#))
        XCTAssertEqual(phone.clock, 8, accuracy: 0.01)
    }

    func testWithNothingExpectedItHasToBeInFront() async throws {
        phone.screens = [(0, Self.screen(pid: 1, "Home")), (4, Self.screen(pid: 7))]
        guard case .opened = try await run([]) else { return XCTFail("it opened") }
        phone.screens = [(0, Self.screen(pid: 1, "Home"))]
        phone.clock = 0
        guard case .wrong(let text) = try await run([]) else { return XCTFail("it never came to the front") }
        XCTAssertTrue(text.contains("not in front") && text.contains("Home"), text)
    }

    /// The home screen has the app's name under its icon.
    func testAnotherAppShowingTheTextDoesNotCount() async throws {
        phone.screens = [(0, Self.screen(pid: 1, "Home", ["Hello"]))]
        guard case .wrong = try await run(["Hello"]) else { return XCTFail() }
        // Nor the same app started again, as another process.
        phone.clock = 0
        phone.screens = [(0, Self.screen(pid: 8, "Hello", ["Start"]))]
        guard case .wrong = try await run(["Start"]) else { return XCTFail() }
    }

    func testCrashes() async throws {
        phone.diesAt = 2
        phone.screens = [(0, Self.screen(pid: 7))]
        guard case .gone(let early) = try await run(["Start"]) else { return XCTFail() }
        XCTAssertEqual(early, #"The app quit or crashed 2.0s after it was launched, before showing "Start"."#)
        phone.clock = 0
        phone.diesAt = 3
        phone.screens = [(0, Self.screen(pid: 7, "Hello", ["Start"]))]
        guard case .gone(let late) = try await run(["Start"]) else { return XCTFail() }
        XCTAssertEqual(late, "The app opened, then quit or crashed 3.0s later.")
    }

    func testSaysWhatWasThereInstead() async throws {
        phone.screens = [(0, Self.screen(pid: 7, "Hello", ["Settings"]))]
        guard case .wrong(let text) = try await run(["Setting"]) else { return XCTFail() }
        XCTAssertTrue(text.contains(#"hadn't shown "Setting""#) && text.contains("Closest") && text.contains("Settings"), text)
        XCTAssertEqual(phone.clock, 10, accuracy: 0.51)
        phone.clock = 0
        phone.screens = [(0, Self.screen(pid: 1, nil, ["Allow Hello to use your location?"], type: "Alert"))]
        guard case .wrong(let prompt) = try await run(["Start"]) else { return XCTFail() }
        XCTAssertTrue(prompt.contains("iOS was asking") && prompt.contains("location"), prompt)
        phone.clock = 0
        phone.screens = []
        guard case .wrong(let unread) = try await run(["Start"]) else { return XCTFail() }
        XCTAssertTrue(unread.contains("no screen"), unread)
    }

    func testAnAppThatHangsOrGoesBlankDidNotStayOpen() async throws {
        phone.screens = [(0, Self.screen(pid: 7, "Hello", ["Start"])), (1, nil)]
        guard case .wrong(let hung) = try await run(["Start"]) else { return XCTFail("it hangs") }
        XCTAssertTrue(hung.contains("may hang"), hung)
        phone.clock = 0
        phone.screens = [(0, Self.screen(pid: 7, "Hello", ["Start"])), (1, Self.screen(pid: 7))]
        guard case .wrong(let blank) = try await run(["Start"]) else { return XCTFail("it's blank") }
        XCTAssertTrue(blank.contains(#"no longer showed "Start""#), blank)
        // One failed read, or a prompt from iOS that came later, is fine.
        for middle in [nil, Self.screen(pid: 1, nil, ["Allow Hello?"], type: "Alert")] {
            phone.clock = 0
            phone.screens = [(0, Self.screen(pid: 7, "Hello", ["Start"])), (4.9, middle), (7, Self.screen(pid: 7, "Hello", ["Start"]))]
            guard case .opened = try await run(["Start"]) else { return XCTFail("it's open") }
        }
    }

    func testAnotherAppInFrontAtTheEnd() async throws {
        phone.screens = [(0, Self.screen(pid: 7, "Hello", ["Start"])), (2, Self.screen(pid: 1, "Home"))]
        guard case .wrong(let text) = try await run(["Start"]) else { return XCTFail() }
        XCTAssertTrue(text.contains("Home"), text)
    }

    func testTheScreenshotIsTheResultsOwnLine() {
        XCTAssertEqual(LaunchCheck.screenshot(inResult: "FAILED\nScreenshot: /a/b.jpg\nmore"), "/a/b.jpg")
        XCTAssertNil(LaunchCheck.screenshot(inResult: "the label Screenshot: /a/b.jpg\nScreenshot: none"))
    }
}

final class CrashReportTests: XCTestCase {
    static func ips(pid: Int) -> String {
        #"""
        {"app_name":"Hello","bug_type":"309"}
        {"pid": \#(pid), "procName": "Hello", "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP"},
         "termination": {"indicator": "Trace/BPT trap: 5"}, "faultingThread": 1,
         "asi": {"libswiftCore.dylib": ["App/Hello.swift:9: Fatal error: no map\n"]},
         "usedImages": [{"name": "libswiftCore.dylib"}, {"name": "Hello"}],
         "threads": [{"frames": []}, {"frames": [
           {"imageIndex": 0, "symbol": "_assertionFailure", "imageOffset": 5},
           {"imageIndex": 1, "symbol": "HelloApp.init()", "imageOffset": 9, "sourceFile": "Hello.swift", "sourceLine": 9},
           {"imageIndex": 9, "imageOffset": 77}]}]}
        """#
    }

    func testSaysWhyAndWhere() throws {
        let report = try XCTUnwrap(CrashReport(ips: Self.ips(pid: 7)))
        XCTAssertEqual(report.pid, 7)
        XCTAssertEqual(report.summary, """
        EXC_BREAKPOINT (SIGTRAP) Trace/BPT trap: 5
        App/Hello.swift:9: Fatal error: no map
          libswiftCore.dylib  _assertionFailure
          Hello  HelloApp.init() (Hello.swift:9)
          ?  +77
        """)
        for bad in ["", "{}", "{}\n{", "{}\n{}"] { XCTAssertNil(CrashReport(ips: bad), bad) }
    }

    func testFindsThisLaunchsReportOnly() throws {
        let folder = NSTemporaryDirectory() + "crashes-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        for (name, pid) in [("a.ips", 6), ("b.ips", 7), ("c.txt", 8)] { try Self.ips(pid: pid).write(toFile: "\(folder)/\(name)", atomically: true, encoding: .utf8) }
        let start = Date(timeIntervalSinceNow: -60)
        XCTAssertEqual(CrashReport.find(pid: 7, since: start, folder: folder)?.path, folder + "/b.ips")
        XCTAssertNil(CrashReport.find(pid: 8, since: start, folder: folder))
        XCTAssertNil(CrashReport.find(pid: 7, since: Date(timeIntervalSinceNow: 60), folder: folder), "an old process with the same number")
    }
}

final class LaunchCITests: XCTestCase {
    let environment = ["GITHUB_REPOSITORY": "you/app", "GITHUB_SHA": "abcdef1", "GITHUB_REF_NAME": "main"]

    func testTheLaunchOptions() throws {
        let run = try CIRun.parse([
            "launch", "--configuration", "Release", "--expect", "Start", "--expect", "Map", "--expect-timeout", "60", "--settle", "3",
            "--launch-arg", "--demo", "--runtime", "26.0", "--device", "iPhone 17",
        ], environment: environment)
        XCTAssertEqual(run.tool, "check_launch")
        XCTAssertTrue(ControlProtocol.startableTools.contains(run.tool))
        XCTAssertEqual(run.arguments["ref"], "ci/main")
        XCTAssertEqual(run.arguments["expect"], ["Start", "Map"])
        XCTAssertEqual(run.arguments["launch_arguments"], ["--demo"])
        XCTAssertEqual(run.arguments["expect_timeout_seconds"], 60)
        XCTAssertEqual(run.arguments["settle_seconds"], 3)
        XCTAssertEqual(run.arguments["runtime"], "26.0")
        XCTAssertEqual(run.arguments["device"], "iPhone 17")
        XCTAssertEqual(try CIRun.parse(["test", "--runtime", "26.0"], environment: environment).arguments["runtime"], "26.0")
        XCTAssertThrowsError(try CIRun.parse(["build", "--runtime", "26.0"], environment: environment))
        for flag in ["--expect", "--launch-arg"] {
            XCTAssertThrowsError(try CIRun.parse(["test", flag, "x"], environment: environment), "test has no \(flag)")
        }
    }

    func testTheHookStaysOnThisSide() throws {
        let run = try CIRun.parse(["launch", "--update-from", "1234567", "--expect", "New", "--expect-old", "Old", "--hook", "./check.sh --all"], environment: environment)
        XCTAssertEqual(run.hook, "./check.sh --all")
        XCTAssertEqual(run.arguments["hook"], true, "minirun serve only hears that there is one")
        XCTAssertEqual(run.arguments["update_from"], "1234567")
        XCTAssertEqual(run.arguments["expect_old"], ["Old"])
        XCTAssertNil(try CIRun.parse(["launch"], environment: environment).hook)
        XCTAssertThrowsError(try CIRun.parse(["launch", "--update-from", "main"], environment: environment))
        XCTAssertThrowsError(try CIRun.parse(["test", "--hook", "x"], environment: environment))
    }

    private static func hook(_ stage: ControlProtocol.JobHook.Stage) -> ControlProtocol.JobHook {
        ControlProtocol.JobHook(stage: stage, udid: "U", bundleID: "b", app: "/a", data: "/d")
    }

    func testRunsTheHookOnceAStageEvenIfTheAnswerGetsLost() throws {
        func report(_ stage: ControlProtocol.JobHook.Stage?, _ status: String = "running") -> ControlProtocol.JobReport {
            .init(id: "job_00000001", title: "t", status: status, text: status == "running" ? nil : "done", hook: stage.map(Self.hook))
        }
        var reports = [report(nil), report(.oldInstalled), report(.oldInstalled), report(nil), report(.newOpened), report(nil, "succeeded")]
        var answers: [String] = [], ran: [String] = [], lost = true
        let follower = CIFollower(send: { request in
            if request.command == "continue_job" {
                if lost { lost = false; throw ToolError("no answer") }
                answers.append(request.failure ?? "fine")
                return .init(ok: true)
            }
            return .init(ok: true, job: reports.removeFirst())
        }, output: { _ in }, pollInterval: 0)
        let status = follower.follow(report(nil), hook: { hook, _ in
            ran.append(hook.environment["MINIRUN_STAGE"]! + hook.environment["MINIRUN_DATA"]!)
            return hook.stage == .newOpened ? "exit status 1." : nil
        }, sleep: { _ in })
        XCTAssertEqual(status, 0)
        XCTAssertEqual(ran, ["old-installed/d", "new-opened/d"])
        XCTAssertEqual(answers, ["fine", "exit status 1."])
    }

    func testAHookIsStoppedWhenItsJobIsOver() throws {
        var polls = 0
        let waiting = ControlProtocol.JobReport(id: "job_00000001", title: "t", status: "running", hook: Self.hook(.newInstalled))
        let over = ControlProtocol.JobReport(id: "job_00000001", title: "t", status: "cancelled", text: "Cancelled.")
        let follower = CIFollower(send: { request in
            if request.command == "continue_job" { throw ToolError("it isn't waiting") }
            polls += 1
            return .init(ok: true, job: polls == 1 ? waiting : over)
        }, output: { _ in }, pollInterval: 0)
        var stopped = false
        let status = follower.follow(.init(id: "job_00000001", title: "t", status: "running"), hook: { _, stop in
            let end = Date(timeIntervalSinceNow: 10)
            while Date() < end, !stopped { stopped = stop(); Thread.sleep(forTimeInterval: 0.05) }
            return "the run was cancelled."
        }, sleep: { _ in })
        XCTAssertTrue(stopped)
        XCTAssertEqual(status, 1)
    }

    func testPicksASimulatorWithTheRuntime() {
        func device(_ udid: String, _ runtime: String, booted: Bool) -> XcodeParsing.SimDevice {
            XcodeParsing.SimDevice(udid: udid, name: "iPhone 17 Pro", state: booted ? "Booted" : "Shutdown",
                                   runtime: "com.apple.CoreSimulator.SimRuntime.\(runtime)", isAvailable: true, deviceType: "iPhone-17-Pro")
        }
        let devices = [device("NEW", "iOS-27-2", booted: true), device("OLD", "iOS-26-0", booted: false)]
        func pick(_ runtime: String?, claims: [String: SimulatorClaim] = [:], maxBooted: Int = 4) -> SimulatorPicker.Choice {
            SimulatorPicker.target(query: nil, workspace: "you/app@ci/main", devices: devices, claims: claims, preferredName: nil, maxBooted: maxBooted, runtime: runtime)
        }
        func udid(_ choice: SimulatorPicker.Choice) -> String? { if case .use(let device, _) = choice { return device.udid } else { return nil } }
        XCTAssertEqual(udid(pick(nil)), "NEW")
        for runtime in ["26.0", "26", "iOS 26.0", "ios 26"] { XCTAssertEqual(udid(pick(runtime)), "OLD", runtime) }
        XCTAssertEqual(udid(pick("27")), "NEW")
        // One of its own with another version isn't it.
        XCTAssertEqual(udid(pick("26", claims: ["NEW": SimulatorClaim(label: "you/app@ci/main", updatedAt: Date())])), "OLD")
        guard case .failure(let text) = pick("2") else { return XCTFail("2 isn't 26 or 27") }
        XCTAssertTrue(text.contains("iOS 26.0, iOS 27.2"), text)
        // A new one's name is free among all of them, not only those with the runtime.
        let taken = [device("A", "iOS-26-0", booted: true), XcodeParsing.SimDevice(
            udid: "B", name: "iPhone 17 Pro (minirun 2)", state: "Shutdown", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-2", isAvailable: true, deviceType: "iPhone-17-Pro")]
        let made = SimulatorPicker.target(query: nil, workspace: "w", devices: taken, claims: ["A": SimulatorClaim(label: "other", updatedAt: Date())], preferredName: nil, runtime: "26")
        guard case .create(let name, _, _) = made else { return XCTFail("\(made)") }
        XCTAssertEqual(name, "iPhone 17 Pro (minirun 3)")
        guard case .full = pick("26", maxBooted: 1) else { return XCTFail("no room to boot one") }
    }
}
