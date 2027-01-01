import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `minirun ci testflight`: archives an iOS app, signs it for the App Store, checks the result and,
/// only with `--upload`, sends it to TestFlight.
///
/// It isn't an MCP tool, and `minirun serve` can't be asked to run it: it runs in the GitHub job's
/// own process, so its secrets never reach the daemon, its job history or a tool result.
///
/// What it's built around is that the person running it may be able to sign in to more than one
/// Apple team, and only the one named may ever be used. So the team comes from outside every time,
/// has to be on this Mac's own list (`releaseTeams`), and has to be the one in the certificate, the
/// profile and the finished app. Signing is manual, and an account signed in to Xcode is never used.
/// The App Store Connect key has to see the one app asked for before it's used to send anything.
public struct TestFlightRequest: Equatable, Sendable {
    public var team: String
    public var bundleID: String
    public var build: String
    public var scheme: String?
    public var project: String?
    public var configuration = "Release"
    /// Replaces MARKETING_VERSION, when given.
    public var version: String?
    /// The commit the checkout has to be at, when given.
    public var commit: String?
    /// Whether the build can only ever go to internal testers. There's no default: a build sent
    /// with it can't be promoted to outside testers or the App Store later, and one without it can.
    public var internalOnly: Bool
    /// Where to leave the signed .ipa and its debug symbols.
    public var keep: String?
    /// The checkout to build.
    public var directory: String
    /// The app and key to ask App Store Connect about, and to upload with.
    public var store: Store?
    /// Practice unless this is set.
    public var upload = false

    public struct Store: Equatable, Sendable {
        /// The app's Apple ID, a number.
        public var appID: String
        public var issuerID: String
        public var keyID: String
    }

    public static let usage = """
    Usage: minirun ci testflight --team ID --bundle-id ID --build-number N [options]

    Archives the app in this folder, signs it for the App Store, and checks that the signature,
    profile, team, bundle ID and build number are the ones asked for. Without --upload that's all:
    a practice run, which sends nothing. With it, the app then goes to TestFlight. Internal groups
    with automatic distribution get it from there. This command never adds a build to a group, and
    never submits one to Apple for review.

    It runs here and not in `minirun serve`, and Claude has no tool for it. The team has to be on
    this Mac's list first: minirun setup --release-team ID

    Options:
      --team ID                the Apple team to sign with (10 letters and digits)
      --bundle-id ID           the app's bundle ID
      --build-number N         e.g. 12 or 12.1; replaces CURRENT_PROJECT_VERSION
      --internal-only true|false   true: only internal testers can ever get this build. false: you
                               can promote this same build to outside testers in App Store Connect
      --version N.N.N          replaces MARKETING_VERSION
      --commit SHA             stop unless the checkout is at this commit, with nothing changed
      --keep PATH              leave the signed .ipa and its dSYMs in this folder; else they're deleted
      --scheme NAME            --project PATH       --configuration NAME (default Release)
      --upload                 send it to TestFlight; needs the three below and the key
      --app-id N               the app's Apple ID, a number (App Store Connect > App Information)
      --issuer-id UUID         --key-id ID          the App Store Connect team key's two IDs
                               Without --upload, these only look up the app and its build numbers
      --directory PATH         the checkout (default: GITHUB_WORKSPACE, else the current folder)

    Secrets, as environment variables:
      MINIRUN_TF_CERTIFICATE            the Apple Distribution certificate and its key, a .p12 in base64
      MINIRUN_TF_CERTIFICATE_PASSWORD   the .p12's password
      MINIRUN_TF_PROFILE                the App Store provisioning profile, in base64
      MINIRUN_TF_KEY                    the App Store Connect key, the text of the .p8 file
    """

