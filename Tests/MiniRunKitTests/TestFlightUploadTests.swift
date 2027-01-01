import XCTest
@testable import MiniRunKit

final class TestFlightUploadTests: XCTestCase {
    private let app = TestFlightUpload.App(appID: "1234567890", bundleID: "com.example.app", version: "1.2.0", build: "42")
    private var base: URL!
    private var ipa: String { base.appendingPathComponent("My App.ipa").path }
    private var temporary: URL { base.appendingPathComponent("tmp") }

    /// What the fake altool was asked, and what it saw on disk while it ran.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var _arguments: [[String]] = [], _log: [String] = []
        var arguments: [[String]] { lock.withLock { _arguments } }
        var log: [String] { lock.withLock { _log } }
        func ran(_ arguments: [String]) { lock.withLock { _arguments.append(arguments) } }
        func note(_ line: String) { lock.withLock { _log.append(line) } }
    }

    private let calls = Calls()

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent("minirun-upload-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        try Data("ipa".utf8).write(to: URL(fileURLWithPath: ipa))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: base) }

    private func send(_ run: @escaping TestFlightUpload.Run) async throws {
        let calls = calls
        try await TestFlightUpload.send(ipa: ipa, app: app, key: FakeKey.make(), timeout: 900, temporaryDirectory: temporary, log: { calls.note($0) }) { executable, arguments, timeout in
            calls.ran([executable] + arguments)
            return try await run(executable, arguments, timeout)
        }
    }

    private func failure(_ run: @escaping TestFlightUpload.Run, file: StaticString = #filePath, line: UInt = #line) async -> String {
        do {
            try await send(run)
            XCTFail("should have failed", file: file, line: line)
            return ""
        } catch {
            XCTAssertTrue(error is ToolError, "\(error)", file: file, line: line)
            FakeKey.assertHidden(error.localizedDescription, file: file, line: line)
            return error.localizedDescription
        }
    }

    private func assertNothingLeft(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporary.path), [], "the key's folder is gone", file: file, line: line)
    }

    func testArguments() {
        XCTAssertEqual(
            TestFlightUpload.arguments(ipa: "/w/App.ipa", app: app, keyID: FakeKey.id, issuerID: FakeKey.issuer, keyPath: "/t/AuthKey_ABCDE12345.p8"),
            ["altool", "--upload-package", "/w/App.ipa", "--platform", "ios", "--apple-id", "1234567890", "--bundle-id", "com.example.app",
             "--bundle-version", "42", "--bundle-short-version-string", "1.2.0",
             "--api-key", "ABCDE12345", "--api-issuer", FakeKey.issuer, "--p8-file-path", "/t/AuthKey_ABCDE12345.p8"]
        )
        XCTAssertEqual(AppStoreConnect.Platform.allCases.map(\.altoolName), ["ios", "appletvos", "visionos", "macos"], "altool's names")
    }

    func testTheKeyIsPrivateAndOnlyThereDuringTheUpload() async throws {
        try await send { executable, arguments, timeout in
            XCTAssertEqual(executable, "xcrun")
            XCTAssertEqual(timeout, 900)
            let path = try XCTUnwrap(arguments.last)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), FakeKey.pem)
            func permissions(_ path: String) throws -> Int? { (try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue }
            XCTAssertEqual(try permissions(path), 0o600)
            XCTAssertEqual(try permissions((path as NSString).deletingLastPathComponent), 0o700)
            return ShellResult(exitCode: 0, stdout: "No errors uploading\n" + FakeKey.pem + "done")
        }
        XCTAssertEqual(calls.arguments.count, 1)
        FakeKey.assertHidden(calls.arguments[0].joined(separator: " "))
        XCTAssertEqual(calls.log, ["No errors uploading", "[hidden]", "done"])
        assertNothingLeft()
    }

    func testAFailureIsNeverTriedAgain() async {
        let token = "eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJ4In0.c2ln"
        let text = await failure { _, _, _ in ShellResult(exitCode: 1, stdout: "Uploading", stderr: "ERROR: Bad thing \(FakeKey.lines[1]) Bearer \(token)") }
        XCTAssertTrue(text.contains("exit status 1") && text.contains("Bad thing [hidden] Bearer [hidden]"), text)
        XCTAssertTrue(text.contains("may still have gone through") && text.contains("App Store Connect"), text)
        XCTAssertEqual(calls.arguments.count, 1)
        FakeKey.assertHidden(calls.log.joined(separator: "\n"))
        assertNothingLeft()
    }

    func testLongOutputIsCutOnlyAfterTheKeyIsOut() async {
        // Cut first, the last 1500 characters would start inside a key line and keep the rest of it.
        let text = await failure { _, _, _ in ShellResult(exitCode: 1, stdout: FakeKey.lines[0] + String(repeating: "x", count: 1470)) }
        XCTAssertFalse(text.contains(FakeKey.lines[0].suffix(20)), text)
        XCTAssertLessThan(text.count, 2000)
    }

    func testAnErrorWithExitStatusZeroIsAFailure() {
        for bad in ["*** ERROR: Asset validation failed (90189)", "2027-01-01 12:00 altool[1]  ERROR: [x] The bundle is invalid", "done\nERROR: no"] {
            XCTAssertTrue(TestFlightUpload.saysFailed(bad), bad)
        }
        for fine in ["", "No errors uploading 'App.ipa'.", "UPLOAD SUCCEEDED with no errors", "ERROR: retried a part\nUPLOAD SUCCEEDED with no errors"] {
            XCTAssertFalse(TestFlightUpload.saysFailed(fine), fine)
        }
    }

    func testTimeoutsAndLaunchFailures() async {
        var text = await failure { _, _, _ in ShellResult(exitCode: 15, stdout: "", timedOut: true) }
        XCTAssertTrue(text.contains("didn't finish in 900 seconds") && text.contains("may still have gone through"), text)
        assertNothingLeft()
        text = await failure { _, _, _ in throw ToolError("no xcrun " + FakeKey.pem) }
        XCTAssertTrue(text.contains("Couldn't run altool: no xcrun [hidden]"), text)
        XCTAssertEqual(calls.arguments.count, 2, "one each")
        assertNothingLeft()
    }

    func testCancellingRemovesTheKeyAndSaysToCheck() async {
        // Shell.run comes back with a failed result when cancelled; another runner might throw.
        for throwing in [false, true] {
            let started = expectation(description: "altool started")
            let task = Task {
                await failure { _, _, _ in
                    started.fulfill()
                    do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { if throwing { throw error } }
                    return ShellResult(exitCode: 15, stdout: "")
                }
            }
            await fulfillment(of: [started], timeout: 10)
            task.cancel()
            let text = await task.value
            XCTAssertTrue(text.contains("was cancelled") && text.contains("may still have gone through"), text)
            assertNothingLeft()
        }
    }

    func testCancelledBeforeTheUploadNeverStartsIt() async {
        let task = Task {
            while !Task.isCancelled { await Task.yield() }
            try await send { _, _, _ in ShellResult(exitCode: 0, stdout: "") }
        }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(calls.arguments.count, 0)
        assertNothingLeft()
    }

    func testARealProgramGetsTheKeyFile() async throws {
        // `test -f <path>` through the real Shell.run, in altool's place.
        try await send { _, arguments, timeout in try await TestFlightUpload.defaultRun("test", ["-f", arguments.last ?? ""], timeout) }
        assertNothingLeft()
    }

    func testWrongValuesNeverReachAltool() async {
        var wrong = [app, app, app, app, app]
        wrong[0].appID = "--verbose"
        wrong[1].bundleID = "--wait"
        wrong[2].version = "1.2-beta"
        wrong[3].build = ""
        for (index, app) in wrong.enumerated() {
            let path = index == 4 ? base.appendingPathComponent("missing.ipa").path : ipa
            await assertRefused(ipa: path, app: app)
        }
        await assertRefused(ipa: temporary.path, app: app)
        await assertRefused(ipa: "App.ipa", app: app)
        assertNothingLeft()
    }

    private func assertRefused(ipa: String, app: TestFlightUpload.App, in folder: URL? = nil, line: UInt = #line) async {
        do {
            try await TestFlightUpload.send(ipa: ipa, app: app, key: FakeKey.make(), temporaryDirectory: folder ?? temporary, run: { _, _, _ in
                XCTFail("altool ran", line: line)
                return ShellResult(exitCode: 0, stdout: "")
            })
            XCTFail("should have been refused", line: line)
        } catch {
            XCTAssertTrue(error is ToolError, "\(error)", line: line)
        }
    }

    func testNoPrivateFolderNoUpload() async {
        await assertRefused(ipa: ipa, app: app, in: base.appendingPathComponent("nowhere"))
    }

    func testRedact() {
        let key = FakeKey.make()
        XCTAssertEqual(TestFlightUpload.redact("a \(FakeKey.pem)b", key: key), "a [hidden]\nb")
        XCTAssertEqual(TestFlightUpload.redact("a \(FakeKey.pem)b"), "a [hidden]\nb", "any PEM, without knowing the key")
        XCTAssertEqual(TestFlightUpload.redact("-----BEGIN PRIVATE KEY-----\nabc"), "[hidden]", "cut short")
        XCTAssertEqual(TestFlightUpload.redact(FakeKey.lines.joined(), key: key), "[hidden]")
        XCTAssertEqual(TestFlightUpload.redact(FakeKey.lines.joined(separator: "\\n"), key: key), "[hidden]\\n[hidden]\\n[hidden]")
        for line in FakeKey.lines { XCTAssertEqual(TestFlightUpload.redact("x=\(line);", key: key), "x=[hidden];") }
        XCTAssertEqual(TestFlightUpload.redact("Bearer eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJ4In0.a-b_c ok"), "Bearer [hidden] ok")
        XCTAssertEqual(TestFlightUpload.redact("Build 42 of com.example.app: no errors", key: key), "Build 42 of com.example.app: no errors")
    }
}
