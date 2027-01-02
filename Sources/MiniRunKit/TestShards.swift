import Foundation

/// Splits a build's tests over several simulators (`run_tests` with `shards`), and checks afterwards
/// that none was lost on the way.
///
/// xcodebuild passes when it's asked for tests that don't exist, so a split made from names alone
/// could drop tests without anybody knowing. Two things prevent that. In each scheme one shard, the
/// "rest", is told what to leave out instead of what to run, so it also gets every test nobody knew
/// of. And once they've run, what ran is compared with what Xcode says is there.
public enum TestShards {
    /// More than this many simulators would need more memory than most Macs have.
    public static let limit = 8

    /// What starting xcodebuild and the app costs, in seconds, for each scheme a shard runs. Measured on
    /// an M4 Mac mini testing on 4 simulators at once.
    static let startSeconds = 15.0

    /// A test by the name xcodebuild takes: "AppTests/LoginTests/testValidLogin()".
    public struct Test: Equatable, Sendable {
        public var scheme: String
        public var id: String
        /// How long it took last time, if that's known.
        public var seconds: Double?

        public init(scheme: String, id: String, seconds: Double? = nil) {
            self.scheme = scheme
            self.id = id
            self.seconds = seconds
        }
    }

    /// One xcodebuild call: a scheme's tests for one shard.
    public struct Run: Equatable, Sendable {
        public var scheme: String
        /// Only these, or everything if empty.
        public var only: [String]
        public var skip: [String]
        /// Runs what the other shards don't, known or not.
        public var isRest: Bool

        public init(scheme: String, only: [String] = [], skip: [String] = [], isRest: Bool = false) {
            self.scheme = scheme
            self.only = only
            self.skip = skip
            self.isRest = isRest
        }

        /// The flags for xcodebuild. `userOnly` and `userSkip` are the caller's own limits.
        public func flags(userOnly: [String], userSkip: [String]) -> [String] {
            (isRest ? userOnly : only).map { "-only-testing:" + $0 } + (userSkip + skip).map { "-skip-testing:" + $0 }
        }
    }

    /// What each of up to `shards` simulators runs, each scheme's tests kept together by suite. Goes
    /// by how long they took before. A suite that takes longer than one shard's share is split into
    /// its tests, or it would decide how long the whole run takes.
    ///
    /// `userOnly` is what the caller limited the run to: a suite of which they only want some tests
    /// is never handed out whole. `tests` should have that applied already (see `selected`).
    public static func plan(_ tests: [Test], shards: Int, userOnly: [String] = []) -> [[Run]] {
        struct Unit { var scheme: String; var id: String; var seconds: Double }
        struct Shard { var load = 0.0; var units: [String: [String]] = [:] }

        let known = tests.compactMap(\.seconds).sorted()
        let typical = known.isEmpty ? 1 : max(0.01, known[known.count / 2])
        func seconds(_ test: Test) -> Double { test.seconds ?? typical }
        let schemes = tests.map(\.scheme).uniqued()
        let share = (tests.reduce(0) { $0 + seconds($1) } + Double(schemes.count) * startSeconds) / Double(max(1, shards))

        var units: [Unit] = []
        for scheme in schemes {
            let mine = tests.filter { $0.scheme == scheme }
            let suites = Dictionary(grouping: mine) { suite(of: $0.id) }
            for (suite, members) in suites {
                let total = members.reduce(0) { $0 + seconds($1) }
                let whole = userOnly.isEmpty || userOnly.contains { covers($0, suite) }
                if whole, members.count == 1 || total <= share {
                    units.append(Unit(scheme: scheme, id: suite, seconds: total))
                } else {
                    units += members.map { Unit(scheme: scheme, id: $0.id, seconds: seconds($0)) }
                }
            }
        }
        // The longest first, each to the shard that would finish it soonest. By name too, so that the
        // same tests always get the same split.
        units.sort { ($1.seconds, $0.scheme, $0.id) < ($0.seconds, $1.scheme, $1.id) }
        var bins = Array(repeating: Shard(), count: max(1, min(shards, units.count)))
        func after(_ bin: Shard, _ unit: Unit) -> Double { bin.load + unit.seconds + (bin.units[unit.scheme] == nil ? startSeconds : 0) }
        for unit in units {
            let best = bins.indices.min { (after(bins[$0], unit), $0) < (after(bins[$1], unit), $1) }!
            bins[best].load = after(bins[best], unit)
            bins[best].units[unit.scheme, default: []].append(unit.id)
        }
        bins.removeAll { $0.units.isEmpty }

        // The rest goes where there's most room: tests nobody knew of take time too.
        var rest: [String: Int] = [:]
        for scheme in schemes { rest[scheme] = bins.indices.filter { bins[$0].units[scheme] != nil }.min { bins[$0].load < bins[$1].load } }
        return bins.indices.map { index in
            schemes.compactMap { scheme in
                guard let units = bins[index].units[scheme] else { return nil }
                guard rest[scheme] == index else { return Run(scheme: scheme, only: units.sorted()) }
                let others = bins.indices.filter { $0 != index }.flatMap { bins[$0].units[scheme] ?? [] }
                return Run(scheme: scheme, skip: others.sorted(), isRest: true)
            }
        }
    }

