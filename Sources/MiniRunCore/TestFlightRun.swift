import Foundation
import MiniRunKit
import Security

/// Does what `minirun ci testflight` asks: checks the secrets, archives, signs, checks the signed
/// app and, with `--upload`, sends it. See `TestFlightRequest` for why it's built this way.
public struct TestFlightRun: Sendable {
    let request: TestFlightRequest
    let secrets: TestFlightSecrets
    let output: @Sendable (String) -> Void
    /// Called each time there's more to tell the workflow, so a run that fails later still says
    /// what it sent.
    let report: @Sendable (TestFlightOutputs) -> Void

    public init(
        request: TestFlightRequest, secrets: TestFlightSecrets, output: @escaping @Sendable (String) -> Void,
        report: @escaping @Sendable (TestFlightOutputs) -> Void = { _ in }
    ) {
        self.report = report
        self.request = request
        self.secrets = secrets
        self.output = output
    }

    /// Returns what to tell the person who started it. Throws if anything isn't as asked, and a
    /// `CancellationError` only while nothing has been sent.
    public func run() async throws -> String {
        let lock = try await OneAtATime.take(waiting: { output("Waiting for another TestFlight run on this Mac to finish…") })
        defer { lock.release() }
        let folder = try Self.makeWorkFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        // One each: a program's output replaces what its log file held.
        let archiveLog = Self.newLog("archive"), exportLog = Self.newLog("export")
        output("\(request.upload ? "TestFlight upload" : "Practice run") for \(request.bundleID) build \(request.build), team \(request.team).\(request.upload ? "" : " Nothing will be sent.")")

        let commit = try await checkCommit()
        let ready: (ipa: String, app: SignedApp, earlierFailures: Set<String>)
        var outputs = TestFlightOutputs()
        let store = try request.store.map { store in (id: store.appID, key: try secrets.storeKey(store)) }
        let connect = try store.map { try AppStoreConnect.live(key: $0.key) }
        do {
            // First what needs no network: the secrets are for this team and this app.
            let profile = try await decodeProfile(secrets.profile)
            try profile.check(team: request.team, bundleID: request.bundleID)
            try await withKeychain(folder) { _, identity in
                try Self.subject(of: identity.certificate).check(team: request.team)
                try identity.check(allowedBy: profile)
            }
            output("The certificate and the profile \"\(profile.name)\" are team \(request.team)'s, for this app.")
            // Then that the key is. It can only read: see `AppStoreConnect`.
            if let connect, let store {
                try await connect.confirmApp(bundleID: request.bundleID, appID: store.id)
                output("The App Store Connect key sees \(request.bundleID) as app \(store.id).")
            }

            let archive = try await archive(in: folder, log: archiveLog)
            let (ipa, app) = try await withKeychain(folder) { keychain, identity in
                try await keychain.setSearched(true)
                let ipa = try await export(archive, identity: identity, profile: profile, in: folder, log: exportLog)
                return (ipa, try await inspect(ipa, identity: identity, profile: profile, in: folder))
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: ipa)[.size] as? Int) ?? 0
            output("The signed app is \(app.bundleID) \(app.version) (\(app.build)), signed by team \(app.signatureTeam), \(size / 1_000_000) MB.")
            if !app.answersEncryption {
                output("Its Info.plist has no ITSAppUsesNonExemptEncryption, so testers won't get a build until you answer Apple's question about encryption in App Store Connect.")
            }
            var failures: Set<String> = []
            if let connect, let store {
                failures = try await connect.ensureBuildNumberIsFree(appID: store.id, version: app.version, build: app.build, log: output)
                output("Build \(app.build) of \(app.version) is free.")
            }
            outputs.set("version", app.version)
            outputs.set("build-number", app.build)
            outputs.set("commit", commit)
            outputs.set("ipa-sha256", try await Self.sha256(ipa))
            if let keep = request.keep {
                let kept = try await self.keep(ipa, archive: archive, in: keep)
                outputs.set("ipa", kept.ipa)
                outputs.set("dsyms", kept.symbols)
            }
            outputs.set("state", "not-sent")
            report(outputs)
            try Task.checkCancellation()
            ready = (ipa, app, failures)
        } catch {
            // A cancelled program fails in all sorts of ways.
            if Task.isCancelled { throw CancellationError() }
            throw error
        }

