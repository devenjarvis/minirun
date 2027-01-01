import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Uploads one finished .ipa to App Store Connect with Xcode's altool.
///
/// This is the one step that writes to a team, so it runs only after
/// `AppStoreConnect.confirmApp`, tells altool exactly which app, version and build it expects, and
/// never tries twice: an upload that looked like it failed may still have gone through.
public enum TestFlightUpload {
    /// Runs a program and gives back what it printed. `Shell.run`, unless a test swaps it.
    public typealias Run = @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async throws -> ShellResult

    public static let defaultRun: Run = { executable, arguments, timeout in
        try await Shell.run(executable, arguments, timeout: timeout)
    }

    /// What's in the .ipa, as checked before uploading.
    public struct App: Equatable, Sendable {
        /// The app's Apple ID, a number.
        public var appID: String
        public var bundleID: String
        public var version: String
        public var build: String
        public var platform: AppStoreConnect.Platform

        public init(appID: String, bundleID: String, version: String, build: String, platform: AppStoreConnect.Platform = .ios) {
            self.appID = appID
            self.bundleID = bundleID
            self.version = version
            self.build = build
            self.platform = platform
        }
    }

    /// The arguments for `xcrun`. The private key goes by path, never by value: any program on
    /// the Mac can read another's arguments.
    ///
    /// From Xcode 27.3's `altool --help` and `man altool`. Naming the app, version and build lets
    /// altool refuse a mismatch too. No --wait: `AppStoreConnect.waitForProcessing` says more.
    public static func arguments(ipa: String, app: App, keyID: String, issuerID: String, keyPath: String) -> [String] {
        [
            "altool", "--upload-package", ipa,
            "--platform", app.platform.altoolName,
            "--apple-id", app.appID,
            "--bundle-id", app.bundleID,
            "--bundle-version", app.build,
            "--bundle-short-version-string", app.version,
            "--api-key", keyID,
            "--api-issuer", issuerID,
            "--p8-file-path", keyPath,
        ]
    }

    /// Uploads `ipa` (an absolute path), once. The key is on disk only while altool runs, in a
    /// folder only this user can open.
    public static func send(
        ipa: String, app: App, key: AppStoreConnectKey, timeout: TimeInterval = 3600,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        log: @Sendable (String) -> Void = { _ in }, run: Run = defaultRun
    ) async throws {
        try AppStoreConnect.checkAppID(app.appID)
        try AppStoreConnect.checkBundleID(app.bundleID)
        try AppStoreConnect.checkVersion(app.version)
        try AppStoreConnect.checkBuild(app.build)
        var isFolder: ObjCBool = false
        guard ipa.hasPrefix("/"), ipa.hasSuffix(".ipa"), FileManager.default.fileExists(atPath: ipa, isDirectory: &isFolder), !isFolder.boolValue else {
            throw ToolError("There's no .ipa at \(ipa). Nothing was uploaded.")
        }

        let folder = temporaryDirectory.appendingPathComponent("minirun-upload-\(UUID().uuidString)").path
        // Made before the `defer`, so a folder that was already there is never removed.
        guard mkdir(folder, 0o700) == 0 else {
            throw ToolError("Couldn't make a private folder for the App Store Connect key in \(temporaryDirectory.path). Nothing was uploaded.")
        }
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let keyPath = folder + "/AuthKey_\(key.keyID).p8"
        do {
            try writePrivately(key.pem, to: keyPath)
        } catch {
            throw ToolError("Couldn't write the App Store Connect key for altool. Is the disk full? Nothing was uploaded.")
        }
        // The last moment when stopping is sure to leave nothing behind at Apple.
        try Task.checkCancellation()

        let unsure = "The upload may still have gone through, and minirun never tries one twice. Look under Build Uploads in the app's TestFlight tab in App Store Connect before you run this again."
        let result: ShellResult
        do {
            result = try await run("xcrun", arguments(ipa: ipa, app: app, keyID: key.keyID, issuerID: key.issuerID, keyPath: keyPath), timeout)
        } catch {
            if Task.isCancelled || error is CancellationError { throw ToolError("The upload was cancelled. \(unsure)") }
            throw ToolError("Couldn't run altool: \(short(error.localizedDescription, key: key)) \(unsure)")
        }
        // Redacted whole, before any cutting: half a key line wouldn't be recognized.
        let output = redact([result.stdout, result.stderr].filter { !$0.isEmpty }.joined(separator: "\n"), key: key)
        for line in output.split(whereSeparator: \.isNewline) { log(String(line)) }
        if result.succeeded, !saysFailed(output) { return }
        if Task.isCancelled { throw ToolError("The upload was cancelled. \(unsure)") }
        if result.timedOut { throw ToolError("altool didn't finish in \(Int(timeout)) seconds and was stopped. \(unsure)") }
        let said = short(output, key: key)
        throw ToolError("altool \(result.succeeded ? "reported an error" : "failed (exit status \(result.exitCode))")\(said.isEmpty ? "." : ": \(said)")\n\(unsure)")
    }

    /// Whether altool's output says it failed. Some versions exit with 0 all the same.
    static func saysFailed(_ output: String) -> Bool {
        guard !output.uppercased().contains("UPLOAD SUCCEEDED") else { return false }
        return output.split(whereSeparator: \.isNewline).contains { $0.range(of: #"(^|\s|\*)ERROR:"#, options: .regularExpression) != nil }
    }

    /// `text` without the private key (whole, or any one of its lines) and without anything that
    /// looks like a signed token. Use it on everything from altool or Apple before it's logged.
    public static func redact(_ text: String, key: AppStoreConnectKey? = nil) -> String {
        var text = text
        let patterns = [
            #"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|\z)"#,
            // A JWT's header is JSON, so it always starts with {" in base64: eyJ.
            #"eyJ[A-Za-z0-9_-]{8,}(\.[A-Za-z0-9_-]*){0,2}"#,
        ]
        for pattern in patterns {
            text = text.replacingOccurrences(of: pattern, with: "[hidden]", options: .regularExpression)
        }
        guard let key else { return text }
        let lines = key.pem.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("-----") }
        // The joined body first: its last, short line would otherwise be looked for on its own.
        for secret in [lines.joined()] + lines.sorted(by: { $0.count > $1.count }) where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "[hidden]")
        }
        return text
    }

    /// The end of some output, where altool puts its errors, with secrets taken out first.
    private static func short(_ text: String, key: AppStoreConnectKey) -> String {
        Shell.tail(redact(text, key: key).trimmingCharacters(in: .whitespacesAndNewlines), limit: 1500)
    }

    /// Creates the file readable by this user alone from the start, and only if it isn't there.
    private static func writePrivately(_ text: String, to path: String) throws {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }
}