    /// Reads the options after `minirun ci testflight`.
    public static func parse(_ argv: [String], environment: [String: String], currentDirectory: String) throws -> TestFlightRequest {
        var values: [String: String] = [:]
        let known: Set<String> = ["--team", "--bundle-id", "--build-number", "--scheme", "--project", "--configuration", "--directory", "--internal-only", "--version", "--commit", "--keep", "--app-id", "--issuer-id", "--key-id"]
        var index = 0, upload = false
        while index < argv.count {
            let flag = argv[index]
            if flag == "-h" || flag == "--help" { throw ToolError(usage) }
            if flag == "--upload" {
                upload = true
                index += 1
                continue
            }
            guard known.contains(flag) else { throw ToolError("Unknown option \(flag).\n\n\(usage)") }
            guard index + 1 < argv.count else { throw ToolError("\(flag) needs a value.") }
            // Twice could mean two different teams. Never pick one.
            guard values[flag] == nil else { throw ToolError("\(flag) was given twice.") }
            values[flag] = argv[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            index += 2
        }
        func required(_ flag: String) throws -> String {
            guard let value = values[flag], !value.isEmpty else { throw ToolError("Pass \(flag). It's never guessed.\n\n\(usage)") }
            return value
        }
        func optional(_ flag: String) -> String? { values[flag].flatMap { $0.isEmpty ? nil : $0 } }

        let team = try required("--team"), bundleID = try required("--bundle-id"), build = try required("--build-number")
        guard isTeamID(team) else { throw ToolError("--team must be an Apple team ID: 10 capital letters and digits.") }
        guard isBundleID(bundleID) else { throw ToolError("--bundle-id must be one app's bundle ID, like com.example.app.") }
        guard isBuildNumber(build) else { throw ToolError("--build-number must be one to three whole numbers with dots, like 12 or 12.1.") }
        let internalOnly: Bool
        switch try required("--internal-only") {
        case "true": internalOnly = true
        case "false": internalOnly = false
        default: throw ToolError("--internal-only must be true or false.")
        }
        let version = optional("--version"), commit = optional("--commit")
        guard version.map(isBuildNumber) ?? true else { throw ToolError("--version must be one to three whole numbers with dots, like 1.2.0.") }
        guard commit.map({ $0.count == 40 && CIRun.isCommit($0) }) ?? true else { throw ToolError("--commit must be a whole commit SHA (40 hex digits).") }
        var store: Store?
        if upload || ["--app-id", "--issuer-id", "--key-id"].contains(where: { optional($0) != nil }) {
            store = Store(appID: try required("--app-id"), issuerID: try required("--issuer-id"), keyID: try required("--key-id"))
            try AppStoreConnect.checkAppID(store!.appID)
        }
        return TestFlightRequest(
            team: team, bundleID: bundleID, build: build, scheme: optional("--scheme"), project: optional("--project"),
            configuration: optional("--configuration") ?? "Release", version: version, commit: commit?.lowercased(),
            internalOnly: internalOnly, keep: optional("--keep"),
            directory: optional("--directory") ?? environment["GITHUB_WORKSPACE"].flatMap { $0.isEmpty ? nil : $0 } ?? currentDirectory,
            store: store, upload: upload
        )
    }

    /// Refuses a team that isn't on this Mac's list, so a wrong ID in a workflow goes nowhere.
    public func checkAllowed(teams: [String]) throws {
        guard teams.contains(team) else {
            throw ToolError("This Mac may not sign for team \(team). If it's the right team, run this on the Mac, as the runner's user: minirun setup --release-team \(team)")
        }
    }

    public static func isTeamID(_ text: String) -> Bool {
        text.count == 10 && text.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    static func isBundleID(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { part in
            !part.isEmpty && part.unicodeScalars.allSatisfy { $0 == "-" || ($0.isASCII && ($0.properties.isAlphabetic || $0.properties.numericType != nil)) }
        }
    }

    /// Apple compares them as numbers, so 012 would be 12 again.
    static func isBuildNumber(_ text: String) -> Bool {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        return (1...3).contains(parts.count) && text != "0" && parts.allSatisfy { part in
            (1...9).contains(part.count) && part.unicodeScalars.allSatisfy { ("0"..."9").contains($0) } && (part == "0" || part.first != "0")
        }
    }

    // MARK: xcodebuild

    /// Build settings for the archive. Unsigned: it runs the project's own scripts, and nothing it
    /// says about signing counts. The export signs it.
    public var archiveSettings: [String] { ["CODE_SIGNING_ALLOWED=NO", "CURRENT_PROJECT_VERSION=\(build)"] + (version.map { ["MARKETING_VERSION=\($0)"] } ?? []) }

    /// The `-exportOptionsPlist`. Everything that Xcode would otherwise choose is named.
    public func exportOptions(identity: String, profile: ProvisioningProfile) throws -> Data {
        let options: [String: Any] = [
            "method": "app-store-connect",
            // "upload" would sign and send in one go, with no chance to look at it in between.
            "destination": "export",
            "signingStyle": "manual",
            "teamID": team,
            "signingCertificate": identity,
            "provisioningProfiles": [bundleID: profile.uuid],
            // Or Xcode picks the build number itself.
            "manageAppVersionAndBuildNumber": false,
            "testFlightInternalTestingOnly": internalOnly,
            "uploadSymbols": true,
        ]
        return try PropertyListSerialization.data(fromPropertyList: options, format: .xml, options: 0)
    }

    /// Targets with an entitlements file, from `xcodebuild -showBuildSettings -json`. An unsigned
    /// archive loses what's in it, and the export signs without it: the app would just lack
    /// iCloud or push, and nothing would say so.
    public static func targetsWithEntitlements(buildSettings json: Data) throws -> [String] {
        guard let entries = try JSONValue.parse(json).arrayValue else { throw ToolError("Couldn't read the project's build settings.") }
        return entries.compactMap { entry in
            guard let file = entry["buildSettings"]?["CODE_SIGN_ENTITLEMENTS"]?.stringValue, !file.isEmpty else { return nil }
            return entry["target"]?.stringValue ?? "?"
        }
    }
}

/// What a run found out, for the workflow's later steps (`GITHUB_OUTPUT`). None of it is secret.
public struct TestFlightOutputs: Equatable, Sendable {
    public var values: [(name: String, value: String)] = []
    public init() {}

    public mutating func set(_ name: String, _ value: String?) {
        values.removeAll { $0.name == name }
        // One line each, or a value could add an output of its own.
        if let value, !value.contains(where: \.isNewline) { values.append((name, value)) }
    }

    public var text: String { values.map { "\($0.name)=\($0.value)\n" }.joined() }

    public static func == (one: Self, other: Self) -> Bool { one.text == other.text }

    /// Adds them to the file at `path`, as GitHub asks.
    public func write(to path: String) {
        guard let handle = FileHandle(forWritingAtPath: path) else { return }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(text.utf8))
        try? handle.close()
    }
}

/// The secrets a run needs. They print as nothing, so one can't end up in a log by accident.
public struct TestFlightSecrets: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let certificate: Data
    public let certificatePassword: String
    public let profile: Data
    /// The .p8's text, when there is one.
    public let key: String?