    /// "AppTests/LoginTests/testA()" → "AppTests/LoginTests". A suite inside another counts as the
    /// outer one, and a Swift Testing function outside any suite is by itself.
    static func suite(of id: String) -> String { parts(id).prefix(2).joined(separator: "/") }

    /// The parts of a name. Not a plain split: an argument label can't hold a slash, but a Swift
    /// Testing function's own name can, in backticks.
    static func parts(_ id: String) -> [String] {
        var parts = [""], quoted = false
        for character in id {
            if character == "`" { quoted.toggle() }
            if character == "/", !quoted { parts.append("") } else { parts[parts.count - 1].append(character) }
        }
        return parts
    }

    /// Whether `filter`, as in -only-testing, takes in `id`: a target, a suite, or the test itself,
    /// with or without its "()".
    public static func covers(_ filter: String, _ id: String) -> Bool {
        let wanted = parts(filter), has = parts(id)
        guard wanted.count <= has.count else { return false }
        return zip(wanted, has).allSatisfy { $0 == $1 || $0 + "()" == $1 }
    }

    /// The tests the caller's own limits leave.
    public static func selected(_ tests: [Test], only: [String], skip: [String]) -> [Test] {
        tests.filter { test in
            (only.isEmpty || only.contains { covers($0, test.id) }) && !skip.contains { covers($0, test.id) }
        }
    }

    // MARK: What Xcode says

    /// From `xcodebuild -enumerate-tests -test-enumeration-style flat -test-enumeration-format json`:
    /// the tests that would run. Throws when it couldn't list them, which mustn't look like "none".
    public static func listed(_ json: JSONValue) throws -> [String] {
        let errors = (json["errors"]?.arrayValue ?? []).map { $0.stringValue ?? $0.encodedString() }
        guard errors.isEmpty else { throw ToolError("Xcode couldn't list the tests: " + errors.joined(separator: "; ")) }
        guard let plans = json["values"]?.arrayValue else { throw ToolError("Xcode's list of the tests can't be read.") }
        return plans.flatMap { $0["enabledTests"]?.arrayValue ?? [] }.compactMap { $0["identifier"]?.stringValue }.uniqued()
    }

    /// The tests in a result bundle, from `xcresulttool get test-results tests`, skipped ones included.
    /// Leaves out what isn't a test, like the entry a crash of the app gets.
    public static func ran(_ json: JSONValue, scheme: String) -> [Test] {
        var found: [Test] = []
        func visit(_ node: JSONValue, target: String) {
            let type = node["nodeType"]?.stringValue ?? ""
            let name = node["name"]?.stringValue ?? ""
            guard type == "Test Case" else {
                for child in node["children"]?.arrayValue ?? [] { visit(child, target: type.hasSuffix("test bundle") ? name : target) }
                return
            }
            guard let id = node["nodeIdentifier"]?.stringValue, id.contains("(") || id.contains("/"), !id.hasSuffix("encountered an error") else { return }
            let result = node["result"]?.stringValue
            // How long it took says little when it didn't finish.
            let seconds = result == "Passed" || result == "Expected Failure" ? self.seconds(node) : nil
            found.append(Test(scheme: scheme, id: (self.target(node["nodeIdentifierURL"]?.stringValue) ?? target) + "/" + id, seconds: seconds))
        }
        for node in json["testNodes"]?.arrayValue ?? [] { visit(node, target: "") }
        return found
    }

