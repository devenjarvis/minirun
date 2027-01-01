import XCTest
@testable import MiniRunKit

private let team = "ABCDE12345", other = "ZYXWV98765", bundle = "com.example.app"
private let certificate = Data("leaf".utf8), otherCertificate = Data("another".utf8)
private let uuid = "0E1D2C3B-4A59-4687-9A0B-1C2D3E4F5A6B"

private func plist(_ object: [String: Any]) -> Data {
    try! PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
}

private func profilePlist(_ change: (inout [String: Any], inout [String: Any]) -> Void = { _, _ in }) -> Data {
    var entitlements: [String: Any] = [
        "application-identifier": "\(team).\(bundle)", "com.apple.developer.team-identifier": team, "get-task-allow": false,
    ]
    var root: [String: Any] = [
        "Name": "App Store", "UUID": uuid, "TeamIdentifier": [team], "Platform": ["iOS"],
        "ExpirationDate": Date(timeIntervalSinceNow: 86_400), "DeveloperCertificates": [certificate],
    ]
    change(&root, &entitlements)
    root["Entitlements"] = entitlements
    return plist(root)
}

private func message(_ body: () throws -> Void) -> String {
    do { try body() } catch { return error.localizedDescription }
    return "(nothing was thrown)"
}

final class TestFlightRequestTests: XCTestCase {
    let good = ["--team", team, "--bundle-id", bundle, "--build-number", "12.1", "--internal-only", "true"]
    func parse(_ argv: [String], _ environment: [String: String] = [:]) throws -> TestFlightRequest {
        try TestFlightRequest.parse(argv, environment: environment, currentDirectory: "/here")
    }

    func testReadsWhatItIsGiven() throws {
        let request = try parse(good + ["--scheme", "App"], ["GITHUB_WORKSPACE": "/work/app"])
        XCTAssertEqual(request, TestFlightRequest(team: team, bundleID: bundle, build: "12.1", scheme: "App", internalOnly: true, directory: "/work/app"))
        XCTAssertEqual(request.configuration, "Release")
        XCTAssertEqual(try parse(good).directory, "/here")
    }

    func testTheTeamIsNeverGuessed() {
        let environment = ["DEVELOPMENT_TEAM": other, "TEAM_ID": other, "MR_TEAM": other]
        XCTAssertTrue(message { _ = try self.parse(Array(self.good.dropFirst(2)), environment) }.contains("Pass --team"))
        XCTAssertTrue(message { _ = try self.parse(["--team", " "] + self.good.dropFirst(2), environment) }.contains("Pass --team"))
        XCTAssertTrue(message { _ = try self.parse(self.good + ["--team", other]) }.contains("given twice"))
        for bad in ["abcde12345", "ABCDE1234", "ABCDE123456", "ABCDE1234É", "ABCDE-1234", "*"] {
            XCTAssertThrowsError(try parse(["--team", bad] + good.dropFirst(2)), bad)
        }
    }

    func testOtherMistakes() {
        for argv in [["--wat"], good + ["--scheme"], ["--help"], good + ["--extra-arg", "-allowProvisioningUpdates"]] {
            XCTAssertThrowsError(try parse(argv), "\(argv)")
        }
        for bad in ["", "*", "app", "com.example.*", "com..app", "com.example.app/../x"] {
            XCTAssertThrowsError(try parse(["--team", team, "--bundle-id", bad, "--build-number", "1", "--internal-only", "true"]), bad)
        }
        for bad in ["", "0", "012", "1.02", "1.2.3.4", "1.", "-1", "1a", "1 2", "١"] {
            XCTAssertThrowsError(try parse(["--team", team, "--bundle-id", bundle, "--build-number", bad, "--internal-only", "true"]), bad)
        }
        for fine in ["1", "10", "3.0", "1.2.3"] {
            XCTAssertNoThrow(try parse(["--team", team, "--bundle-id", bundle, "--build-number", fine, "--internal-only", "true"]), fine)
        }
    }