    public static let prefix = "MINIRUN_TF_"
    public var description: String { "TestFlightSecrets(hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }

    /// Errors name the variable, and never what was in it.
    public init(environment: [String: String]) throws {
        func text(_ name: String) throws -> String {
            guard let value = environment[Self.prefix + name], !value.isEmpty else {
                throw ToolError("\(Self.prefix)\(name) is missing. Add it to the repository's Actions secrets and pass it to this step.")
            }
            return value
        }
        func base64(_ name: String) throws -> Data {
            guard let data = Data(base64Encoded: try text(name).filter { !$0.isWhitespace }), !data.isEmpty else {
                throw ToolError("\(Self.prefix)\(name) isn't base64. Make it with: base64 -i FILE | pbcopy")
            }
            return data
        }
        certificate = try base64("CERTIFICATE")
        profile = try base64("PROFILE")
        certificatePassword = try text("CERTIFICATE_PASSWORD")
        key = environment[Self.prefix + "KEY"].flatMap { $0.isEmpty ? nil : $0 }
        // It's passed inside double quotes to `security -i`.
        guard certificatePassword.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 && $0 != "\"" && $0 != "\\" }) else {
            throw ToolError("\(Self.prefix)CERTIFICATE_PASSWORD can't have a double quote, a backslash or a line break in it. Export the .p12 again with another password.")
        }
    }

    public func storeKey(_ store: TestFlightRequest.Store) throws -> AppStoreConnectKey {
        guard let key else { throw ToolError("\(Self.prefix)KEY is missing. It's the text of the App Store Connect key's .p8 file, in the repository's Actions secrets.") }
        return try AppStoreConnectKey(keyID: store.keyID, issuerID: store.issuerID, pem: key)
    }

    /// Whether an environment variable holds one of them. `Shell.run` never passes those on.
    public static func isSecret(_ name: String) -> Bool { name.hasPrefix(prefix) }

    /// Takes them out of this process's environment too, for anything not started by `Shell.run`.
    public static func removeFromEnvironment(_ environment: [String: String]) {
        for name in environment.keys where isSecret(name) { unsetenv(name) }
    }
}
