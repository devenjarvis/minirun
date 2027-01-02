import Foundation

/// Finds what shows the screen when a UI test failed, in a result bundle. Xcode's default is to
/// keep a recording of a failed UI test and no screenshot, so that's mostly a frame of it. A scheme
/// can ask for screenshots instead.
public enum TestPictures {
    /// At most this many a run: each costs the session context, and one broken screen can fail every test.
    public static let limit = 3

    public struct Test: Equatable, Sendable {
        /// "RideTests/testARide()"
        public var name: String
        /// What `xcresulttool --test-id` takes.
        public var id: String
    }

    public struct Attachment: Equatable, Sendable {
        public var name: String
        public var timestamp: Double
    }

    public enum Source: Equatable, Sendable {
        case image(Attachment)
        /// A recording, and how many seconds into it the test failed.
        case frame(of: Attachment, at: Double)
    }

    /// The failed tests in UI test bundles, from `xcresulttool get test-results tests`.
    public static func failedUITests(in tests: JSONValue) -> [Test] {
        var found: [Test] = []
        func visit(_ node: JSONValue, inUITests: Bool) {
            let type = node["nodeType"]?.stringValue
            if inUITests, type == "Test Case" {
                guard node["result"]?.stringValue == "Failed", let name = node["nodeIdentifier"]?.stringValue ?? node["name"]?.stringValue else { return }
                let test = Test(name: name, id: node["nodeIdentifierURL"]?.stringValue ?? name)
                if !found.contains(test) { found.append(test) }
                return
            }
            for child in node["children"]?.arrayValue ?? [] { visit(child, inUITests: inUITests || type == "UI test bundle") }
        }
        for node in tests["testNodes"]?.arrayValue ?? [] { visit(node, inUITests: false) }
        return found
    }

    /// What to show of one test, from `xcresulttool get test-results activities`: of its first
    /// repetition that failed, as its first failure came. nil if nothing was kept.
    public static func source(in activities: JSONValue) -> Source? {
        for run in activities["testRuns"]?.arrayValue ?? [] {
            let all = flatten(run["activities"]?.arrayValue ?? [])
            guard let failure = all.first(where: { $0["isAssociatedWithFailure"]?.boolValue == true }),
                  let failedAt = failure["startTime"]?.doubleValue else { continue }
            if let own = attachments(of: flatten([failure])).first(where: isImage) { return .image(own) }
            let attached = attachments(of: all)
            if let recording = attached.first(where: isRecording) { return .frame(of: recording, at: max(0, failedAt - recording.timestamp)) }
            return attached.filter { isImage($0) && $0.timestamp <= failedAt }.max { $0.timestamp < $1.timestamp }.map(Source.image)
        }
        return nil
    }

    /// The file `xcresulttool export attachments` wrote an attachment to, from its manifest.json.
    public static func exportedFile(in manifest: JSONValue, for wanted: Attachment) -> String? {
        let named = (manifest.arrayValue ?? []).flatMap { $0["attachments"]?.arrayValue ?? [] }.filter { $0["suggestedHumanReadableName"]?.stringValue == wanted.name }
        // Tests can give several the same name.
        let nearest = named.min { distance($0, wanted) < distance($1, wanted) }
        return nearest?["exportedFileName"]?.stringValue.map { ($0 as NSString).lastPathComponent }
    }

    /// The result's line for a picture, which `minirun ci` also finds it by.
    public static func line(path: String, test: String) -> String { "\(LaunchCheck.screenshotPrefix)\(path)\n  (\(test) as it failed)" }

    private static func distance(_ entry: JSONValue, _ wanted: Attachment) -> Double { abs((entry["timestamp"]?.doubleValue ?? 0) - wanted.timestamp) }

    private static func flatten(_ activities: [JSONValue]) -> [JSONValue] {
        activities.flatMap { [$0] + flatten($0["childActivities"]?.arrayValue ?? []) }
    }

    private static func attachments(of activities: [JSONValue]) -> [Attachment] {
        activities.flatMap { $0["attachments"]?.arrayValue ?? [] }.compactMap { entry in
            guard let name = entry["name"]?.stringValue, let timestamp = entry["timestamp"]?.doubleValue else { return nil }
            return Attachment(name: name, timestamp: timestamp)
        }
    }

    private static func isImage(_ attachment: Attachment) -> Bool { hasExtension(attachment, ["png", "jpg", "jpeg", "heic"]) }
    private static func isRecording(_ attachment: Attachment) -> Bool { hasExtension(attachment, ["mp4", "mov"]) }
    private static func hasExtension(_ attachment: Attachment, _ extensions: [String]) -> Bool {
        extensions.contains((attachment.name as NSString).pathExtension.lowercased())
    }
}