    func testOnlyATeamOnTheMacsList() throws {
        let request = try parse(good)
        XCTAssertNoThrow(try request.checkAllowed(teams: [other, team]))
        XCTAssertThrowsError(try request.checkAllowed(teams: []))
        XCTAssertThrowsError(try request.checkAllowed(teams: [other]))
        XCTAssertEqual(MiniRunConfig().releaseTeams, [])
        XCTAssertEqual(try JSONDecoder().decode(MiniRunConfig.self, from: Data("{}".utf8)).releaseTeams, [])
        let saved = try JSONEncoder().encode(MiniRunConfig(releaseTeams: [team]))
        XCTAssertEqual(try JSONDecoder().decode(MiniRunConfig.self, from: saved).releaseTeams, [team])
    }

    func testUploadingHasToBeAskedForAndNeedsTheKeysIDs() throws {
        let issuer = "00000000-0000-0000-0000-000000000000"
        let store = ["--app-id", "1234567890", "--issuer-id", issuer, "--key-id", "ABCDEFGHIJ"]
        let practice = try parse(good)
        XCTAssertFalse(practice.upload)
        XCTAssertNil(practice.store)
        let lookups = try parse(good + store, ["MR_UPLOAD": "true"])
        XCTAssertFalse(lookups.upload, "the key's IDs alone don't upload")
        XCTAssertEqual(lookups.store, TestFlightRequest.Store(appID: "1234567890", issuerID: issuer, keyID: "ABCDEFGHIJ"))
        XCTAssertTrue(try parse(good + ["--upload"] + store).upload)
        XCTAssertThrowsError(try parse(good + ["--upload"]))
        for missing in stride(from: 0, to: store.count, by: 2) {
            var some = store
            some.removeSubrange(missing..<(missing + 2))
            XCTAssertThrowsError(try parse(good + some), "\(some)")
            XCTAssertThrowsError(try parse(good + ["--upload"] + some), "\(some)")
        }
        XCTAssertThrowsError(try parse(good + ["--upload", "--app-id", bundle] + store.dropFirst(2)))
    }

    func testTheDaemonCannotRunIt() {
        XCTAssertFalse(CIRun.commands.contains { $0.command == "testflight" })
        XCTAssertThrowsError(try CIRun.parse(["testflight"], environment: ["GITHUB_REPOSITORY": "you/app"]))
    }

    func testTheExportNamesEverythingAndUploadsNothing() throws {
        let request = try parse(good), profile = try ProvisioningProfile(plist: profilePlist())
        let data = try request.exportOptions(identity: "AB12", profile: profile)
        let options = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
        XCTAssertEqual(options["destination"] as? String, "export")
        XCTAssertEqual(options["method"] as? String, "app-store-connect")
        XCTAssertEqual(options["signingStyle"] as? String, "manual")
        XCTAssertEqual(options["teamID"] as? String, team)
        XCTAssertEqual(options["signingCertificate"] as? String, "AB12")
        XCTAssertEqual(options["provisioningProfiles"] as? [String: String], [bundle: uuid])
        XCTAssertEqual(options["manageAppVersionAndBuildNumber"] as? Bool, false)
        XCTAssertEqual(options["testFlightInternalTestingOnly"] as? Bool, true)
        XCTAssertEqual(request.archiveSettings, ["CODE_SIGNING_ALLOWED=NO", "CURRENT_PROJECT_VERSION=12.1"])
    }

    func testWhoCanGetTheBuildIsAlwaysSaid() throws {
        let unsaid = Array(good.dropLast(2)), profile = try ProvisioningProfile(plist: profilePlist())
        XCTAssertTrue(message { _ = try self.parse(unsaid) }.contains("Pass --internal-only"))
        for bad in ["", "yes", "TRUE", "1"] { XCTAssertThrowsError(try parse(unsaid + ["--internal-only", bad]), bad) }
        let promotable = try parse(unsaid + ["--internal-only", "false"])
        let options = try PropertyListSerialization.propertyList(from: promotable.exportOptions(identity: "AB", profile: profile), options: [], format: nil) as? [String: Any]
        XCTAssertEqual(options?["testFlightInternalTestingOnly"] as? Bool, false)
    }

