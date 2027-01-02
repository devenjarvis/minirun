import XCTest
@testable import MiniRunKit

final class TestShardsTests: XCTestCase {
    private func test(_ id: String, _ seconds: Double? = nil, scheme: String = "App") -> TestShards.Test { .init(scheme: scheme, id: id, seconds: seconds) }

    /// What xcodebuild would run for a shard, of the tests that are really there.
    private func runs(_ run: TestShards.Run, of tests: [TestShards.Test], userOnly: [String] = [], userSkip: [String] = []) -> [String] {
        let flags = run.flags(userOnly: userOnly, userSkip: userSkip)
        func values(_ flag: String) -> [String] { flags.filter { $0.hasPrefix(flag) }.map { String($0.dropFirst(flag.count)) } }
        return TestShards.selected(tests.filter { $0.scheme == run.scheme }, only: values("-only-testing:"), skip: values("-skip-testing:")).map(\.id)
    }

    /// Like Sunday Loop: many quick suites, some slow ones, and two long rides in another scheme.
    private var sundayLoop: [TestShards.Test] {
        (0..<80).flatMap { suite in (0..<8).map { test("AppTests/Suite\(suite)/test\($0)()", suite < 12 ? 3 : 0.1) } }
            + [test("RideTests/Rides/testA()", 73, scheme: "Rides"), test("RideTests/Rides/testB()", 74, scheme: "Rides"), test("RideTests/Opening/testOpens()", 16, scheme: "Rides")]
    }

    func testEveryTestRunsOnceHoweverItIsSplit() {
        for shards in 1...8 {
            let plan = TestShards.plan(sundayLoop, shards: shards)
            XCTAssertEqual(plan.count, shards)
            let ran = plan.flatMap { $0 }.flatMap { runs($0, of: sundayLoop) }
            XCTAssertEqual(ran.sorted(), sundayLoop.map(\.id).sorted(), "\(shards) shards")
            XCTAssertEqual(plan.flatMap { $0 }.filter(\.isRest).map(\.scheme).sorted(), ["App", "Rides"], "one rest for each scheme")
        }
    }

    func testTestsNobodyKnewOfStillRun() {
        let now = sundayLoop.filter { !$0.id.contains("/Suite3/") } + [
            test("AppTests/BrandNew/test()"), test("AppTests/Suite5/added()"), test("RideTests/Rides/testC()", scheme: "Rides"), test("MoreTests/Other/testIt()"),
        ]
        let ran = TestShards.plan(sundayLoop, shards: 4).flatMap { $0 }.flatMap { runs($0, of: now) }
        XCTAssertEqual(ran.sorted(), now.map(\.id).sorted())
    }

    func testSplitsEvenlyAndOnlyTheSuiteThatIsTooLong() {
        let plan = TestShards.plan(sundayLoop, shards: 4)
        let time = Dictionary(uniqueKeysWithValues: sundayLoop.map { ($0.id, $0.seconds ?? 0) })
        let loads = plan.map { $0.reduce(0.0) { $0 + runs($1, of: sundayLoop).reduce(0) { $0 + time[$1]! } } }
        XCTAssertLessThan(loads.max()! - loads.min()!, 30, "\(loads)")
        func isOn(_ id: String) -> Int? { plan.firstIndex { $0.contains { runs($0, of: sundayLoop).contains(id) } } }
        XCTAssertNotEqual(isOn("RideTests/Rides/testA()"), isOn("RideTests/Rides/testB()"), "the two rides take longer together than a shard should")
        XCTAssertTrue(plan.flatMap { $0 }.flatMap { $0.only + $0.skip }.filter { $0.hasPrefix("AppTests") }.allSatisfy { !$0.hasSuffix("()") }, "other suites stay whole")
        XCTAssertEqual(plan, TestShards.plan(sundayLoop.reversed(), shards: 4).map { $0.sorted { $0.scheme < $1.scheme } }, "the same tests always split the same way")
    }

    func testFewTests() {
        XCTAssertEqual(TestShards.plan([test("A/B/c()")], shards: 4), [[.init(scheme: "App", isRest: true)]])
        XCTAssertEqual(TestShards.plan([], shards: 4), [])
        // Nothing known about the times: by how many there are.
        let plan = TestShards.plan((0..<4).map { test("A/S\($0)/t()") }, shards: 2)
        XCTAssertEqual(plan.map { $0[0].isRest ? 4 - $0[0].skip.count : $0[0].only.count }, [2, 2])
    }

