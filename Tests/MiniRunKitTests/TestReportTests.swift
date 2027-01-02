import XCTest
@testable import MiniRunKit

final class TestReportTests: XCTestCase {
    private func summary(passed: Int, failed: Int = 0, failures: [(String, String)] = []) -> JSONValue {
        ["result": .string(failed > 0 ? "Failed" : "Passed"), "totalTestCount": .number(Double(passed + failed)), "passedTests": .number(Double(passed)),
         "failedTests": .number(Double(failed)), "skippedTests": 0,
         "testFailures": .array(failures.map { ["testIdentifierString": .string($0.0), "failureText": .string($0.1)] })]
    }

    private func test(_ name: String, _ result: String = "Passed", seconds: Double = 0.01, repetitions: [String] = []) -> JSONValue {
        ["nodeType": "Test Case", "name": .string(name), "nodeIdentifier": .string(name), "result": .string(result), "durationInSeconds": .number(seconds),
         "children": .array(repetitions.map { ["nodeType": "Repetition", "result": .string($0)] })]
    }

    private func tests(_ cases: [JSONValue]) -> JSONValue {
        ["testNodes": [["nodeType": "Test Plan", "name": "P", "children": [["nodeType": "UI test bundle", "name": "B", "children": .array(cases)]]]]]
    }

    func testRepeatedRuns() {
        // What was reported as "2 passed" for 10 runs.
        let all = Array(repeating: "Passed", count: 5)
        XCTAssertEqual(TestReport.text(summary: summary(passed: 2), tests: tests([
            test("Rides/testA()", seconds: 69.6, repetitions: all), test("Rides/testB()", seconds: 77.6, repetitions: all),
        ])), """
        Result: Passed — 2 passed, 0 failed, 0 skipped (2 total), 10 runs in all
        Tests:
          Rides/testA(): passed 5 of 5, 1m 10s each on average
          Rides/testB(): passed 5 of 5, 1m 18s each on average
        """)
    }

    func testFailuresAndTimes() {
        let text = TestReport.text(
            summary: summary(passed: 1, failed: 2, failures: [("Rides/testA()", "no"), ("Rides/testA()", "no"), ("Sums/testC()", "1 is not 2")]),
            tests: tests([test("Rides/testA()", "Failed", seconds: 3.14, repetitions: ["Passed", "Failed", "Failed"]), test("Sums/testB()"), test("Sums/testC()", "Failed", seconds: 0.5)])
        )
        XCTAssertEqual(text, """
        Result: Failed — 1 passed, 2 failed, 0 skipped (3 total), 5 runs in all
        ✗ Rides/testA(): no
        ✗ Sums/testC(): 1 is not 2
        Tests:
          Rides/testA(): passed 1 of 3, 3.1s each on average
          Sums/testB(): passed, 0.01s
          Sums/testC(): failed, 0.5s
        """)
    }

    func testTimes() {
        XCTAssertEqual([0, 0.00038, 0.01, 0.022, 0.5, 3.14, 9.96, 12.4, 59.4, 59.6, 101.08].map(TestReport.format),
                       ["<0.01s", "<0.01s", "0.01s", "0.022s", "0.5s", "3.1s", "10s", "12s", "59s", "1m 0s", "1m 41s"])
    }

    func testASkippedOne() {
        XCTAssertTrue(TestReport.text(summary: summary(passed: 0), tests: tests([test("A/testA()", "Skipped", seconds: 0)])).hasSuffix("  A/testA(): skipped"))
        XCTAssertTrue(TestReport.text(summary: summary(passed: 0), tests: tests([test("A/testA()", "Skipped", repetitions: ["Skipped", "Skipped"])])).hasSuffix("  A/testA(): skipped"))
    }

    func testABigSuiteStaysShort() {
        var cases = (0..<650).map { test("Unit/test\($0)()", seconds: Double($0) / 1000) }
        let text = TestReport.text(summary: summary(passed: 650), tests: tests(cases))
        XCTAssertEqual(text, """
        Result: Passed — 650 passed, 0 failed, 0 skipped (650 total)
        Slowest 5 of 650 tests:
          Unit/test649(): passed, 0.65s
          Unit/test648(): passed, 0.65s
          Unit/test647(): passed, 0.65s
          Unit/test646(): passed, 0.65s
          Unit/test645(): passed, 0.65s
        """)
        // Repeated, the ones that didn't always pass are what matters.
        cases = (0..<650).map { test("Unit/test\($0)()", seconds: 1, repetitions: ["Passed", $0 % 10 == 0 ? "Failed" : "Passed"]) }
        let lines = TestReport.text(summary: summary(passed: 585, failed: 65), tests: tests(cases)).components(separatedBy: "\n")
        XCTAssertEqual(lines[1], "585 tests passed every time. Not always:")
        XCTAssertEqual(lines[2], "  Unit/test0(): passed 1 of 2, 1s each on average")
        XCTAssertEqual(lines[22], "  … and 45 more")
        XCTAssertEqual(lines[23], "Slowest 5 of 650 tests:")
        XCTAssertEqual(lines.count, 29)
    }

    func testWithoutTheDetails() {
        XCTAssertEqual(TestReport.text(summary: summary(passed: 2), tests: nil), "Result: Passed — 2 passed, 0 failed, 0 skipped (2 total)")
        XCTAssertEqual(TestReport.text(summary: nil, tests: nil), "")
    }
}