    func testVersionAndCommit() throws {
        let sha = String(repeating: "aB", count: 20)
        let request = try parse(good + ["--version", "2027.1.0", "--commit", sha])
        XCTAssertEqual(request.commit, sha.lowercased())
        XCTAssertEqual(request.archiveSettings.last, "MARKETING_VERSION=2027.1.0")
        for bad in [["--version", "1.0-beta"], ["--version", "1 X=Y"], ["--commit", "main"], ["--commit", "abc1234"]] {
            XCTAssertThrowsError(try parse(good + bad), "\(bad)")
        }
    }

    func testOutputsAreOneLineEach() throws {
        var outputs = TestFlightOutputs()
        outputs.set("state", "unknown")
        outputs.set("version", "1\nstate=complete")
        outputs.set("build-id", nil)
        outputs.set("state", "processing")
        XCTAssertEqual(outputs.text, "state=processing\n")
        let path = NSTemporaryDirectory() + "outputs-\(UUID().uuidString)"
        try "before=1\n".write(toFile: path, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: path) }
        outputs.write(to: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "before=1\nstate=processing\n")
    }

    func testFindsEntitlementsTheArchiveWouldLose() throws {
        let settings = #"[{"target":"App","buildSettings":{"CODE_SIGN_ENTITLEMENTS":"App/App.entitlements"}},{"target":"Kit","buildSettings":{"CODE_SIGN_ENTITLEMENTS":""}},{"target":"Plain","buildSettings":{}}]"#
        XCTAssertEqual(try TestFlightRequest.targetsWithEntitlements(buildSettings: Data(settings.utf8)), ["App"])
        XCTAssertThrowsError(try TestFlightRequest.targetsWithEntitlements(buildSettings: Data("{}".utf8)))
    }
}

final class TestFlightSecretsTests: XCTestCase {
    let environment = [
        "MINIRUN_TF_CERTIFICATE": "bGVh\nZg==\n", "MINIRUN_TF_CERTIFICATE_PASSWORD": "hunter 2", "MINIRUN_TF_PROFILE": "cHJvZmlsZQ==", "PATH": "/bin",
    ]

    func testReadsThemAndNeverPrintsThem() throws {
        let secrets = try TestFlightSecrets(environment: environment)
        XCTAssertEqual(secrets.certificate, certificate)
        XCTAssertNil(secrets.key)
        XCTAssertThrowsError(try secrets.storeKey(TestFlightRequest.Store(appID: "1", issuerID: UUID().uuidString, keyID: "ABCDEFGHIJ")))
        var dumped = ""
        dump(secrets, to: &dumped)
        for text in ["\(secrets)", String(reflecting: secrets), dumped] { XCTAssertFalse(text.contains("hunter"), text) }
    }

    func testErrorsNameTheVariableAndNotItsValue() {
        for (name, value) in [("CERTIFICATE", ""), ("CERTIFICATE", "s3cret!"), ("PROFILE", "s3cret!"), ("CERTIFICATE_PASSWORD", "s3cret\""), ("CERTIFICATE_PASSWORD", "s3cret\nx"), ("CERTIFICATE_PASSWORD", "s3cret\\")] {
            var changed = environment
            changed["MINIRUN_TF_" + name] = value
            let text = message { _ = try TestFlightSecrets(environment: changed) }
            XCTAssertTrue(text.contains("MINIRUN_TF_" + name), text)
            XCTAssertFalse(text.contains("s3cret"), text)
        }
    }

