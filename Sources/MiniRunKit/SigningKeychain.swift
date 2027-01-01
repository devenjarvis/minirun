import Foundation

/// A keychain that exists for one signing and holds one certificate.
///
/// Signing with the login keychain is the usual way for this to hang: a runner has a login session
/// of its own, where that keychain may be locked, and macOS then waits for a click on a screen
/// nobody is looking at. This one is unlocked and allows codesign from the start. It also leaves
/// nothing behind that a later build, or another session on the Mac, could sign with.
public struct SigningKeychain: Sendable {
    /// Runs a program with this on stdin.
    public typealias Run = @Sendable (_ program: String, _ arguments: [String], _ stdin: Data?) async throws -> ShellResult

    public static let filePrefix = "minirun-testflight-"
    public let path: String
    let run: Run

    static let security = "/usr/bin/security"

    /// Makes the keychain in `folder`, puts the certificate in it, and runs `body` with its identity.
    /// Afterwards it's gone, whatever happened, also when the run was cancelled.
    public static func with<T: Sendable>(
        folder: String, certificate: Data, password: String, run: @escaping Run,
        _ body: @Sendable (SigningKeychain, SigningIdentity) async throws -> T
    ) async throws -> T {
        let name = filePrefix + UUID().uuidString
        let keychain = SigningKeychain(path: "\(folder)/\(name).keychain-db", run: run)
        let p12 = "\(folder)/\(name).p12"
        let result: Result<T, Error>
        do {
            let identity = try await keychain.fill(p12: p12, certificate: certificate, password: password)
            result = .success(try await body(keychain, identity))
        } catch {
            result = .failure(error)
        }
        // Not in this task: if it was cancelled, `Shell.run` would stop these too.
        await Task.detached {
            try? FileManager.default.removeItem(atPath: p12)
            try? await keychain.setSearched(false)
            _ = try? await run(security, ["delete-keychain", keychain.path], nil)
            try? FileManager.default.removeItem(atPath: keychain.path)
        }.value
        return try result.get()
    }

    private func fill(p12: String, certificate: Data, password: String) async throws -> SigningIdentity {
        let own = UUID().uuidString
        try await command("create-keychain -p \"\(own)\" \"\(path)\"", "Couldn't make a temporary keychain")
        // Locks by itself if the cleanup never gets to run.
        try await command("set-keychain-settings -lut 3600 \"\(path)\"", "Couldn't set up the temporary keychain")
        try await command("unlock-keychain -p \"\(own)\" \"\(path)\"", "Couldn't unlock the temporary keychain")
        guard FileManager.default.createFile(atPath: p12, contents: certificate, attributes: [.posixPermissions: 0o600]) else {
            throw ToolError("Couldn't write to \((p12 as NSString).deletingLastPathComponent).")
        }
        try await command(
            "import \"\(p12)\" -k \"\(path)\" -f pkcs12 -P \"\(password)\" -T /usr/bin/codesign",
            "Couldn't open the .p12. Check that MINIRUN_TF_CERTIFICATE_PASSWORD is its password"
        )
        try? FileManager.default.removeItem(atPath: p12)
        // Without this macOS asks, in a window, whether codesign may use the key.
        try await command("set-key-partition-list -S \"apple-tool:,apple:,codesign:\" -s -k \"\(own)\" \"\(path)\"", "Couldn't allow codesign to use the key")
        let identities = try await run(Self.security, ["find-identity", "-v", "-p", "codesigning", path], nil)
        let certificates = try await run(Self.security, ["find-certificate", "-a", "-Z", "-p", path], nil)
        return try SigningIdentity(identities: identities.stdout, certificates: certificates.stdout)
    }

    /// Runs one `security` command read from stdin, so the passwords aren't in the process list.
    /// One at a time, because `security -i` only says how its last command went.
    private func command(_ line: String, _ what: String) async throws {
        let result = try await run(Self.security, ["-i"], Data((line + "\n").utf8))
        guard result.succeeded else {
            // Not its output: it can repeat the command.
            throw ToolError("\(what) (security \(result.timedOut ? "took too long" : "exited with \(result.exitCode)")).")
        }
    }

    /// Adds the keychain to the ones Xcode looks in, or takes it out. Xcode has no option for
    /// where to look. The others stay as they are at that moment, and keychains an interrupted run
    /// left in the list go.
    public func setSearched(_ searched: Bool) async throws {
        let listed = try await run(Self.security, ["list-keychains", "-d", "user"], nil)
        guard listed.succeeded else { throw ToolError("Couldn't read the keychain search list.") }
        let current = Self.paths(listed.stdout)
        // Setting an empty list would take the login keychain away from every app.
        guard !current.isEmpty else { throw ToolError("The keychain search list came back empty, so it wasn't changed.") }
        let list = Self.searchList(current, adding: searched ? path : nil, removing: path) { FileManager.default.fileExists(atPath: $0) }
        guard list != current, !list.isEmpty else { return }
        let set = try await run(Self.security, ["list-keychains", "-d", "user", "-s"] + list, nil)
        guard set.succeeded else { throw ToolError("Couldn't change the keychain search list.") }
    }

    static func paths(_ output: String) -> [String] {
        output.split(separator: "\n").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"")) }.filter { !$0.isEmpty }
    }

    static func searchList(_ current: [String], adding: String?, removing: String, exists: (String) -> Bool) -> [String] {
        let kept = current.filter { path in
            // By name, which is unique: macOS may list /private/var/… for a keychain made in /var/….
            let name = (path as NSString).lastPathComponent
            guard name != (removing as NSString).lastPathComponent else { return false }
            return !name.hasPrefix(filePrefix) || exists(path)
        }
        // First: if the login keychain holds the same certificate, codesign would use that one and
        // wait for a password.
        return (adding.map { [$0] } ?? []) + kept
    }
}