    func testTheCallersOwnLimits() {
        let tests = [test("A/S/a()", 1), test("A/S/b()", 1), test("A/S/c()", 1), test("A/T/d()", 1), test("B/U/e()", 1)]
        XCTAssertEqual(TestShards.selected(tests, only: ["A/S/a", "A/T"], skip: []).map(\.id), ["A/S/a()", "A/T/d()"])
        XCTAssertEqual(TestShards.selected(tests, only: ["A"], skip: ["A/S/b()"]).map(\.id), ["A/S/a()", "A/S/c()", "A/T/d()"])
        for (only, skip) in [(["A/S/a", "A/S/b()", "A/T"], []), (["A"], ["A/S/b"]), ([], ["A/S"])] as [([String], [String])] {
            let wanted = TestShards.selected(tests, only: only, skip: skip)
            for shards in 1...4 {
                let ran = TestShards.plan(wanted, shards: shards, userOnly: only).flatMap { $0 }.flatMap { runs($0, of: tests, userOnly: only, userSkip: skip) }
                XCTAssertEqual(ran.sorted(), wanted.map(\.id).sorted(), "\(only) \(skip) \(shards)")
            }
        }
        XCTAssertEqual(TestShards.unmatched(only: ["A/S", "A/Gone", "A/S/a"], listed: tests), ["A/Gone"])
        XCTAssertEqual(TestShards.about(["A/S", "B", "AB/S"], targets: ["A"]), ["A/S"])
        XCTAssertEqual(TestShards.about(["A/S", "B"], targets: []), ["A/S", "B"])
    }

    func testNames() {
        XCTAssertEqual(TestShards.suite(of: "A/Outer/Inner/test()"), "A/Outer")
        XCTAssertEqual(TestShards.suite(of: "A/alone()"), "A/alone()")
        XCTAssertEqual(TestShards.parts("A/S/`on/off works`()"), ["A", "S", "`on/off works`()"])
        XCTAssertFalse(TestShards.covers("A/Log", "A/Logbook/a()"))
        XCTAssertTrue(TestShards.covers("A/S/big(rides:photosEach:)", "A/S/big(rides:photosEach:)"))
    }

    func testListing() throws {
        let json = try JSONValue.parse("""
        {"errors": [], "values": [{"testPlan": "App", "disabledTests": [{"identifier": "A/S/off()"}], "enabledTests": [{"identifier": "A/S/a()"}, {"identifier": "A/S/b(x:)"}]}]}
        """)
        XCTAssertEqual(try TestShards.listed(json), ["A/S/a()", "A/S/b(x:)"])
        XCTAssertThrowsError(try TestShards.listed(["errors": ["no such device"], "values": []]))
        XCTAssertThrowsError(try TestShards.listed([:]))
    }

    /// From Sunday Loop's own result bundles: the suite's display name is the node's, and the type's
    /// name, which -only-testing takes, is in the identifier.
    private func bundle(_ cases: [JSONValue]) -> JSONValue {
        ["testNodes": [["nodeType": "Test Plan", "name": "App", "children": [["nodeType": "Unit test bundle", "name": "AppTests", "children": [
            ["nodeType": "Test Suite", "name": "Maps from releases", "children": .array(cases)],
        ]]]]]]
    }

    func testWhatRan() {
        let ran = TestShards.ran(bundle([
            ["nodeType": "Test Case", "name": "Every state", "nodeIdentifier": "ReleaseTests/states()", "result": "Passed", "durationInSeconds": 2.5,
             "nodeIdentifierURL": "test://com.apple.xcode/App/App%20Tests/ReleaseTests/states()"],
            ["nodeType": "Test Case", "name": "Gone", "nodeIdentifier": "ReleaseTests/gone()", "result": "Failed", "durationInSeconds": 300],
            ["nodeType": "Test Case", "name": "App (42523) encountered an error", "nodeIdentifier": "App (42523) encountered an error", "result": "Failed"],
        ]), scheme: "App")
        XCTAssertEqual(ran, [test("App Tests/ReleaseTests/states()", 2.5), test("AppTests/ReleaseTests/gone()")])
    }

    func testATestWithArgumentsTakesAsLongAsAllOfThem() {
        func run(_ type: String, _ seconds: Double, _ children: [JSONValue] = []) -> JSONValue {
            ["nodeType": .string(type), "durationInSeconds": .number(seconds), "children": .array(children)]
        }
        let ran = TestShards.ran(bundle([
            ["nodeType": "Test Case", "nodeIdentifier": "Books/big(rides:)", "result": "Passed", "durationInSeconds": 32.5, "children": [run("Arguments", 9), run("Arguments", 56)]],
            ["nodeType": "Test Case", "nodeIdentifier": "Books/twice(rides:)", "result": "Passed", "durationInSeconds": 1,
             "children": [run("Arguments", 1, [run("Repetition", 1), run("Repetition", 1)]), run("Arguments", 1, [run("Repetition", 1), run("Repetition", 1)])]],
        ]), scheme: "App")
        XCTAssertEqual(ran.map(\.seconds), [65, 4])
    }

