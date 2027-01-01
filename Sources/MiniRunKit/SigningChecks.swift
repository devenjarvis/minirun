import Foundation

/// A provisioning profile's contents, from the plist inside it (`security cms -D`).
public struct ProvisioningProfile: Equatable, Sendable {
    public var name: String
    public var uuid: String
    public var teams: [String]
    /// "TEAM.com.example.app"
    public var applicationIdentifier: String
    public var entitlementTeam: String?
    public var expires: Date
    /// The certificates it allows, DER.
    public var certificates: [Data]
    public var platforms: [String]
    public var debuggable: Bool
    /// Lists devices, or allows all of them: for development, ad hoc or in-house apps.
    public var namesDevices: Bool

    public init(plist data: Data) throws {
        guard let root = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any],
              let name = root["Name"] as? String, let uuid = root["UUID"] as? String,
              // It becomes a file name.
              UUID(uuidString: uuid) != nil,
              let teams = root["TeamIdentifier"] as? [String], let expires = root["ExpirationDate"] as? Date,
              let certificates = root["DeveloperCertificates"] as? [Data],
              let entitlements = root["Entitlements"] as? [String: Any],
              let identifier = entitlements["application-identifier"] as? String else {
            throw ToolError("That isn't an iOS provisioning profile. Download the App Store profile (.mobileprovision) again.")
        }
        self.name = name
        self.uuid = uuid
        self.teams = teams
        self.expires = expires
        self.certificates = certificates
        applicationIdentifier = identifier
        entitlementTeam = entitlements["com.apple.developer.team-identifier"] as? String
        platforms = root["Platform"] as? [String] ?? []
        debuggable = entitlements["get-task-allow"] as? Bool ?? false
        namesDevices = root["ProvisionedDevices"] != nil || root["ProvisionsAllDevices"] as? Bool == true
    }

    public func check(team: String, bundleID: String, now: Date = Date()) throws {
        guard teams == [team], entitlementTeam == nil || entitlementTeam == team else {
            throw ToolError("Stopped: the provisioning profile belongs to another team, not \(team). Nothing was signed.")
        }
        guard applicationIdentifier == "\(team).\(bundleID)" else {
            throw ToolError("Stopped: the provisioning profile isn't for \(bundleID) in team \(team). It needs to name exactly that app, with no wildcard.")
        }
        guard !debuggable, !namesDevices else {
            throw ToolError("Stopped: the provisioning profile isn't an App Store one. Make it under Distribution → App Store Connect.")
        }
        guard platforms.isEmpty || platforms.contains("iOS") else { throw ToolError("Stopped: the provisioning profile isn't for iOS.") }
        guard expires > now else { throw ToolError("Stopped: the provisioning profile has expired. Make a new one and replace the secret.") }
    }
}

/// Who a certificate says it's for.
public struct CertificateSubject: Equatable, Sendable {
    public var commonName: String
    /// Apple puts the team ID here.
    public var organizationalUnits: [String]

    public init(commonName: String, organizationalUnits: [String]) {
        self.commonName = commonName
        self.organizationalUnits = organizationalUnits
    }

    public func check(team: String) throws {
        guard organizationalUnits == [team] else {
            throw ToolError("Stopped: the certificate belongs to another team, not \(team). Nothing was signed.")
        }
        guard commonName.hasPrefix("Apple Distribution: ") || commonName.hasPrefix("iPhone Distribution: ") else {
            throw ToolError("Stopped: the certificate isn't an Apple Distribution one, which the App Store needs.")
        }
    }
}

/// The identity in the temporary keychain.
public struct SigningIdentity: Equatable, Sendable {
    /// SHA-1 of the certificate, which names it to Xcode and codesign.
    public var hash: String
    public var certificate: Data

    public init(hash: String, certificate: Data) {
        self.hash = hash
        self.certificate = certificate
    }

