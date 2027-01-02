import XCTest
@testable import MiniRunKit

/// The JSON is cut down from what Xcode 27.3's xcresulttool said about real runs.
final class TestPicturesTests: XCTestCase {
    private func json(_ text: String) throws -> JSONValue { try JSONValue.parse(text) }

    func testOnlyFailedUITests() throws {
        let tests = try json(#"""
        {"testNodes": [{"nodeType": "Test Plan", "name": "App", "children": [
          {"nodeType": "Unit test bundle", "name": "AppTests", "children": [
            {"nodeType": "Test Case", "name": "testSum()", "nodeIdentifier": "Sums/testSum()", "result": "Failed"}]},
          {"nodeType": "UI test bundle", "name": "AppUITests", "children": [{"nodeType": "Test Suite", "name": "Rides", "children": [
            {"nodeType": "Test Case", "name": "testA()", "nodeIdentifier": "Rides/testA()", "nodeIdentifierURL": "test://x/Rides/testA", "result": "Failed",
             "children": [{"nodeType": "Repetition", "name": "Repetition 1", "nodeIdentifier": "1", "result": "Failed"}]},
            {"nodeType": "Test Case", "name": "testB()", "nodeIdentifier": "Rides/testB()", "result": "Passed"},
            {"nodeType": "Test Case", "name": "testC()", "nodeIdentifier": "Rides/testC()", "result": "Failed"}]}]}]}]}
        """#)
        XCTAssertEqual(TestPictures.failedUITests(in: tests), [
            .init(name: "Rides/testA()", id: "test://x/Rides/testA"), .init(name: "Rides/testC()", id: "Rides/testC()"),
        ])
        XCTAssertEqual(TestPictures.failedUITests(in: try json("{}")), [])
    }

    private let recording = #"{"title": "Start Test", "startTime": 100, "attachments": [{"name": "Screen Recording.mp4", "timestamp": 100.5}]}"#

    func testTheRecordingAtTheMomentItFailed() throws {
        let activities = try json(#"""
        {"testRuns": [{"activities": [\#(recording),
          {"title": "Waiting", "startTime": 110, "childActivities": [{"title": "x", "attachments": [{"name": "Debug description.txt", "timestamp": 111}]}]},
          {"title": "XCTAssertTrue failed", "startTime": 130.75, "isAssociatedWithFailure": true},
          {"title": "a second failure", "startTime": 140, "isAssociatedWithFailure": true}]}]}
        """#)
        XCTAssertEqual(TestPictures.source(in: activities), .frame(of: .init(name: "Screen Recording.mp4", timestamp: 100.5), at: 30.25))
    }

    func testTheRepetitionThatFailed() throws {
        let activities = try json(#"""
        {"testRuns": [{"activities": [\#(recording)]},
          {"activities": [{"title": "Start Test", "startTime": 200, "attachments": [{"name": "Second.mp4", "timestamp": 200}]},
                          {"title": "no", "startTime": 203, "isAssociatedWithFailure": true}]}]}
        """#)
        XCTAssertEqual(TestPictures.source(in: activities), .frame(of: .init(name: "Second.mp4", timestamp: 200), at: 3))
    }

    func testScreenshotsOfItsOwn() throws {
        // The failure's own comes first.
        let own = try json(#"""
        {"testRuns": [{"activities": [\#(recording), {"title": "no", "startTime": 130, "isAssociatedWithFailure": true,
          "childActivities": [{"title": "s", "attachments": [{"name": "Screenshot.png", "timestamp": 130.1}]}]}]}]}
        """#)
        XCTAssertEqual(TestPictures.source(in: own), .image(.init(name: "Screenshot.png", timestamp: 130.1)))
        // Without a recording, the last one from before it failed.
        let earlier = try json(#"""
        {"testRuns": [{"activities": [{"title": "a", "attachments": [{"name": "1.jpeg", "timestamp": 101}, {"name": "2.HEIC", "timestamp": 129}]},
          {"title": "no", "startTime": 130, "isAssociatedWithFailure": true},
          {"title": "Tear Down", "attachments": [{"name": "3.png", "timestamp": 135}]}]}]}
        """#)
        XCTAssertEqual(TestPictures.source(in: earlier), .image(.init(name: "2.HEIC", timestamp: 129)))
        // With one, that shows the moment itself.
        let both = try json(#"""
        {"testRuns": [{"activities": [\#(recording), {"title": "a", "attachments": [{"name": "1.png", "timestamp": 101}]},
          {"title": "no", "startTime": 130, "isAssociatedWithFailure": true}]}]}
        """#)
        XCTAssertEqual(TestPictures.source(in: both), .frame(of: .init(name: "Screen Recording.mp4", timestamp: 100.5), at: 29.5))
    }

    func testNothingToShow() throws {
        XCTAssertNil(TestPictures.source(in: try json(#"{"testRuns": [{"activities": [{"title": "no", "startTime": 1, "isAssociatedWithFailure": true}]}]}"#)))
        XCTAssertNil(TestPictures.source(in: try json(#"{"testRuns": [{"activities": [\#(recording)]}]}"#)), "it isn't known when it failed")
        XCTAssertNil(TestPictures.source(in: try json("{}")))
    }

    func testFindsTheExportedFile() throws {
        let manifest = try json(#"""
        [{"testIdentifier": "Rides/testA()", "attachments": [
          {"exportedFileName": "A.png", "suggestedHumanReadableName": "Home.png", "timestamp": 10},
          {"exportedFileName": "B.png", "suggestedHumanReadableName": "Home.png", "timestamp": 20},
          {"exportedFileName": "../C.png", "suggestedHumanReadableName": "Away.png", "timestamp": 20}]}]
        """#)
        XCTAssertEqual(TestPictures.exportedFile(in: manifest, for: .init(name: "Home.png", timestamp: 19.9)), "B.png")
        XCTAssertEqual(TestPictures.exportedFile(in: manifest, for: .init(name: "Away.png", timestamp: 20)), "C.png", "only ever in the folder")
        XCTAssertNil(TestPictures.exportedFile(in: manifest, for: .init(name: "Other.png", timestamp: 20)))
    }

    func testCIHandsOverTheFirstPicture() throws {
        let outputs = NSTemporaryDirectory() + "outputs-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: outputs, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: outputs) }
        let text = "Scheme App: FAILED\n✗ Rides/testA(): no\n" + TestPictures.line(path: "/l/a-1.jpg", test: "Rides/testA()") + "\n" + TestPictures.line(path: "/l/a-2.jpg", test: "Rides/testC()")
        let follower = CIFollower(send: { _ in throw ToolError("not asked") }, output: { _ in }, outputs: outputs)
        XCTAssertEqual(follower.follow(.init(id: "job_00000001", title: "tests", status: "failed", text: text)), 1)
        XCTAssertEqual(try String(contentsOfFile: outputs, encoding: .utf8), "screenshot=/l/a-1.jpg\n")
    }
}

final class JobLogTests: XCTestCase {
    func testTwoInTheSameSecondHaveTheirOwn() {
        let now = Date(timeIntervalSince1970: 1_798_846_989)
        let names = (0..<50).map { _ in JobLog.fileName("test", at: now) }
        XCTAssertEqual(Set(names).count, 50)
        // Still sorted by time, and still says what it's of.
        XCTAssertTrue(names[0].hasPrefix("2027-01-01T23-43-09Z-test-"), names[0])
        XCTAssertTrue(names[0].hasSuffix(".log"))
        XCTAssertTrue(JobLog.fileName("a/b c", at: now).contains("Z-a-b-c-"))
    }

    func testOnlyOldPicturesAreDeleted() {
        XCTAssertTrue(JobLog.isPicture("2027-01-01T23-43-09Z-launch-0a1b2c3d.jpg"))
        XCTAssertTrue(JobLog.isPicture("2027-01-01T23-43-09Z-test-0a1b2c3d-1.jpg"))
        XCTAssertFalse(JobLog.isPicture("2027-01-01T23-43-09Z-test-0a1b2c3d.log"))
        XCTAssertFalse(JobLog.isPicture("holiday.jpg"))
    }
}
