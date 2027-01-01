import XCTest
@testable import MiniRunCore
@testable import MiniRunKit

/// The parts of `minirun ci testflight` that lean on macOS's own tools, as far as they go without
/// an Apple certificate: everything up to signing, and every way of being refused after it.
final class TestFlightRunTests: XCTestCase {
    let team = "ABCDE12345", bundle = "com.example.app"
    var folder = ""

    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "testflight-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    private func makeRun(directory: String = "/", project: String? = nil, scheme: String? = nil) throws -> TestFlightRun {
        let garbage = Data("not a certificate".utf8).base64EncodedString()
        return TestFlightRun(
            request: TestFlightRequest(team: team, bundleID: bundle, build: "42.1", scheme: scheme, project: project, version: "3.2.1", internalOnly: true, directory: directory),
            secrets: try TestFlightSecrets(environment: [
                "MINIRUN_TF_CERTIFICATE": garbage, "MINIRUN_TF_PROFILE": garbage, "MINIRUN_TF_CERTIFICATE_PASSWORD": "hunter2",
            ]),
            output: { _ in }
        )
    }

    private func failure(_ body: () async throws -> Void) async -> String {
        do { try await body() } catch { return error.localizedDescription }
        return "(nothing was thrown)"
    }

    private func searchList() async throws -> String {
        try await Shell.check("/usr/bin/security", ["list-keychains", "-d", "user"]).stdout
    }

    func testArchivesUnsignedWithTheBuildNumber() async throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/HelloApp").path
        let app = folder + "/HelloApp"
        try FileManager.default.copyItem(atPath: fixture, toPath: app)
        let run = try makeRun(directory: app)
        let archive: String
        do {
            archive = try await run.archive(in: folder, log: URL(fileURLWithPath: folder + "/log"))
        } catch let error where error.localizedDescription.contains("is not installed") {
            throw XCTSkip("This Mac has no iOS device platform.")
        }
        let apps = try FileManager.default.contentsOfDirectory(atPath: archive + "/Products/Applications")
        let info = try Data(contentsOf: URL(fileURLWithPath: "\(archive)/Products/Applications/\(apps[0])/Info.plist"))
        let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: info, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(plist["CFBundleVersion"] as? String, "42.1")
        XCTAssertEqual(plist["CFBundleShortVersionString"] as? String, "3.2.1")
        XCTAssertEqual(plist["DTPlatformName"] as? String, "iphoneos")
        let signature = try await Shell.run("/usr/bin/codesign", ["-dv", "\(archive)/Products/Applications/\(apps[0])"])
        XCTAssertFalse(signature.stderr.contains("TeamIdentifier"), signature.stderr)

        let ipa = folder + "/App.ipa"
        try Data("ipa".utf8).write(to: URL(fileURLWithPath: ipa))
        let kept = try await run.keep(ipa, archive: archive, in: "kept")
        XCTAssertEqual(kept.ipa, app + "/kept/\(bundle)-42.1.ipa")
        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(kept.symbols)))
        let sum = try await TestFlightRun.sha256(kept.ipa)
        XCTAssertEqual(sum.count, 64)
    }

    func testAWrongCertificateFileLeavesNoKeychain() async throws {
        let before = try await searchList()
        let run = try makeRun()
        let text = await failure { try await run.withKeychain(folder) { _, _ in XCTFail("there's no identity") } }
        XCTAssertTrue(text.contains("Couldn't open the .p12"), text)
        XCTAssertFalse(text.contains("hunter2"), text)
        let after = try await searchList()
        XCTAssertEqual(before, after)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder), [])
    }

    func testOneRunAtATime() async throws {
        let path = folder + "/lock", first = try await OneAtATime.take(path)
        let second = Task { try await OneAtATime.take(path, poll: 0.05) }
        try await Task.sleep(nanoseconds: 200_000_000)
        let cancelled = Task { try await OneAtATime.take(path, poll: 60) }
        cancelled.cancel()
        let stopped = await cancelled.result
        XCTAssertThrowsError(try stopped.get())
        first.release()
        try await second.value.release()
    }

    func testOnlyAProfileItPutThereIsRemoved() throws {
        let fm = FileManager.default, path = folder + "/A.mobileprovision"
        try Data("yours".utf8).write(to: URL(fileURLWithPath: path))
        XCTAssertNil(try TestFlightRun.install(Data("new".utf8), uuid: "A", folder: folder))
        _ = try TestFlightRun.install(Data("old".utf8), uuid: "B", folder: folder) // as if killed
        try XCTUnwrap(TestFlightRun.install(Data("new".utf8), uuid: "B", folder: folder)).remove()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder), ["A.mobileprovision"])
    }

    func testAWrongProfileIsRefused() async throws {
        let run = try makeRun()
        let text = await failure { _ = try await run.decodeProfile(Data("nope".utf8)) }
        XCTAssertTrue(text.contains("MINIRUN_TF_PROFILE"), text)
    }

    func testReadsWhoACertificateBelongsTo() async throws {
        // One that's on every Mac.
        let pem = try await Shell.check("/usr/bin/security", [
            "find-certificate", "-c", "Apple Root CA", "-p", "/System/Library/Keychains/SystemRootCertificates.keychain",
        ]).stdout
        let body = pem.components(separatedBy: "-----END CERTIFICATE-----")[0].replacingOccurrences(of: "-----BEGIN CERTIFICATE-----", with: "")
        let der = try XCTUnwrap(Data(base64Encoded: body, options: .ignoreUnknownCharacters))
        let subject = try TestFlightRun.subject(of: der)
        XCTAssertTrue(subject.commonName.hasPrefix("Apple Root CA"), subject.commonName)
        XCTAssertEqual(subject.organizationalUnits, ["Apple Certification Authority"])
        XCTAssertThrowsError(try subject.check(team: team))
        XCTAssertThrowsError(try TestFlightRun.subject(of: Data("nope".utf8)))
    }

    func testAnAppNotSignedByTheTeamIsRefused() async throws {
        let app = folder + "/Payload/App.app"
        try FileManager.default.createDirectory(atPath: app, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: app + "/App")
        let info: [String: Any] = ["CFBundleIdentifier": bundle, "CFBundleExecutable": "App", "CFBundleShortVersionString": "1", "CFBundleVersion": "42.1"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: URL(fileURLWithPath: app + "/Info.plist"))
        let profile = try ProvisioningProfile(plist: PropertyListSerialization.data(fromPropertyList: [
            "Name": "P", "UUID": UUID().uuidString, "TeamIdentifier": [team], "ExpirationDate": Date(), "DeveloperCertificates": [Data()],
            "Entitlements": ["application-identifier": "\(team).\(bundle)"],
        ] as [String: Any], format: .xml, options: 0))
        let run = try makeRun(), identity = SigningIdentity(hash: "", certificate: Data())
        func refusal(_ name: String) async throws -> String {
            let ipa = "\(folder)/\(name).ipa", into = "\(folder)/\(name)"
            try FileManager.default.createDirectory(atPath: into, withIntermediateDirectories: true)
            try await Shell.check("/usr/bin/ditto", ["-c", "-k", "--keepParent", folder + "/Payload", ipa])
            return await failure { _ = try await run.inspect(ipa, identity: identity, profile: profile, in: into) }
        }
        let unsigned = try await refusal("unsigned")
        XCTAssertTrue(unsigned.contains("isn't properly signed by team \(team)"), unsigned)
        try await Shell.check("/usr/bin/codesign", ["--force", "--sign", "-", app])
        let adHoc = try await refusal("ad-hoc")
        XCTAssertTrue(adHoc.contains("isn't properly signed by team \(team)"), adHoc)
        try FileManager.default.createDirectory(atPath: app + "/PlugIns", withIntermediateDirectories: true)
        let withExtension = try await refusal("extension")
        XCTAssertTrue(withExtension.contains("PlugIns"), withExtension)
    }
}