    /// The one usable identity, from `security find-identity -v` and `find-certificate -a -Z -p`.
    public init(identities: String, certificates: String) throws {
        // `  1) 0123…ABCD "Apple Distribution: Name (TEAM)"`
        let hashes = Set(identities.split(separator: "\n").compactMap { line -> String? in
            let words = line.split(separator: " ")
            guard words.count >= 3, words[0].hasSuffix(")"), words[1].count == 40, words[1].allSatisfy(\.isHexDigit) else { return nil }
            return words[1].uppercased()
        })
        guard let hash = hashes.first else {
            throw ToolError("The .p12 has no certificate this Mac can sign with. It needs the private key too, and Apple's intermediate certificate (WWDR) has to be in the .p12 or on the Mac. An expired or revoked certificate doesn't count.")
        }
        guard hashes.count == 1 else { throw ToolError("The .p12 has more than one certificate with a key. Export only the Apple Distribution one.") }
        var current: String?, body: String?, found: Data?
        for line in certificates.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("SHA-1 hash: ") {
                current = String(line.dropFirst("SHA-1 hash: ".count)).uppercased()
            } else if line == "-----BEGIN CERTIFICATE-----" {
                body = ""
            } else if line == "-----END CERTIFICATE-----" {
                if current == hash, let body { found = Data(base64Encoded: body) }
                body = nil
            } else if body != nil {
                body! += line
            }
        }
        guard let found else { throw ToolError("Couldn't read the certificate back from the temporary keychain.") }
        self.init(hash: hash, certificate: found)
    }

    public func check(allowedBy profile: ProvisioningProfile) throws {
        guard profile.certificates.contains(certificate) else {
            throw ToolError("Stopped: the provisioning profile doesn't allow this certificate. Edit the profile to use it, download it again and replace the secret.")
        }
    }
}

/// What the finished, signed app says about itself. Read from the .ipa that would be sent, and not
/// from what the build was asked to do.
public struct SignedApp: Equatable, Sendable {
    public var bundleID: String
    public var version: String
    public var build: String
    /// From `codesign -dvv`.
    public var signatureTeam: String
    public var signatureIdentifier: String
    public var entitlements: Entitlements
    /// The certificate it was signed with, DER.
    public var certificate: Data
    /// Whether it answers Apple's question about encryption (ITSAppUsesNonExemptEncryption).
    public var answersEncryption: Bool

    public struct Entitlements: Equatable, Sendable {
        public var applicationIdentifier: String?
        public var team: String?
        public var debuggable: Bool

        public init(plist data: Data) throws {
            guard let root = (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any] else {
                throw ToolError("Stopped: the signed app has no entitlements that can be read.")
            }
            applicationIdentifier = root["application-identifier"] as? String
            team = root["com.apple.developer.team-identifier"] as? String
            debuggable = root["get-task-allow"] as? Bool ?? false
        }
    }

    public init(infoPlist: Data, codesign: String, entitlements: Data, certificate: Data) throws {
        guard let info = (try? PropertyListSerialization.propertyList(from: infoPlist, options: [], format: nil)) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String, let version = info["CFBundleShortVersionString"] as? String,
              let build = info["CFBundleVersion"] as? String else {
            throw ToolError("Stopped: the signed app's Info.plist has no bundle ID, version or build number.")
        }
        func field(_ name: String) -> String {
            let lines = codesign.split(separator: "\n").filter { $0.hasPrefix(name + "=") }
            return lines.count == 1 ? String(lines[0].dropFirst(name.count + 1)) : ""
        }
        self.bundleID = bundleID
        self.version = version
        self.build = build
        signatureTeam = field("TeamIdentifier")
        signatureIdentifier = field("Identifier")
        self.entitlements = try Entitlements(plist: entitlements)
        self.certificate = certificate
        answersEncryption = info["ITSAppUsesNonExemptEncryption"] != nil
    }

    public func check(_ request: TestFlightRequest, identity: SigningIdentity, profile: ProvisioningProfile, embedded: ProvisioningProfile) throws {
        func stop(_ what: String) -> ToolError { ToolError("Stopped: \(what) Nothing was sent.") }
        guard signatureTeam == request.team, entitlements.team == request.team else {
            throw stop("the app is signed by another team, not \(request.team).")
        }
        guard certificate == identity.certificate else { throw stop("the app is signed with another certificate than the one given.") }
        guard bundleID == request.bundleID, signatureIdentifier == request.bundleID,
              entitlements.applicationIdentifier == "\(request.team).\(request.bundleID)" else {
            throw stop("the app is \(bundleID), not \(request.bundleID).")
        }
        guard !entitlements.debuggable else { throw stop("the app is signed for debugging.") }
        guard embedded == profile else { throw stop("the app carries another provisioning profile than the one given.") }
        guard request.version == nil || version == request.version else {
            throw stop("the app's version is \(version), not \(request.version ?? ""). Its Info.plist has to take it from $(MARKETING_VERSION).")
        }
        guard build == request.build else {
            throw stop("the app's build number is \(build), not \(request.build). Its Info.plist has to take it from $(CURRENT_PROJECT_VERSION).")
        }
    }

    /// The requirement codesign itself checks: signed by a certificate Apple issued to this team.
    public static func requirement(team: String) -> String {
        "=anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }
}