    func testProgramsItStartsDoNotInheritThem() async throws {
        let result = try await Shell.run("/usr/bin/env", [], environment: ["MINIRUN_TF_TEST_ONLY": "s3cret", "MINIRUN_OTHER": "kept"])
        XCTAssertFalse(result.stdout.contains("MINIRUN_TF_"))
        XCTAssertTrue(result.stdout.contains("MINIRUN_OTHER=kept"), "exit \(result.exitCode), \(result.stdout.utf8.count) bytes")
        XCTAssertTrue(result.stdout.contains("PATH="))
    }
}

final class SigningCheckTests: XCTestCase {
    func testAnAppStoreProfileForThisTeamAndApp() throws {
        XCTAssertNoThrow(try ProvisioningProfile(plist: profilePlist()).check(team: team, bundleID: bundle))
    }

    func testAnyOtherProfileStopsIt() throws {
        let changes: [(String, (inout [String: Any], inout [String: Any]) -> Void)] = [
            ("another team", { root, _ in root["TeamIdentifier"] = [other] }),
            ("another team", { root, _ in root["TeamIdentifier"] = [team, other] }),
            ("another team", { _, entitlements in entitlements["com.apple.developer.team-identifier"] = other }),
            ("isn't for", { _, entitlements in entitlements["application-identifier"] = "\(other).\(bundle)" }),
            ("isn't for", { _, entitlements in entitlements["application-identifier"] = "\(team).*" }),
            ("isn't for", { _, entitlements in entitlements["application-identifier"] = "\(team).com.example.other" }),
            ("App Store", { _, entitlements in entitlements["get-task-allow"] = true }),
            ("App Store", { root, _ in root["ProvisionedDevices"] = ["0000"] }),
            ("App Store", { root, _ in root["ProvisionsAllDevices"] = true }),
            ("iOS", { root, _ in root["Platform"] = ["OSX"] }),
            ("expired", { root, _ in root["ExpirationDate"] = Date(timeIntervalSinceNow: -1) }),
        ]
        for (index, change) in changes.enumerated() {
            let profile = try ProvisioningProfile(plist: profilePlist(change.1))
            let text = message { try profile.check(team: team, bundleID: bundle) }
            XCTAssertTrue(text.hasPrefix("Stopped") && text.contains(change.0), "\(index): \(text)")
        }
        XCTAssertThrowsError(try ProvisioningProfile(plist: profilePlist { root, _ in root["UUID"] = "../../x" }))
        XCTAssertThrowsError(try ProvisioningProfile(plist: Data("nope".utf8)))
    }

    func testTheCertificatesTeam() {
        XCTAssertNoThrow(try CertificateSubject(commonName: "Apple Distribution: You (\(team))", organizationalUnits: [team]).check(team: team))
        // The name alone proves nothing.
        for units in [[other], [], [team, other]] {
            XCTAssertThrowsError(try CertificateSubject(commonName: "Apple Distribution: You (\(team))", organizationalUnits: units).check(team: team))
        }
        XCTAssertThrowsError(try CertificateSubject(commonName: "Apple Development: You", organizationalUnits: [team]).check(team: team))
    }

    static let sha1 = String(repeating: "AB", count: 20)
    static let identities = "  1) \(sha1) \"Apple Distribution: You (\(team))\"\n     1 valid identities found\n"
    static let certificates = """
    SHA-256 hash: 00
    SHA-1 hash: \(String(repeating: "CD", count: 20))
    -----BEGIN CERTIFICATE-----
    \(otherCertificate.base64EncodedString())
    -----END CERTIFICATE-----
    SHA-256 hash: 00
    SHA-1 hash: \(sha1)
    -----BEGIN CERTIFICATE-----
    bGVh
    Zg==
    -----END CERTIFICATE-----
    """

