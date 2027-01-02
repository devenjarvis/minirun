import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

/// An App Store Connect team API key: what signs the requests here and what altool uploads with.
///
/// The private key never shows up in an error, a description or a dump, so a stray `print(key)`
/// in a CI log gives nothing away.
public struct AppStoreConnectKey: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let keyID: String
    public let issuerID: String
    /// The .p8 file's text. Secret: it only goes to the signer and to altool's private folder.
    public let pem: String

    static let begin = "-----BEGIN PRIVATE KEY-----", end = "-----END PRIVATE KEY-----"

    /// Checks the three values have the right shape. The errors never repeat what was passed: a
    /// private key pasted into the wrong secret would end up in the log.
    public init(keyID: String, issuerID: String, pem: String) throws {
        let keyID = keyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let issuerID = issuerID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard keyID.utf8.count == 10, keyID.utf8.allSatisfy({ (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains($0) || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            throw ToolError("The App Store Connect key ID must be 10 capital letters and digits. It's next to the key in App Store Connect > Users and Access > Integrations.")
        }
        guard issuerID.utf8.count == 36, UUID(uuidString: issuerID) != nil else {
            throw ToolError("The App Store Connect issuer ID must be a UUID. It's above the list of keys in App Store Connect > Users and Access > Integrations.")
        }
        // Secrets pasted on Windows or through a web form often have \r\n line ends.
        let text = pem.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix(Self.begin), text.hasSuffix(Self.end), text.utf8.count > Self.begin.utf8.count + Self.end.utf8.count else {
            throw ToolError("The App Store Connect private key must be the whole .p8 file, from \(Self.begin) to \(Self.end), line breaks included.")
        }
        let body = text.dropFirst(Self.begin.count).dropLast(Self.end.count).filter { !$0.isWhitespace }
        guard !body.isEmpty, Data(base64Encoded: String(body)) != nil else {
            throw ToolError("The App Store Connect private key is damaged: the text between its BEGIN and END lines isn't base64. Copy the whole .p8 file again.")
        }
        self.keyID = keyID
        self.issuerID = issuerID
        self.pem = text + "\n"
    }

    public var description: String { "AppStoreConnectKey(keyID: \(keyID), pem: hidden)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["keyID": keyID, "issuerID": issuerID, "pem": "hidden"]) }
}

/// Asks App Store Connect the questions an upload needs answered: is this key for the right app,
/// is the build number free, and did Apple finish processing the build.
///
/// It can only read. Every request is a GET, and every token is signed for that one GET and
/// lasts a few minutes, so even a bug here (or a leaked token) can't change anything. That
/// matters because a key can belong to any team its owner is in, and only the right one may be
/// touched: `confirmApp` catches a wrong key before anything that writes.
/// https://developer.apple.com/documentation/appstoreconnectapi/generating-tokens-for-api-requests
public struct AppStoreConnect: Sendable {
    /// Turns the bytes to sign into a raw 64-byte ES256 signature (r then s, not DER).
    public typealias Sign = @Sendable (_ bytes: Data) throws -> Data
    /// Performs a request. Throws only when there's no answer at all.
    public typealias Send = @Sendable (_ request: URLRequest) async throws -> (status: Int, body: Data)

    /// Apple's names for the platforms, in this API and for altool's --platform.
    public enum Platform: String, Sendable, CaseIterable {
        case ios = "IOS", tvos = "TV_OS", visionos = "VISION_OS", macos = "MAC_OS"

        public var altoolName: String {
            switch self {
            case .ios: return "ios"
            case .tvos: return "appletvos"
            case .visionos: return "visionos"
            case .macos: return "macos"
            }
        }
    }

    public enum Outcome: Equatable, Sendable {
        /// Ready to test. The warnings are worth fixing before the next upload.
        /// `buildID` is App Store Connect's ID for the build, when its answer had one.
        case complete(warnings: [String], buildID: String? = nil)
        /// Apple refused the build, for these reasons.
        case failed(errors: [String])
        /// The wait ran out first. `listed` is whether App Store Connect ever showed the upload:
        /// if it never did, it may not have arrived.
        case stillProcessing(listed: Bool)
    }

    static let host = "api.appstoreconnect.apple.com"
    /// Apple allows 20 minutes. Each token is for one request, so it needs far less.
    static let tokenLifetime: TimeInterval = 300
    /// Tokens start this long ago, for a Mac whose clock runs a little fast.
    static let clockSlack: TimeInterval = 30
    static let pageSize = 200, maxPages = 50
    /// How long to wait before asking again when Apple's server fails (HTTP 5xx). It sometimes does
    /// for a minute, and by then the app is already archived.
    static let retryDelays: [TimeInterval] = [2, 5, 15, 30]

    let key: AppStoreConnectKey
    let sign: Sign
    let send: Send
    let now: @Sendable () -> Date
    let pause: @Sendable (TimeInterval) async throws -> Void
    private var delays = Self.retryDelays

    public init(
        key: AppStoreConnectKey, sign: @escaping Sign, send: @escaping Send, now: @escaping @Sendable () -> Date = { Date() },
        pause: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    ) {
        self.key = key
        self.sign = sign
        self.send = send
        self.now = now
        self.pause = pause
    }

    /// Asks once, for a caller that has its own way of trying again.
    private var askingOnce: AppStoreConnect {
        var copy = self
        copy.delays = []
        return copy
    }

    /// The real thing: signs with CryptoKit and talks to Apple.
    public static func live(key: AppStoreConnectKey) throws -> AppStoreConnect {
        AppStoreConnect(key: key, sign: try liveSign(key: key), send: liveSend())
    }

    public static func liveSign(key: AppStoreConnectKey) throws -> Sign {
        #if canImport(CryptoKit)
        // CryptoKit's own error isn't passed on: nothing about the key belongs in a log.
        guard let privateKey = try? P256.Signing.PrivateKey(pemRepresentation: key.pem) else {
            throw ToolError("The App Store Connect private key isn't a P-256 key. Copy the whole .p8 file you downloaded from App Store Connect.")
        }
        return { bytes in try privateKey.signature(for: bytes).rawRepresentation }
        #else
        throw ToolError("Signing App Store Connect requests needs macOS.")
        #endif
    }

    /// A session of its own that keeps nothing on disk and follows no redirects: this API has
    /// none, and following one could hand the token to another host.
    public static func liveSend(timeout: TimeInterval = 60) -> Send {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout * 2
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        return { request in
            let box = TaskBox()
            return try await withTaskCancellationHandler {
                // The callback form, because the async one isn't in every Linux Foundation.
                try await withCheckedThrowingContinuation { continuation in
                    let task = session.dataTask(with: request) { data, response, error in
                        if let error {
                            continuation.resume(throwing: error)
                        } else {
                            continuation.resume(returning: ((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
                        }
                    }
                    box.start(task)
                }
            } onCancel: {
                box.cancel()
            }
        }
    }

    // MARK: The questions

    /// Makes sure the key is for the team that owns this app, before anything is uploaded with it.
    public func confirmApp(bundleID: String, appID: String) async throws {
        try Self.checkBundleID(bundleID)
        try Self.checkAppID(appID)
        let found: [JSONValue]
        do {
            found = try await list("/v1/apps", query: [("filter[bundleId]", bundleID)]).data
        } catch let failure as Failure {
            throw ToolError("Couldn't confirm that this key is for \(bundleID). \(failure.message) Nothing was uploaded.")
        }
        // Apple doesn't say whether the filter matches whole IDs, so com.example.app may also
        // find com.example.app.beta. Only the exact one counts.
        let exact = found.filter { $0["attributes"]?["bundleId"]?.stringValue == bundleID }
        let wrongKey = "The App Store Connect key may belong to another team, so nothing was uploaded. Check the key ID, issuer ID and private key."
        guard let app = exact.first else {
            throw ToolError("This App Store Connect key can't see an app with the bundle ID \(bundleID). \(wrongKey)")
        }
        guard exact.count == 1 else {
            throw ToolError("This App Store Connect key sees \(exact.count) apps with the bundle ID \(bundleID), where there should be one. \(wrongKey)")
        }
        guard app["id"]?.stringValue == appID else {
            throw ToolError("The app with the bundle ID \(bundleID) that this App Store Connect key sees isn't app \(appID). \(wrongKey) Or correct the app's Apple ID (App Store Connect > the app > App Information).")
        }
    }

    /// Refuses a build number Apple would turn down after the whole archive and upload: one this
    /// version already has, or one that isn't higher than all of them. Numbers of failed uploads
    /// don't count, since Apple lets those be used again.
    ///
    /// When the list of uploads can't be read, the finished builds alone decide.
    ///
    /// Returns the IDs of failed uploads with this same number. Pass them to `waitForProcessing`
    /// so it doesn't take an old failure for the new upload's.
    @discardableResult
    public func ensureBuildNumberIsFree(
        appID: String, version: String, build: String, platform: Platform = .ios, log: @Sendable (String) -> Void = { _ in }
    ) async throws -> Set<String> {
        try Self.checkAppID(appID)
        try Self.checkVersion(version)
        let wanted = try Self.checkBuild(build)
        do {
            var used: [String?] = []
            var failed: Set<String> = []
            do {
                // Uploads Apple hasn't turned into builds yet are only listed here.
                for upload in try await uploads(appID: appID, version: version, build: nil, platform: platform) {
                    if upload.state != "FAILED" {
                        used.append(upload.build)
                    } else if let number = upload.build, Self.same(number, build) {
                        failed.insert(upload.id)
                    }
                }
            } catch let failure as Failure where failure.status == 403 {
                log("This App Store Connect key can't read build uploads, so only finished builds were checked for build \(build).")
            } catch let failure as Failure where failure.isServerError {
                // Apple's list of uploads can stay broken for one app. Going on is safe: Apple
                // turns down a number that's taken, and the builds below still have to answer.
                log("Apple's list of build uploads isn't working, so only finished builds were checked for build \(build). \(failure.message)")
            }
            // A build whose processing failed still counts: Apple doesn't say its number is free.
            used += try await builds(appID: appID, version: version, build: nil, platform: platform).map(\.number)

            for number in used {
                guard let number, let existing = Self.number(number) else {
                    throw ToolError("Version \(version) has a build whose number minirun can't compare with \(build) (\(number ?? "none given")). Nothing was uploaded. Use a new version number.")
                }
                if existing == wanted {
                    throw ToolError("Version \(version) already has a build \(number) in App Store Connect. Nothing was uploaded. Use a higher build number.")
                }
                if wanted.lexicographicallyPrecedes(existing) {
                    throw ToolError("Version \(version) already has build \(number) in App Store Connect, and build \(build) isn't higher. Nothing was uploaded. Use a build number above \(number).")
                }
            }
            return failed
        } catch let failure as Failure {
            throw ToolError("Couldn't check whether build \(build) of \(version) is free. \(failure.message) Nothing was uploaded.")
        }
    }

    /// Follows an uploaded build until Apple finishes processing it, or `timeout` passes.
    /// Trouble reaching Apple is ridden out: the upload is done, so there's no reason to fail.
    public func waitForProcessing(
        appID: String, version: String, build: String, platform: Platform = .ios, ignoring: Set<String> = [],
        timeout: TimeInterval = 1800, poll: TimeInterval = 30,
        sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
        log: @Sendable (String) -> Void = { _ in }
    ) async throws -> Outcome {
        try Self.checkAppID(appID)
        try Self.checkVersion(version)
        try Self.checkBuild(build)
        let deadline = now().addingTimeInterval(timeout)
        let connect = askingOnce
        var canReadUploads = true, saidBroken = false, listed = false
        var lastNote = ""
        func note(_ text: String) {
            if text != lastNote { log(text) }
            lastNote = text
        }
        while true {
            do {
                var report: (outcome: Outcome?, state: String)
                do {
                    guard canReadUploads else { throw Failure(status: 403, message: "") }
                    report = Self.report(on: try await connect.uploads(appID: appID, version: version, build: build, platform: platform).filter { !ignoring.contains($0.id) }, log: log)
                } catch let failure as Failure where failure.status == 403 {
                    if canReadUploads { log("This App Store Connect key can't read build uploads, so minirun is watching for the finished build instead. If Apple refuses the upload, the reason will only be in App Store Connect.") }
                    canReadUploads = false
                    report = Self.report(on: try await connect.builds(appID: appID, version: version, build: build, platform: platform))
                } catch let failure as Failure where failure.isServerError {
                    // The uploads are asked for again next time: only they say why Apple refused one.
                    if !saidBroken { log("Apple's list of build uploads isn't working, so minirun is looking for the finished build too. \(failure.message)") }
                    saidBroken = true
                    report = Self.report(on: try await connect.builds(appID: appID, version: version, build: build, platform: platform))
                }
                if let outcome = report.outcome { return outcome }
                if report.state != Self.notListed { listed = true }
                note("Build \(build) of \(version): \(report.state)")
            } catch let failure as Failure {
                guard failure.isTransient else {
                    throw ToolError("Build \(build) of \(version) was uploaded, but minirun can't follow its processing. \(failure.message) Look at the app's TestFlight tab in App Store Connect; don't upload it again.")
                }
                note("Couldn't ask App Store Connect about build \(build); trying again. \(failure.message)")
            }
            let left = deadline.timeIntervalSince(now())
            guard left > 0 else { return .stillProcessing(listed: listed) }
            try await sleep(min(max(poll, 1), left))
        }
    }

    // MARK: Reading the lists

    struct Upload {
        var id: String
        var build: String?
        var state: String?
        var errors: [String], warnings: [String], infos: [String]
        var buildID: String?
    }

    struct Build {
        var id: String?
        var number: String?
        var state: String?
    }

    /// https://developer.apple.com/documentation/appstoreconnectapi/get-v1-apps-_id_-builduploads
    private func uploads(appID: String, version: String, build: String?, platform: Platform) async throws -> [Upload] {
        var query = [("filter[cfBundleShortVersionString]", version), ("filter[platform]", platform.rawValue), ("include", "build")]
        if let build { query.append(("filter[cfBundleVersion]", build)) }
        return try await list("/v1/apps/\(appID)/buildUploads", query: query).data.compactMap { item in
            let attributes = item["attributes"]
            guard Self.mayBe(attributes?["cfBundleShortVersionString"]?.stringValue, version) else { return nil }
            let number = attributes?["cfBundleVersion"]?.stringValue
            if let build, !Self.same(number ?? "", build) { return nil }
            let state = attributes?["state"]
            func details(_ name: String) -> [String] {
                (state?[name]?.arrayValue ?? []).map { detail in
                    clean([detail["code"]?.stringValue, detail["description"]?.stringValue].compactMap { $0 }.joined(separator: ": "))
                }
            }
            return Upload(id: item["id"]?.stringValue ?? "", build: number, state: state?["state"]?.stringValue,
                          errors: details("errors"), warnings: details("warnings"), infos: details("infos"),
                          buildID: item["relationships"]?["build"]?["data"]?["id"]?.stringValue)
        }
    }

    /// https://developer.apple.com/documentation/appstoreconnectapi/get-v1-builds
    private func builds(appID: String, version: String, build: String?, platform: Platform) async throws -> [Build] {
        // A build's `version` is its build number; the app version is on its preReleaseVersion.
        var query = [
            ("filter[app]", appID), ("filter[preReleaseVersion.version]", version),
            ("filter[preReleaseVersion.platform]", platform.rawValue), ("include", "preReleaseVersion"),
        ]
        if let build { query.append(("filter[version]", build)) }
        let page = try await list("/v1/builds", query: query)
        var versions: [String: String] = [:]
        for item in page.included where item["type"]?.stringValue == "preReleaseVersions" {
            if let id = item["id"]?.stringValue { versions[id] = item["attributes"]?["version"]?.stringValue }
        }
        return page.data.compactMap { item in
            let release = item["relationships"]?["preReleaseVersion"]?["data"]?["id"]?.stringValue
            guard Self.mayBe(release.flatMap { versions[$0] }, version) else { return nil }
            let number = item["attributes"]?["version"]?.stringValue
            if let build, !Self.same(number ?? "", build) { return nil }
            return Build(id: item["id"]?.stringValue, number: number, state: item["attributes"]?["processingState"]?.stringValue)
        }
    }

    private static let notListed = "not listed yet"

    private static func report(on uploads: [Upload], log: (String) -> Void) -> (outcome: Outcome?, state: String) {
        guard !uploads.isEmpty else { return (nil, notListed) }
        if let done = uploads.first(where: { $0.state == "COMPLETE" }) {
            for info in done.infos { log(info) }
            return (.complete(warnings: done.warnings, buildID: done.buildID), "complete")
        }
        // An earlier upload with this number may have failed, so only fail if none is under way.
        if let pending = uploads.first(where: { $0.state != "FAILED" }) {
            return (nil, pending.state == "AWAITING_UPLOAD" ? "waiting for the upload" : "processing")
        }
        let errors = uploads.flatMap(\.errors)
        return (.failed(errors: errors.isEmpty ? ["App Store Connect gave no reason. Look under Build Uploads in the app's TestFlight tab."] : errors), "failed")
    }

    private static func report(on builds: [Build]) -> (outcome: Outcome?, state: String) {
        guard !builds.isEmpty else { return (nil, notListed) }
        if let done = builds.first(where: { $0.state == "VALID" }) { return (.complete(warnings: [], buildID: done.id), "complete") }
        if let bad = builds.first(where: { $0.state == "FAILED" || $0.state == "INVALID" }) {
            return (.failed(errors: ["App Store Connect marked the build \(bad.state ?? ""). The reason is under Build Uploads in the app's TestFlight tab."]), "failed")
        }
        return (nil, "processing")
    }

    // MARK: Requests

    /// A request that didn't work. `status` is 0 when there was no usable answer.
    struct Failure: Error {
        var status: Int
        var message: String
        var isServerError: Bool { (500...599).contains(status) }
        var isTransient: Bool { status == 0 || status == 429 || isServerError }
    }

    /// Every page of a list. Gives up rather than answer from half of it: the missing page could
    /// hold the build that's in the way.
    private func list(_ path: String, query: [(String, String)]) async throws -> (data: [JSONValue], included: [JSONValue]) {
        var data: [JSONValue] = [], included: [JSONValue] = []
        var cursor: String?
        var seen: Set<String> = []
        for _ in 0..<Self.maxPages {
            let page = try await get(path, query: query, cursor: cursor)
            guard let items = page["data"]?.arrayValue else {
                throw Failure(status: 0, message: "App Store Connect's answer had no list in it.")
            }
            data += items
            included += page["included"]?.arrayValue ?? []
            let next = page["links"]?["next"]?.stringValue
            guard let following = page["meta"]?["paging"]?["nextCursor"]?.stringValue ?? next.flatMap(Self.cursor(in:)) else {
                guard next == nil else { throw Failure(status: 0, message: "App Store Connect's answer has more pages, but not how to get them.") }
                return (data, included)
            }
            guard seen.insert(following).inserted else { throw Failure(status: 0, message: "App Store Connect kept returning the same page.") }
            cursor = following
        }
        throw Failure(status: 0, message: "App Store Connect's list is longer than \(Self.maxPages * Self.pageSize) entries, too long to check.")
    }

    /// Only the cursor is taken from a "next" link. The request is built here as always, so a
    /// response can't point the token somewhere else.
    static func cursor(in link: String) -> String? {
        // URLComponents rejects raw brackets in some versions, so only the query's own text is read.
        guard let query = link.split(separator: "?", maxSplits: 1).dropFirst().first else { return nil }
        for pair in query.split(separator: "&") where pair.hasPrefix("cursor=") {
            return String(pair.dropFirst("cursor=".count)).removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 }
        }
        return nil
    }

    private func get(_ path: String, query: [(String, String)], cursor: String?) async throws -> JSONValue {
        var answer = try await ask(path, query: query, cursor: cursor)
        var times = 1
        // Safe to repeat: every request here only reads.
        for delay in delays {
            guard (500...599).contains(answer.status) else { break }
            try await pause(delay)
            answer = try await ask(path, query: query, cursor: cursor)
            times += 1
        }
        let json = try? JSONDecoder().decode(JSONValue.self, from: answer.body)
        guard answer.status == 200 else { throw Failure(status: answer.status, message: explain(answer.status, json, path: path, times: times)) }
        guard let json else { throw Failure(status: 0, message: "App Store Connect's answer wasn't JSON.") }
        return json
    }

    /// Sends one request, signed anew.
    private func ask(_ path: String, query: [(String, String)], cursor: String?) async throws -> (status: Int, body: Data) {
        let request = try request(path, query: query, cursor: cursor)
        do {
            try Task.checkCancellation()
            return try await send(request)
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw Failure(status: 0, message: "App Store Connect isn't answering: \(clean(error.localizedDescription))")
        }
    }

    func request(_ path: String, query: [(String, String)], cursor: String? = nil) throws -> URLRequest {
        // Apple compares the scope with the request but ignores `limit` and `cursor`. Its
        // examples write the scope unescaped ("filter[platform]=IOS"); the URL has to be escaped.
        let scope = "GET " + path + "?" + query.map { "\($0.0)=\($0.1)" }.joined(separator: "&")
        var items = query + [("limit", String(Self.pageSize))]
        if let cursor { items.append(("cursor", cursor)) }
        let escaped = items.map { Self.escape($0.0) + "=" + Self.escape($0.1) }.joined(separator: "&")
        guard let url = URL(string: "https://\(Self.host)\(path)?\(escaped)") else { throw ToolError("Couldn't make the App Store Connect address for \(path).") }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + (try token(scope: scope)), forHTTPHeaderField: "Authorization")
        return request
    }

    private struct Header: Encodable {
        var alg = "ES256", typ = "JWT"
        var kid: String
    }

    private struct Claims: Encodable {
        var iss: String, aud = "appstoreconnect-v1"
        var iat: Int, exp: Int
        var scope: [String]
    }

    func token(scope: String) throws -> String {
        let issued = now().addingTimeInterval(-Self.clockSlack)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = try encoder.encode(Header(kid: key.keyID))
        let claims = try encoder.encode(Claims(
            iss: key.issuerID, iat: Int(issued.timeIntervalSince1970), exp: Int(issued.timeIntervalSince1970 + Self.tokenLifetime), scope: [scope]
        ))
        let signed = Self.base64URL(header) + "." + Self.base64URL(claims)
        guard let signature = try? sign(Data(signed.utf8)), signature.count == 64 else {
            throw ToolError("Couldn't sign the App Store Connect request with this key. Check that the private key is the .p8 file from App Store Connect.")
        }
        return signed + "." + Self.base64URL(signature)
    }

    private func explain(_ status: Int, _ body: JSONValue?, path: String, times: Int) -> String {
        let said = (body?["errors"]?.arrayValue ?? []).compactMap { $0["detail"]?.stringValue ?? $0["title"]?.stringValue }.joined(separator: " ")
        let apple = said.isEmpty ? "" : " Apple said: \(clean(said))"
        switch status {
        case 401:
            return "App Store Connect didn't accept the key (HTTP 401). Check that the key ID, issuer ID and private key belong together, that the key hasn't been revoked, and that this Mac's clock is right.\(apple)"
        case 403:
            return "App Store Connect refused the request (HTTP 403). The key may be revoked, its role may not allow this, or Apple may have an agreement for the account holder to accept.\(apple)"
        case 429:
            return "App Store Connect is getting too many requests with this key (HTTP 429). Try again in an hour.\(apple)"
        case 300...399:
            return "App Store Connect tried to send the request somewhere else (HTTP \(status)), which minirun doesn't follow."
        default:
            return "App Store Connect answered HTTP \(status) to GET \(path)\(times > 1 ? ", and minirun asked \(times) times" : "").\(apple)"
        }
    }

    /// Apple's text on one line, short, with anything secret taken out first.
    private func clean(_ text: String) -> String {
        let line = TestFlightUpload.redact(text, key: key).split(whereSeparator: \.isNewline).joined(separator: " ")
        return line.count > 500 ? String(line.prefix(500)) + "…" : line
    }

    // MARK: Values

    static func escape(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) ?? ""
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// One to three whole numbers, padded to three ("1.2" is 1.2.0), or nil for anything else.
    static func number(_ text: String) -> [Int]? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard (1...18).contains(part.utf8.count), part.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }), let value = Int(part) else { return nil }
            numbers.append(value)
        }
        return numbers + Array(repeating: 0, count: 3 - numbers.count)
    }

    /// Whether two versions or build numbers are the same one, however they're written.
    static func same(_ one: String, _ other: String) -> Bool {
        if one == other { return true }
        guard let one = number(one), let other = number(other) else { return false }
        return one == other
    }

    /// An entry that doesn't say its version counts as this one: better to stop than miss it.
    private static func mayBe(_ found: String?, _ version: String) -> Bool {
        found.map { same($0, version) } ?? true
    }

    // These also keep the values safe to put in a path, a query and altool's arguments.

    static func checkAppID(_ appID: String) throws {
        guard (1...20).contains(appID.utf8.count), appID.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
            throw ToolError("The app's Apple ID must be a number, like 1234567890. It's in App Store Connect > the app > App Information.")
        }
    }

    static func checkBundleID(_ bundleID: String) throws {
        let first = bundleID.utf8.first
        guard !bundleID.isEmpty, bundleID.utf8.count <= 255, first != UInt8(ascii: "-"), first != UInt8(ascii: "."),
              bundleID.unicodeScalars.allSatisfy({ $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || $0 == "." || $0 == "-") })
        else { throw ToolError("The bundle ID must be letters, digits, dots and dashes, like com.example.app.") }
    }

    static func checkVersion(_ version: String) throws {
        guard number(version) != nil else { throw ToolError("The version must be one to three numbers with dots between them, like 1.2.0.") }
    }

    @discardableResult
    static func checkBuild(_ build: String) throws -> [Int] {
        guard let number = number(build) else { throw ToolError("The build number must be one to three numbers with dots between them, like 42 or 1.2.42.") }
        return number
    }
}

/// Answers every redirect with no: the 3xx response itself comes back instead.
final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Lets a cancelled Swift task stop its request, whichever of the two gets there first.
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func start(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        let cancelled = self.cancelled
        lock.unlock()
        task.resume()
        if cancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}