    func testLostAndRepeatedTests() {
        let listed = [test("A/S/a()"), test("A/S/b()"), test("A/S/a()", scheme: "Other")]
        XCTAssertEqual(TestShards.check(listed: listed, ran: [[test("A/S/a()")], [test("A/S/b()")], [test("A/S/a()", scheme: "Other")]]).lost, [])
        let bad = TestShards.check(listed: listed, ran: [[test("A/S/b()"), test("A/S/b()")], [test("A/S/b()")], [test("A/S/a()", scheme: "Other")]])
        XCTAssertEqual(bad.lost, ["A/S/a()"])
        XCTAssertEqual(bad.twice, ["A/S/b()"])
    }

    /// Messages from real runs.
    func testStartsAgainOnlyWhenTheSimulatorWasInTheWay() {
        let busy = "App-Runner encountered an error (Failed to install or launch the test runner. (… for reason: Busy (\"Application failed preflight checks\"))"
        let replaced = "App (28611) encountered an error (Failed to create a bundle instance representing '/…/data/Library/Caches/com.apple.containermanagerd/Dead/temp.szvoSR/4B/App.app/PlugIns/AppTests.xctest'. Check that the bundle exists on disk.)"
        XCTAssertTrue(TestShards.simulatorWasBusy(output: busy, ran: []))
        XCTAssertTrue(TestShards.simulatorWasBusy(output: replaced, ran: []))
        XCTAssertFalse(TestShards.simulatorWasBusy(output: busy, ran: [test("A/S/a()")]), "a test ran, and may have failed")
        XCTAssertFalse(TestShards.simulatorWasBusy(output: "App (1) encountered an error (Early unexpected exit, operation never finished bootstrapping)", ran: []))
        XCTAssertFalse(TestShards.simulatorWasBusy(output: "Failed to create a bundle instance representing '/…/Containers/Bundle/App.app/PlugIns/AppTests.xctest'", ran: []))
    }

    func testDividingTheExtraArguments() {
        let divided = TestShards.divide(extraArgs: ["ARCHS=arm64", "-test-iterations", "5", "-only-testing:A/S", "-retry-tests-on-failure", "-enableCodeCoverage", "YES", "-skip-testing:A/T", "-testPlan", "Quick"])
        XCTAssertEqual(divided.build, ["ARCHS=arm64", "-enableCodeCoverage", "YES", "-testPlan", "Quick"])
        XCTAssertEqual(divided.test, ["-test-iterations", "5", "-retry-tests-on-failure"])
        XCTAssertEqual(divided.only, ["A/S"])
        XCTAssertEqual(divided.skip, ["A/T"])
    }

    func testTargetsInAnXctestrunFile() throws {
        func data(_ object: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0) }
        XCTAssertEqual(TestShards.targets(xctestrun: try data(["TestConfigurations": [["TestTargets": [["BlueprintName": "A"], ["BlueprintName": "B"]]]]])), ["A", "B"])
        XCTAssertEqual(TestShards.targets(xctestrun: try data(["AppTests": ["x": 1], "__xctestrun_metadata__": ["FormatVersion": 1]])), ["AppTests"])
        XCTAssertEqual(TestShards.targets(xctestrun: Data()), [])
    }

    func testTimesAreKeptForTheNextRun() throws {
        let root = NSTemporaryDirectory() + "times-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let file = TestTimes.file(checkout: root + "/you/app@ci-main-1a2b", root: root + "/")
        XCTAssertEqual(file, root + "/.cache/test-times/you/app.json")
        XCTAssertEqual(TestTimes.file(checkout: "/else/where", root: root), "/else/where/.minirun/test-times.json")

        var times = TestTimes(file: file)
        XCTAssertEqual(times, TestTimes())
        times.record([test("A/S/a()", 1), test("A/S/b()", 2), test("Old/S/c()", 3)], scheme: "App", complete: true)
        // A failed test has no time, and keeps the one it had.
        times.record([test("A/S/a()", 5), test("A/S/b()")], scheme: "App", complete: false)
        try times.write(file: file)
        XCTAssertEqual(TestTimes(file: file).tests(scheme: "App", targets: ["A"]), [test("A/S/a()", 5), test("A/S/b()", 2)])
        times.record([test("A/S/b()")], scheme: "App", complete: true)
        XCTAssertEqual(times.schemes, ["App": ["A/S/b()": 2]])
    }
}