    func testReadsTheOneIdentity() throws {
        let identity = try SigningIdentity(identities: Self.identities, certificates: Self.certificates)
        XCTAssertEqual(identity, SigningIdentity(hash: Self.sha1, certificate: certificate))
        XCTAssertNoThrow(try identity.check(allowedBy: ProvisioningProfile(plist: profilePlist())))
        XCTAssertThrowsError(try identity.check(allowedBy: ProvisioningProfile(plist: profilePlist { root, _ in root["DeveloperCertificates"] = [otherCertificate] })))
        XCTAssertThrowsError(try SigningIdentity(identities: "     0 valid identities found\n", certificates: Self.certificates))
        XCTAssertThrowsError(try SigningIdentity(identities: Self.identities + "  2) \(String(repeating: "CD", count: 20)) \"Apple Development: You\"\n", certificates: Self.certificates))
        XCTAssertThrowsError(try SigningIdentity(identities: Self.identities, certificates: ""))
    }

    func testTheSignedApp() throws {
        let request = TestFlightRequest(team: team, bundleID: bundle, build: "12", version: "0.1", internalOnly: true, directory: "/x")
        let identity = SigningIdentity(hash: Self.sha1, certificate: certificate)
        let profile = try ProvisioningProfile(plist: profilePlist())
        func app(
            id: String = bundle, build: String = "12", signer: String = team, identifier: String = bundle,
            version: String = "0.1", appID: String = "\(team).\(bundle)", entitled: String? = team, debug: Bool = false, with leaf: Data = certificate
        ) throws -> SignedApp {
            var entitlements: [String: Any] = ["application-identifier": appID, "get-task-allow": debug]
            entitlements["com.apple.developer.team-identifier"] = entitled
            return try SignedApp(
                infoPlist: plist(["CFBundleIdentifier": id, "CFBundleShortVersionString": version, "CFBundleVersion": build]),
                codesign: "Executable=/x/App\nIdentifier=\(identifier)\nAuthority=Apple Distribution: You\nTeamIdentifier=\(signer)\n",
                entitlements: plist(entitlements), certificate: leaf
            )
        }
        XCTAssertNoThrow(try app().check(request, identity: identity, profile: profile, embedded: profile))
        XCTAssertFalse(try app().answersEncryption)
        let wrong = try [
            app(id: "com.example.other"), app(build: "1"), app(version: "0.2"), app(signer: other), app(signer: "not set"), app(identifier: "com.example.other"),
            app(appID: "\(other).\(bundle)"), app(entitled: other), app(entitled: nil), app(debug: true), app(with: otherCertificate),
        ]
        for (index, app) in wrong.enumerated() {
            XCTAssertThrowsError(try app.check(request, identity: identity, profile: profile, embedded: profile), "\(index)")
        }
        let swapped = try ProvisioningProfile(plist: profilePlist { root, _ in root["Name"] = "Another" })
        XCTAssertThrowsError(try app().check(request, identity: identity, profile: profile, embedded: swapped))
        XCTAssertThrowsError(try SignedApp(infoPlist: plist([:]), codesign: "", entitlements: plist([:]), certificate: certificate))
    }
}

final class SigningKeychainTests: XCTestCase {
    /// Stands in for /usr/bin/security.
    actor Security {
        var commands: [String] = []
        var arguments: [[String]] = []
        var list = ["/Users/you/Library/Keychains/login.keychain-db"]
        let failing: String?
        init(failing: String? = nil) { self.failing = failing }
        func clearList() { list = [] }

        func run(_ program: String, _ args: [String], _ stdin: Data?) throws -> ShellResult {
            XCTAssertEqual(program, "/usr/bin/security")
            arguments.append(args)
            let typed = stdin.map { String(decoding: $0, as: UTF8.self) } ?? ""
            if !typed.isEmpty { commands.append(typed) }
            if let failing, typed.hasPrefix(failing) { return ShellResult(exitCode: 1, stdout: "", stderr: typed) }
            switch args.first {
            case "find-identity": return ShellResult(exitCode: 0, stdout: SigningCheckTests.identities)
            case "find-certificate": return ShellResult(exitCode: 0, stdout: SigningCheckTests.certificates)
            case "list-keychains":
                if let at = args.firstIndex(of: "-s") { list = Array(args[(at + 1)...]) }
                return ShellResult(exitCode: 0, stdout: list.map { "    \"\($0)\"\n" }.joined())
            default: return ShellResult(exitCode: 0, stdout: "")
            }
        }
    }