        let logs = "Logs: \(archiveLog.path)\n      \(exportLog.path)"
        guard request.upload, let connect, let store else {
            return "Practice run passed. Nothing was sent.\n\(logs)"
        }
        return try await send(ready.ipa, in: folder, ready.app, with: connect, appID: store.id, key: store.key, ignoring: ready.earlierFailures, outputs: outputs) + "\n" + logs
    }

    private func send(_ ipa: String, in folder: String, _ app: SignedApp, with connect: AppStoreConnect, appID: String, key: AppStoreConnectKey, ignoring: Set<String>, outputs: TestFlightOutputs) async throws -> String {
        let name = "Build \(app.build) of \(app.version)"
        var outputs = outputs
        func say(_ state: String, buildID: String? = nil) {
            outputs.set("state", state)
            outputs.set("build-id", buildID)
            report(outputs)
        }
        output("Uploading…")
        // Until altool says it worked: if it fails, the upload may still have gone through.
        say("unknown")
        try await TestFlightUpload.send(
            ipa: ipa, app: TestFlightUpload.App(appID: appID, bundleID: app.bundleID, version: app.version, build: app.build),
            key: key, temporaryDirectory: URL(fileURLWithPath: folder), log: output
        )
        say("processing")
        output("Uploaded. Waiting for Apple to process it…")
        let outcome: AppStoreConnect.Outcome
        do {
            outcome = try await connect.waitForProcessing(appID: appID, version: app.version, build: app.build, ignoring: ignoring, log: output)
        } catch is CancellationError {
            throw ToolError("\(name) was uploaded. minirun was stopped while waiting for Apple to process it, which goes on without it. Don't upload it again.")
        }
        switch outcome {
        case .complete(let warnings, let buildID):
            say("complete", buildID: buildID)
            return "\(name) is in TestFlight, \(request.internalOnly ? "for internal testers only" : "and can be promoted in App Store Connect").\(app.answersEncryption ? "" : " It says Missing Compliance until you answer Apple's question about encryption there.")" + warnings.map { "\nApple warns: \($0)" }.joined()
        case .failed(let errors):
            say("failed")
            throw ToolError("\(name) was uploaded, but Apple refused it:\n" + errors.joined(separator: "\n"))
        case .stillProcessing(listed: false):
            throw ToolError("altool says \(name) was uploaded, but App Store Connect hasn't listed it. It may not have arrived. Look under Build Uploads in the app's TestFlight tab before you run this again.")
        case .stillProcessing(listed: true):
            return "\(name) was uploaded, and Apple is still processing it. Look at the app's TestFlight tab later; don't upload it again."
        }
    }

    /// The commit being built, or nil outside a git checkout. With `--commit` it has to be that
    /// one, with no tracked file changed.
    func checkCommit() async throws -> String? {
        let head = try await Shell.run("/usr/bin/git", ["rev-parse", "HEAD"], cwd: request.directory)
        let commit = head.succeeded ? head.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        guard let wanted = request.commit else { return commit }
        guard commit == wanted else { throw ToolError("Stopped: the checkout is at \(commit ?? "no commit"), not \(wanted).") }
        let changed = try await Shell.check("/usr/bin/git", ["status", "--porcelain", "--untracked-files=no"], cwd: request.directory)
        guard changed.stdout.isEmpty else { throw ToolError("Stopped: files in the checkout were changed since \(wanted.prefix(10)):\n\(changed.tail(1000))") }
        return commit
    }

    static func sha256(_ path: String) async throws -> String {
        let sum = try await Shell.check("/usr/bin/shasum", ["-a", "256", path], timeout: 300, what: "Hashing the .ipa").stdout.prefix(64)
        guard sum.count == 64, sum.allSatisfy(\.isHexDigit) else { throw ToolError("Couldn't hash the .ipa.") }
        return String(sum)
    }

    /// Copies the signed app and its debug symbols out of the folder that's about to be deleted.
    func keep(_ ipa: String, archive: String, in folder: String) async throws -> (ipa: String, symbols: String?) {
        let root = URL(fileURLWithPath: folder, relativeTo: URL(fileURLWithPath: request.directory)).path
        let name = "\(request.bundleID)-\(request.build)"
        let ipaCopy = "\(root)/\(name).ipa", symbolsCopy = "\(root)/\(name).dSYMs.zip", symbols = archive + "/dSYMs"
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        for old in [ipaCopy, symbolsCopy] { try? FileManager.default.removeItem(atPath: old) }
        try FileManager.default.copyItem(atPath: ipa, toPath: ipaCopy)
        guard FileManager.default.fileExists(atPath: symbols) else { return (ipaCopy, nil) }
        try await Shell.check("/usr/bin/ditto", ["-c", "-k", "--keepParent", symbols, symbolsCopy], timeout: 300, what: "Packing the debug symbols")
        return (ipaCopy, symbolsCopy)
    }

    func withKeychain<T: Sendable>(_ folder: String, _ body: @Sendable (SigningKeychain, SigningIdentity) async throws -> T) async throws -> T {
        try await SigningKeychain.with(
            folder: folder, certificate: secrets.certificate, password: secrets.certificatePassword,
            run: { try await Shell.run($0, $1, timeout: 30, stdin: $2) }, body
        )
    }

    // MARK: Build

    /// An unsigned archive from a build folder of its own. Not the checkout's or the shared
    /// cache's: those are filled by every branch's builds.
    func archive(in folder: String, log: URL) async throws -> String {
        var options = XcodeBuild.Options(directory: request.directory, project: request.project, scheme: request.scheme)
        options.configuration = request.configuration
        options.log = log
        let (container, scheme) = try await XcodeBuild.resolveScheme(options)
        guard !container.isPackage else { throw ToolError("This is a Swift package. Pass --project with the app's project or workspace.") }
        let common = container.flags + [
            "-scheme", scheme, "-configuration", request.configuration, "-destination", "generic/platform=iOS",
            "-derivedDataPath", folder + "/DerivedData", "-skipPackagePluginValidation", "-skipMacroValidation",
        ] + request.archiveSettings
        let settings = try await Shell.check("/usr/bin/xcrun", ["xcodebuild", "-showBuildSettings", "-json"] + common, cwd: request.directory, timeout: 600, what: "xcodebuild -showBuildSettings")
        let entitled = try TestFlightRequest.targetsWithEntitlements(buildSettings: Data(settings.stdout.utf8))
        guard entitled.isEmpty else {
            throw ToolError("\(entitled.joined(separator: ", ")) has an entitlements file (CODE_SIGN_ENTITLEMENTS). minirun can't sign an app with entitlements for TestFlight yet: they'd be missing from it.")
        }

        output("Archiving \(scheme) (\(request.configuration)). This takes a few minutes…")
        let path = folder + "/App.xcarchive"
        let result = try await xcodebuild(common + ["-archivePath", path, "archive"], timeout: 3600, log: log)
        guard result.succeeded else { throw ToolError(XcodeBuild.failureReport("Archiving \(scheme)", result: result)) }
        output("Archived in \(Int(result.duration))s.")
        return path
    }

    private func export(_ archive: String, identity: SigningIdentity, profile: ProvisioningProfile, in folder: String, log: URL) async throws -> String {
        let options = folder + "/ExportOptions.plist", out = folder + "/Export"
        try request.exportOptions(identity: identity.hash, profile: profile).write(to: URL(fileURLWithPath: options))
        let installed = try Self.install(secrets.profile, uuid: profile.uuid)
        defer { installed?.remove() }
        // Xcode stages the signed app in its temporary folder. In here it's deleted with the rest.
        let temporary = folder + "/tmp"
        try FileManager.default.createDirectory(atPath: temporary, withIntermediateDirectories: true)
        // Never -allowProvisioningUpdates: without it xcodebuild has no business with Apple's servers.
        let result = try await xcodebuild(["-exportArchive", "-archivePath", archive, "-exportPath", out, "-exportOptionsPlist", options], timeout: 900, log: log, environment: ["TMPDIR": temporary + "/"])
        guard result.succeeded else { throw ToolError(XcodeBuild.failureReport("Signing the app", result: result)) }
        let found = try FileManager.default.contentsOfDirectory(atPath: out).filter { $0.hasSuffix(".ipa") }
        guard found.count == 1 else { throw ToolError("Stopped: the export made \(found.count) .ipa files instead of one.") }
        return out + "/" + found[0]
    }

    private func xcodebuild(_ arguments: [String], timeout: TimeInterval, log: URL, environment: [String: String]? = nil) async throws -> ShellResult {
        let result = try await Shell.run("/usr/bin/xcrun", ["xcodebuild"] + arguments, cwd: request.directory, environment: environment, timeout: timeout, stallTimeout: 600, logURL: log)
        try Task.checkCancellation()
        return result
    }

    /// The profile where Xcode looks for it, if minirun put it there. A marker next to it says so:
    /// a run that was killed leaves both, and the next one knows it may delete them.
    struct InstalledProfile {
        let path: String
        var marker: String { path + ".from-minirun" }

        func remove() {
            for file in [path, marker] { try? FileManager.default.removeItem(atPath: file) }
        }
    }

    static func install(
        _ profile: Data, uuid: String, folder: String = MiniRunConfig.home + "/Library/Developer/Xcode/UserData/Provisioning Profiles"
    ) throws -> InstalledProfile? {
        let installed = InstalledProfile(path: "\(folder)/\(uuid).mobileprovision")
        let fm = FileManager.default
        if fm.fileExists(atPath: installed.path), !fm.fileExists(atPath: installed.marker) { return nil }
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: installed.marker))
        try profile.write(to: URL(fileURLWithPath: installed.path))
        return installed
    }

    // MARK: Checks

    /// Opens the .ipa and checks what's in it against what was asked for.
    func inspect(_ ipa: String, identity: SigningIdentity, profile: ProvisioningProfile, in folder: String) async throws -> SignedApp {
        let fm = FileManager.default
        let opened = folder + "/Opened"
        try await Shell.check("/usr/bin/ditto", ["-x", "-k", ipa, opened], timeout: 300, what: "Opening the .ipa")
        let apps = try fm.contentsOfDirectory(atPath: opened + "/Payload").filter { $0.hasSuffix(".app") }
        guard apps.count == 1 else { throw ToolError("Stopped: the .ipa holds \(apps.count) apps instead of one.") }
        let app = opened + "/Payload/" + apps[0]
        for part in ["PlugIns", "Extensions", "Watch", "AppClips"] where fm.fileExists(atPath: app + "/" + part) {
            throw ToolError("Stopped: the app has a \(part) folder. minirun can't check apps with extensions, App Clips or watch apps yet.")
        }

        // codesign checks every file against the signature, and that Apple issued the certificate to this team.
        let requirement = SignedApp.requirement(team: request.team)
        for code in [app] + Self.frameworks(in: app) {
            let verified = try await Shell.run("/usr/bin/codesign", ["--verify", "--strict", "--deep", "-R", requirement, code])
            guard verified.succeeded else {
                throw ToolError("Stopped: codesign says \((code as NSString).lastPathComponent) isn't properly signed by team \(request.team). Nothing was sent.\n\(verified.tail(1000))")
            }
        }
        let details = try await Shell.check("/usr/bin/codesign", ["-dvv", app], what: "Reading the app's signature")
        let entitlements = try await Shell.check("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", app], what: "Reading the app's entitlements")
        try await Shell.check("/usr/bin/codesign", ["-d", "--extract-certificates=\(folder)/signer", app], what: "Reading the app's certificate")
        let signed = try SignedApp(
            infoPlist: Data(contentsOf: URL(fileURLWithPath: app + "/Info.plist")), codesign: details.stderr,
            entitlements: Data(entitlements.stdout.utf8), certificate: Data(contentsOf: URL(fileURLWithPath: folder + "/signer0"))
        )
        let embedded = try await decodeProfile(Data(contentsOf: URL(fileURLWithPath: app + "/embedded.mobileprovision")))
        try signed.check(request, identity: identity, profile: profile, embedded: embedded)
        return signed
    }

    private static func frameworks(in app: String) -> [String] {
        let folder = app + "/Frameworks"
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted().map { folder + "/" + $0 }
    }

    func decodeProfile(_ data: Data) async throws -> ProvisioningProfile {
        let decoded = try await Shell.run("/usr/bin/security", ["cms", "-D"], timeout: 30, stdin: data)
        guard decoded.succeeded else { throw ToolError("MINIRUN_TF_PROFILE isn't a provisioning profile. Download the App Store profile (.mobileprovision) again.") }
        return try ProvisioningProfile(plist: Data(decoded.stdout.utf8))
    }

    static func subject(of certificate: Data) throws -> CertificateSubject {
        guard let parsed = SecCertificateCreateWithData(nil, certificate as CFData),
              let values = SecCertificateCopyValues(parsed, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [String: Any],
              let subject = values[kSecOIDX509V1SubjectName as String] as? [String: Any],
              let parts = subject[kSecPropertyKeyValue as String] as? [[String: Any]] else {
            throw ToolError("Couldn't read who the certificate belongs to.")
        }
        func all(_ oid: CFString) -> [String] {
            parts.filter { $0[kSecPropertyKeyLabel as String] as? String == oid as String }.compactMap { $0[kSecPropertyKeyValue as String] as? String }
        }
        return CertificateSubject(commonName: all(kSecOIDCommonName).first ?? "", organizationalUnits: all(kSecOIDOrganizationalUnitName))
    }

    // MARK: Files

    /// Only this user can look inside. In the runner's temporary folder when there is one, which
    /// GitHub's runner empties before the next job if this process is killed.
    private static func makeWorkFolder() throws -> String {
        let root = ProcessInfo.processInfo.environment["RUNNER_TEMP"].flatMap { $0.isEmpty ? nil : $0 } ?? NSTemporaryDirectory()
        let folder = URL(fileURLWithPath: root).appendingPathComponent("minirun-testflight-" + UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return folder
    }

    private static func newLog(_ step: String) -> URL {
        let folder = URL(fileURLWithPath: LaunchAgent.logPath).deletingLastPathComponent().appendingPathComponent("jobs")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        return folder.appendingPathComponent("\(stamp)-testflight-\(step).log")
    }
}

/// One TestFlight run at a time on this Mac, whichever repository it's for: they'd change the same
/// keychain search list and profiles folder. The system lets go of the lock if the process dies.
struct OneAtATime {
    private let descriptor: Int32

    static func take(
        _ path: String = MiniRunConfig.configURL.deletingLastPathComponent().appendingPathComponent("testflight.lock").path,
        poll: TimeInterval = 5, waiting: () -> Void = {}
    ) async throws -> OneAtATime {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let descriptor = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw ToolError("Couldn't open \(path).") }
        var said = false
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if !said { waiting() }
            said = true
            do { try await Task.sleep(nanoseconds: UInt64(poll * 1_000_000_000)) } catch {
                close(descriptor)
                throw error
            }
        }
        return OneAtATime(descriptor: descriptor)
    }

    func release() { close(descriptor) }
}
