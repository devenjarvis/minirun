import Foundation

/// Turns what xcresulttool says about a test run into a short report.
public enum TestReport {
    /// Up to this many tests are all listed. A bigger suite gets its slowest ones.
    static let listed = 20
    static let slowest = 5

    struct Test {
        var name: String
        var result: String
        /// Each, when it ran more than once.
        var seconds: Double?
        /// The results of its runs, when it was repeated (`-test-iterations`, or a retry).
        var repetitions: [String]

        /// Of its runs, those that weren't skipped.
        var ran: [String] { repetitions.filter { $0 != "Skipped" } }
        var passes: Int { ran.filter { $0 == "Passed" || $0 == "Expected Failure" }.count }

        var line: String {
            guard result != "Skipped" else { return "\(name): skipped" }
            let took = seconds.map { ", " + TestReport.format($0) } ?? ""
            return ran.isEmpty ? "\(name): \(result.lowercased())\(took)"
                : "\(name): passed \(passes) of \(ran.count)" + (took.isEmpty ? "" : took + " each on average")
        }
    }

    /// From `xcresulttool get test-results summary` and `… tests`. "" without the first.
    public static func text(summary: JSONValue?, tests: JSONValue?) -> String {
        guard let summary else { return "" }
        let all = tests.map(self.tests) ?? []
        let repeated = all.contains { !$0.repetitions.isEmpty }
        func count(_ key: String) -> Int { summary[key]?.intValue ?? 0 }
        var lines = ["Result: \(summary["result"]?.stringValue ?? "Unknown") — \(count("passedTests")) passed, \(count("failedTests")) failed, "
            + "\(count("skippedTests")) skipped (\(count("totalTestCount")) total)"
            + (repeated ? ", \(all.reduce(0) { $0 + max(1, $1.repetitions.count) }) runs in all" : "")]
        // A sharded run has several, which its own result lists.
        let devices = summary["devicesAndConfigurations"]?.arrayValue ?? []
        if devices.count == 1, let device = devices[0]["device"], let name = device["deviceName"]?.stringValue {
            lines.append("Device: \(name) \(device["osVersion"]?.stringValue ?? "")")
        }
        var failures: [String] = []
        for failure in summary["testFailures"]?.arrayValue ?? [] {
            let name = failure["testIdentifierString"]?.stringValue ?? failure["testName"]?.stringValue ?? "?"
            let line = "✗ \(name): \(failure["failureText"]?.stringValue ?? "")"
            // A repeated test can fail the same way each time.
            if !failures.contains(line) { failures.append(line) }
            if failures.count == 30 { break }
        }
        lines += failures

        if all.isEmpty { return lines.joined(separator: "\n") }
        if all.count <= listed { return (lines + ["Tests:"] + all.map { "  " + $0.line }).joined(separator: "\n") }
        if repeated {
            let uneven = all.filter { $0.passes < $0.ran.count }
            lines.append("\(all.filter { !$0.ran.isEmpty && $0.passes == $0.ran.count }.count) tests passed every time." + (uneven.isEmpty ? "" : " Not always:"))
            lines += uneven.prefix(listed).map { "  " + $0.line }
            if uneven.count > listed { lines.append("  … and \(uneven.count - listed) more") }
        }
        let timed = all.filter { $0.seconds != nil }.sorted { ($0.seconds ?? 0) > ($1.seconds ?? 0) }.prefix(slowest)
        if !timed.isEmpty { lines += ["Slowest \(timed.count) of \(all.count) tests:"] + timed.map { "  " + $0.line } }
        return lines.joined(separator: "\n")
    }

    static func tests(in root: JSONValue) -> [Test] {
        func repetitions(_ node: JSONValue) -> [String] {
            (node["children"]?.arrayValue ?? []).flatMap { child in
                child["nodeType"]?.stringValue == "Repetition" ? [child["result"]?.stringValue ?? "unknown"] : repetitions(child)
            }
        }
        func find(_ node: JSONValue) -> [Test] {
            guard node["nodeType"]?.stringValue == "Test Case" else { return (node["children"]?.arrayValue ?? []).flatMap(find) }
            return [Test(
                name: node["nodeIdentifier"]?.stringValue ?? node["name"]?.stringValue ?? "?", result: node["result"]?.stringValue ?? "unknown",
                seconds: node["durationInSeconds"]?.doubleValue, repetitions: repetitions(node)
            )]
        }
        return (root["testNodes"]?.arrayValue ?? []).flatMap(find)
    }

    /// "<0.01s", "0.03s", "3.1s", "12s", "1m 10s".
    static func format(_ seconds: Double) -> String {
        if seconds >= 59.5 {
            let whole = Int(seconds.rounded())
            return "\(whole / 60)m \(whole % 60)s"
        }
        if seconds < 0.01 { return "<0.01s" }
        // %g leaves out zeros at the end.
        return String(format: seconds >= 10 ? "%.0fs" : "%.2gs", seconds)
    }
}