    var folder = ""
    override func setUpWithError() throws {
        folder = NSTemporaryDirectory() + "keychain-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(atPath: folder) }

    private func use(_ security: Security, _ body: @escaping @Sendable (SigningKeychain) async throws -> Void = { _ in }) async throws {
        try await SigningKeychain.with(folder: folder, certificate: certificate, password: "hunter2", run: { try await security.run($0, $1, $2) }) { keychain, _ in
            try await body(keychain)
        }
    }

    private func leftovers() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder) }

    func testIsSearchedOnlyWhileSigningAndLeavesNothing() async throws {
        let security = Security(), login = await security.list
        try await use(security) { keychain in
            try await keychain.setSearched(true)
            let list = await security.list
            XCTAssertEqual(list, [keychain.path] + login, "before a login keychain that may hold the same certificate")
        }
        let list = await security.list, arguments = await security.arguments, commands = await security.commands
        XCTAssertEqual(list, login)
        XCTAssertEqual(arguments.last?.first, "delete-keychain")
        XCTAssertFalse(arguments.joined().contains { $0.contains("hunter2") }, "never in the process list")
        XCTAssertTrue(commands.allSatisfy { $0.split(separator: "\n").count == 1 }, "one at a time, or a failure goes unseen")
        XCTAssertEqual(try leftovers(), [])
    }

    func testNeverEmptiesOrNeedlesslySetsTheSearchList() async throws {
        let security = Security()
        try await use(security)
        let untouched = await security.arguments
        XCTAssertFalse(untouched.contains { $0.contains("-s") && $0.first == "list-keychains" })
        await security.clearList()
        do {
            try await use(security) { try await $0.setSearched(true) }
            XCTFail("an empty list can't be right")
        } catch {}
        let after = await security.arguments
        XCTAssertFalse(after.contains { $0.contains("-s") && $0.first == "list-keychains" })
    }

    func testAFailureCleansUpAndSaysNoPassword() async throws {
        for step in ["create-keychain", "unlock-keychain", "import", "set-key-partition-list"] {
            let security = Security(failing: step)
            do {
                try await use(security)
                XCTFail("\(step) should have failed")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("hunter2"), error.localizedDescription)
            }
            let last = await security.arguments.last
            XCTAssertEqual(last?.first, "delete-keychain", step)
            XCTAssertEqual(try leftovers(), [], step)
        }
    }

    func testCancellingStillCleansUp() async throws {
        let security = Security(), started = expectation(description: "signing")
        let folder = folder
        let task = Task {
            try await SigningKeychain.with(folder: folder, certificate: certificate, password: "x", run: { program, arguments, stdin in
                // As Shell.run does for a cancelled task.
                try Task.checkCancellation()
                return try await security.run(program, arguments, stdin)
            }) { keychain, _ in
                try await keychain.setSearched(true)
                started.fulfill()
                try await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        await fulfillment(of: [started], timeout: 10)
        task.cancel()
        _ = await task.result
        let list = await security.list, last = await security.arguments.last
        XCTAssertEqual(list, ["/Users/you/Library/Keychains/login.keychain-db"])
        XCTAssertEqual(last?.first, "delete-keychain")
    }

    func testTheSearchListKeepsWhatIsNotOurs() {
        let output = SigningKeychain.paths("    \"/l/login.keychain-db\"\n    \"/private/t/minirun-testflight-A.keychain-db\"\n    \"/t/minirun-testflight-gone.keychain-db\"\n    \"/t/minirun-testflight-other.keychain-db\"\n")
        let list = SigningKeychain.searchList(output, adding: nil, removing: "/t/minirun-testflight-A.keychain-db") { !$0.contains("gone") }
        XCTAssertEqual(list, ["/l/login.keychain-db", "/t/minirun-testflight-other.keychain-db"])
    }
}