    /// How long a test took in all. Xcode's own number is the average when it ran with several arguments
    /// or was repeated: a test of 9s and 56s says 32s.
    private static func seconds(_ node: JSONValue) -> Double? {
        let runs = (node["children"]?.arrayValue ?? []).filter { ["Arguments", "Repetition"].contains($0["nodeType"]?.stringValue) }.compactMap(seconds)
        return runs.isEmpty ? node["durationInSeconds"]?.doubleValue : runs.reduce(0, +)
    }

    /// "test://com.apple.xcode/App/AppTests/LoginTests/testA" → "AppTests". The bundle's name, which is
    /// the other place to find it, can differ from the target's.
    private static func target(_ url: String?) -> String? {
        guard let url, url.hasPrefix("test://") else { return nil }
        let parts = url.dropFirst("test://".count).split(separator: "/", omittingEmptySubsequences: false)
        return parts.count > 3 ? String(parts[2]).removingPercentEncoding : nil
    }

    /// Tests that should have run and didn't, and tests that ran on more than one shard. Each of `ran`
    /// is one xcodebuild call's, which has a test twice when a plan has several configurations.
    public static func check(listed: [Test], ran: [[Test]]) -> (lost: [String], twice: [String]) {
        func key(_ test: Test) -> String { test.scheme + "\u{1f}" + test.id }
        var counts: [String: Int] = [:]
        for run in ran { for test in Set(run.map(key)) { counts[test, default: 0] += 1 } }
        return (listed.filter { counts[key($0)] == nil }.map(\.id).uniqued(),
                ran.flatMap { $0 }.filter { counts[key($0), default: 0] > 1 }.map(\.id).uniqued())
    }

    /// The limits that are about a build's own targets. xcodebuild fails when it's given one for a target
    /// the scheme doesn't test. All of them if the targets aren't known.
    public static func about(_ filters: [String], targets: Set<String>) -> [String] {
        targets.isEmpty ? filters : filters.filter { targets.contains(parts($0)[0]) }
    }

    /// Of the caller's -only-testing limits, those no test matches: a typo, or a suite that was renamed.
    public static func unmatched(only: [String], listed: [Test]) -> [String] {
        only.filter { filter in !listed.contains { covers(filter, $0.id) } }
    }

    // MARK: xcodebuild

    /// Whether the simulator got in the way of a run before its first test: it refused to open an app it
    /// was still installing, or opened the copy it was deleting. Both come from an app being replaced just
    /// as it's opened, on a busy Mac. Starting again is safe then, as nothing has run that could have
    /// failed. An app that crashes, or a test bundle that can't load, is none of this.
    public static func simulatorWasBusy(output: String, ran: [Test]) -> Bool {
        guard ran.isEmpty else { return false }
        return output.contains("Application failed preflight checks")
            || (output.contains("Failed to create a bundle instance representing") && output.contains("com.apple.containermanagerd/Dead/"))
    }

    /// Divides the caller's extra arguments between building and testing, as neither takes the other's,
    /// and takes out -only-testing and -skip-testing, which the shards have their own of.
    public static func divide(extraArgs: [String]) -> (build: [String], test: [String], only: [String], skip: [String]) {
        let withValue: Set<String> = [
            "-test-iterations", "-test-timeouts-enabled", "-default-test-execution-time-allowance", "-maximum-test-execution-time-allowance",
            "-parallel-testing-enabled", "-parallel-testing-worker-count", "-maximum-parallel-testing-workers", "-maximum-concurrent-test-simulator-destinations",
            "-test-repetition-relaunch-enabled", "-collect-test-diagnostics", "-testLanguage", "-testRegion",
        ]
        let alone: Set<String> = ["-retry-tests-on-failure", "-run-tests-until-failure", "-disable-concurrent-destination-testing"]
        var build: [String] = [], test: [String] = [], only: [String] = [], skip: [String] = []
        var index = extraArgs.startIndex
        while index < extraArgs.endIndex {
            let argument = extraArgs[index]
            index += 1
            if argument.hasPrefix("-only-testing:") {
                only.append(String(argument.dropFirst("-only-testing:".count)))
            } else if argument.hasPrefix("-skip-testing:") {
                skip.append(String(argument.dropFirst("-skip-testing:".count)))
            } else if alone.contains(argument) {
                test.append(argument)
            } else if withValue.contains(argument) {
                test.append(argument)
                if index < extraArgs.endIndex {
                    test.append(extraArgs[index])
                    index += 1
                }
            } else {
                build.append(argument)
            }
        }
        return (build, test, only, skip)
    }

    /// The test targets in an .xctestrun file, which is a property list. Asking xcodebuild for a target
    /// that isn't there is an error, unlike a suite, so names from an older run are held against these.
    public static func targets(xctestrun: Data) -> Set<String> {
        guard let root = try? PropertyListSerialization.propertyList(from: xctestrun, format: nil) as? [String: Any] else { return [] }
        if let configurations = root["TestConfigurations"] as? [[String: Any]] {
            return Set(configurations.flatMap { $0["TestTargets"] as? [[String: Any]] ?? [] }.compactMap { $0["BlueprintName"] as? String })
        }
        // Format 1 has the targets at the top.
        return Set(root.keys.filter { !$0.hasPrefix("__") })
    }
}

/// How long each test took last time, per scheme, so that the next run can be split evenly. One file
/// per repository: a new branch's first run goes by the other branches'.
public struct TestTimes: Codable, Equatable, Sendable {
    public var schemes: [String: [String: Double]] = [:]

    public init() {}

    /// `<root>/.cache/test-times/<owner>/<name>.json`, or in the folder itself when that isn't one of
    /// minirun's checkouts.
    public static func file(checkout: String, root: String) -> String {
        guard let slug = BuildCache.slug(checkout: checkout, root: root) else { return checkout + "/.minirun/test-times.json" }
        var root = root
        while root.count > 1, root.hasSuffix("/") { root.removeLast() }
        return "\(root)/\(BuildCache.folder)/test-times/\(slug).json"
    }

    /// Nothing known if there's no such file, or it can't be read.
    public init(file: String) {
        guard let data = FileManager.default.contents(atPath: file), let read = try? JSONDecoder().decode(TestTimes.self, from: data) else { return }
        self = read
    }

    public func write(file: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try FileManager.default.createDirectory(atPath: (file as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try encoder.encode(self).write(to: URL(fileURLWithPath: file), options: .atomic)
    }

    /// The tests known in a scheme, of those in `targets`.
    public func tests(scheme: String, targets: Set<String>) -> [TestShards.Test] {
        (schemes[scheme] ?? [:]).filter { targets.isEmpty || targets.contains(TestShards.parts($0.key)[0]) }
            .map { TestShards.Test(scheme: scheme, id: $0.key, seconds: $0.value) }.sorted { $0.id < $1.id }
    }

    /// Takes in a run's times. With `complete`, when the run had all of the scheme's tests, forgets
    /// those that are gone. Times of some of a scheme's tests aren't kept unless the others are known:
    /// a split made from those alone would leave nearly everything to one shard.
    public mutating func record(_ ran: [TestShards.Test], scheme: String, complete: Bool) {
        guard complete || schemes[scheme] != nil else { return }
        var times = schemes[scheme] ?? [:]
        if complete {
            let there = Set(ran.map(\.id))
            times = times.filter { there.contains($0.key) }
        }
        for test in ran { if let seconds = test.seconds { times[test.id] = seconds } }
        schemes[scheme] = times
    }
}

extension Sequence where Element: Hashable {
    /// Each once, in the order they came.
    func uniqued() -> [Element] {
        var seen = Set<Element>()
        return filter { seen.insert($0).inserted }
    }
}
