import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import MiniRunKit

/// Made-up values only: none of these belong to a real team or app.
enum FakeKey {
    static let id = "ABCDE12345", issuer = "12345678-1234-1234-1234-123456789012"
    /// Base64 of plain text, in .p8 clothing. No signer would take it.
    static let lines = ["VGhpcyBpcyBub3QgYSBrZXksIGp1c3QgdGV4dCBmb3IgYSBtaW5pcnVuIHRlc3Qu", "SXQgc2lnbnMgbm90aGluZyBhdCBhbGwsIGFueXdoZXJlLCBldmVyLCBob25lc3Qh", "QnllIQ=="]
    static let pem = (["-----BEGIN PRIVATE KEY-----"] + lines + ["-----END PRIVATE KEY-----"]).joined(separator: "\n") + "\n"

    static func make() -> AppStoreConnectKey { try! AppStoreConnectKey(keyID: id, issuerID: issuer, pem: pem) }

    static func assertHidden(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        for secret in lines { XCTAssertFalse(text.contains(secret), "the private key leaked: \(text)", file: file, line: line) }
        XCTAssertNil(text.range(of: "eyJ"), "a token leaked: \(text)", file: file, line: line)
    }
}

/// Stands in for Apple: answers each request in turn per path, and keeps the clock.
private final class FakeApple: @unchecked Sendable {
    enum Answer {
        case json(String)
        case status(Int, String = "{}")
        case offline
    }

    private let lock = NSLock()
    private var answers: [String: [Answer]] = [:]
    private var _requests: [URLRequest] = []
    private var _log: [String] = []
    private var _slept: [TimeInterval] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    var requests: [URLRequest] { lock.withLock { _requests } }
    var log: [String] { lock.withLock { _log } }
    var slept: [TimeInterval] { lock.withLock { _slept } }

    /// The last answer for a path repeats.
    func on(_ path: String, _ answers: Answer...) { lock.withLock { self.answers[path] = answers } }

    func note(_ line: String) { lock.withLock { _log.append(line) } }
    func sleep(_ seconds: TimeInterval) { lock.withLock { _slept.append(seconds); clock += seconds } }

    var client: AppStoreConnect {
        AppStoreConnect(key: FakeKey.make(), sign: { _ in Data(repeating: 7, count: 64) }, send: { try self.answer($0) }, now: { self.lock.withLock { self.clock } }, pause: { self.sleep($0) })
    }

    private func answer(_ request: URLRequest) throws -> (status: Int, body: Data) {
        try lock.withLock {
            _requests.append(request)
            guard let path = request.url?.path, var queue = answers[path], !queue.isEmpty else { return (404, Data("{}".utf8)) }
            let next = queue.count > 1 ? queue.removeFirst() : queue[0]
            answers[path] = queue
            switch next {
            case .json(let text): return (200, Data(text.utf8))
            case .status(let status, let text): return (status, Data(text.utf8))
            case .offline: throw URLError(.notConnectedToInternet)
            }
        }
    }
}

private let appsPath = "/v1/apps", uploadsPath = "/v1/apps/1234567890/buildUploads", buildsPath = "/v1/builds"
private let empty = #"{"data": [], "links": {"self": "x"}}"#

private func apps(_ apps: (id: String, bundle: String)...) -> String {
    #"{"data": [\#(apps.map { #"{"type": "apps", "id": "\#($0.id)", "attributes": {"bundleId": "\#($0.bundle)"}}"# }.joined(separator: ", "))], "links": {"self": "x"}}"#
}

private func upload(_ build: String, _ state: String, id: String = "u", version: String = "1.2.0", details: String = "", ascBuild: String? = nil) -> String {
    #"{"type": "buildUploads", "id": "\#(id)", "attributes": {"cfBundleShortVersionString": "\#(version)", "cfBundleVersion": "\#(build)", "platform": "IOS", "state": {"state": "\#(state)"\#(details)}}\#(ascBuild.map { #", "relationships": {"build": {"data": {"type": "builds", "id": "\#($0)"}}}"# } ?? "")}"#
}

private func page(_ items: String..., included: String = "", next: String? = nil, meta: String = "") -> String {
    #"{"data": [\#(items.joined(separator: ", "))], "included": [\#(included)], "links": {"self": "x"\#(next.map { #", "next": "\#($0)""# } ?? "")}\#(meta)}"#
}

private func build(_ number: String, _ state: String = "VALID", release: String = "r1") -> String {
    #"{"type": "builds", "id": "b\#(number)", "attributes": {"version": "\#(number)", "processingState": "\#(state)"}, "relationships": {"preReleaseVersion": {"data": {"type": "preReleaseVersions", "id": "\#(release)"}}}}"#
}

private func releaseJSON(_ version: String, id: String = "r1") -> String {
    #"{"type": "preReleaseVersions", "id": "\#(id)", "attributes": {"version": "\#(version)", "platform": "IOS"}}"#
}

private func message(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async -> String {
    do {
        try await body()
        XCTFail("should have been refused", file: file, line: line)
        return ""
    } catch {
        XCTAssertTrue(error is ToolError, "\(error)", file: file, line: line)
        FakeKey.assertHidden("\(error) \(error.localizedDescription)", file: file, line: line)
        return error.localizedDescription
    }
}

private func decodeJWTPart(_ part: Substring) throws -> JSONValue {
    var text = part.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while text.count % 4 != 0 { text += "=" }
    return try JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(Data(base64Encoded: text)))
}

final class AppStoreConnectKeyTests: XCTestCase {
    func testAGoodKeyIsTidied() throws {
        let key = try AppStoreConnectKey(keyID: " ABCDE12345\n", issuerID: FakeKey.issuer + "\n", pem: "\n" + FakeKey.pem.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertEqual(key.keyID, FakeKey.id)
        XCTAssertEqual(key.issuerID, FakeKey.issuer)
        XCTAssertEqual(key.pem, FakeKey.pem)
    }

    func testWrongShapesAreRefusedWithoutRepeatingThem() {
        let id = FakeKey.id, issuer = FakeKey.issuer, pem = FakeKey.pem
        let wrong: [(String, String, String)] = [
            ("", issuer, pem), ("ABCDE1234", issuer, pem), ("ABCDE123456", issuer, pem), ("abcde12345", issuer, pem), ("ABCDE-2345", issuer, pem),
            ("ABCDÉ12345", issuer, pem), ("../../ABCD", issuer, pem), (pem, issuer, pem),
            (id, "", pem), (id, "not-a-uuid", pem), (id, "123456781234123412341234567890ab", pem), (id, pem, pem),
            (id, issuer, ""), (id, issuer, FakeKey.lines.joined()), (id, issuer, "-----BEGIN PRIVATE KEY-----\n" + FakeKey.lines[0]),
            (id, issuer, "-----BEGIN PRIVATE KEY-----\n-----END PRIVATE KEY-----"), (id, issuer, "-----BEGIN PRIVATE KEY-----"),
            (id, issuer, pem.replacingOccurrences(of: "PRIVATE", with: "PUBLIC")), (id, issuer, pem.replacingOccurrences(of: "PRIVATE", with: "EC PRIVATE")),
            (id, issuer, pem.replacingOccurrences(of: "VGhp", with: "!?*(")), (id, issuer, pem + pem),
        ]
        for (index, values) in wrong.enumerated() {
            XCTAssertThrowsError(try AppStoreConnectKey(keyID: values.0, issuerID: values.1, pem: values.2), "case \(index)") { error in
                XCTAssertTrue(error is ToolError)
                FakeKey.assertHidden("\(error) \(error.localizedDescription)")
            }
        }
    }

    func testPrintingAKeyNeverShowsThePrivatePart() {
        let key = FakeKey.make()
        var dumped = ""
        dump(key, to: &dumped)
        dump(["nested": key as Any], to: &dumped)
        for text in ["\(key)", String(describing: key), String(reflecting: key), String(reflecting: [key]), dumped, "\(Mirror(reflecting: key).children.map { "\($0)" })"] {
            FakeKey.assertHidden(text)
        }
        XCTAssertTrue("\(key)".contains(FakeKey.id))
        dumped = ""
        dump(FakeApple().client, to: &dumped)
        FakeKey.assertHidden(dumped)
    }
}

final class AppStoreConnectRequestTests: XCTestCase {
    func testEveryRequestIsOneGETWithATokenForJustThat() async throws {
        let apple = FakeApple()
        apple.on(appsPath, .json(apps((id: "1234567890", bundle: "com.example.app"))))
        apple.on(uploadsPath, .json(page(next: "https://elsewhere.example.com/v1/other?cursor=a%2Bb%3D&limit=1")), .json(empty))
        apple.on(buildsPath, .json(page(build("1"), included: releaseJSON("1.2.0"))))
        try await apple.client.confirmApp(bundleID: "com.example.app", appID: "1234567890")
        try await apple.client.ensureBuildNumberIsFree(appID: "1234567890", version: "1.2.0", build: "2")
        _ = try await apple.client.waitForProcessing(appID: "1234567890", version: "1.2.0", build: "2", timeout: 0)

        let requests = apple.requests
        XCTAssertEqual(requests.count, 5)
        for request in requests {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertNil(request.httpBody)
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "api.appstoreconnect.apple.com", "a response can't send the token elsewhere")
            XCTAssertFalse(url.absoluteString.contains("["), "the query is escaped")
            let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertTrue(header.hasPrefix("Bearer "))
            let parts = header.dropFirst("Bearer ".count).split(separator: ".")
            XCTAssertEqual(parts.count, 3)
            XCTAssertNil(header.dropFirst("Bearer ".count).rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")), "base64url")
            XCTAssertEqual(try decodeJWTPart(parts[0]), ["alg": "ES256", "kid": "ABCDE12345", "typ": "JWT"])

            let claims = try decodeJWTPart(parts[1])
            XCTAssertEqual(claims["iss"]?.stringValue, FakeKey.issuer)
            XCTAssertEqual(claims["aud"], "appstoreconnect-v1")
            let issued = try XCTUnwrap(claims["iat"]?.doubleValue), expires = try XCTUnwrap(claims["exp"]?.doubleValue)
            XCTAssertLessThanOrEqual(expires - issued, 600)
            XCTAssertLessThanOrEqual(issued, 1_800_000_000)
            XCTAssertGreaterThan(expires, 1_800_000_000)

            let query = try XCTUnwrap(url.absoluteString.split(separator: "?", maxSplits: 1).last).split(separator: "&")
                .filter { !$0.hasPrefix("limit=") && !$0.hasPrefix("cursor=") }.map { String($0).removingPercentEncoding ?? "" }
            XCTAssertEqual(claims["scope"], .array([.string("GET " + url.path + "?" + query.joined(separator: "&"))]))
        }
        XCTAssertTrue(try XCTUnwrap(requests[2].url).absoluteString.hasSuffix("&limit=200&cursor=a%2Bb%3D"))
    }

    func testTheQueriesAreTheOnesAppleDocuments() throws {
        let request = try FakeApple().client.request("/v1/apps", query: [("filter[bundleId]", "com.example.app")])
        XCTAssertEqual(request.url?.absoluteString, "https://api.appstoreconnect.apple.com/v1/apps?filter%5BbundleId%5D=com.example.app&limit=200")
        XCTAssertEqual(AppStoreConnect.escape("a&b=c d+é"), "a%26b%3Dc%20d%2B%C3%A9")
    }

    func testABadSignatureIsNeverSent() async {
        for sign: AppStoreConnect.Sign in [{ _ in Data(count: 71) }, { _ in throw ToolError(FakeKey.pem) }] {
            let client = AppStoreConnect(key: FakeKey.make(), sign: sign, send: { _ in
                XCTFail("sent")
                return (200, Data())
            })
            let text = await message { try await client.confirmApp(bundleID: "com.example.app", appID: "1") }
            XCTAssertTrue(text.contains("sign"), text)
        }
    }

    func testCursor() {
        XCTAssertEqual(AppStoreConnect.cursor(in: "https://x/v1/apps?filter[bundleId]=a&cursor=AB.c%3D&limit=2"), "AB.c=")
        XCTAssertNil(AppStoreConnect.cursor(in: "https://x/v1/apps?limit=2"))
        XCTAssertNil(AppStoreConnect.cursor(in: "https://x/v1/apps?cursor="))
        XCTAssertNil(AppStoreConnect.cursor(in: "nonsense"))
    }

    func testRedirectsAreNotFollowed() throws {
        let url = try XCTUnwrap(URL(string: "https://elsewhere.example.com"))
        let session = URLSession(configuration: .ephemeral)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: nil))
        let asked = expectation(description: "answered")
        // Never resumed, so nothing goes out.
        NoRedirects().urlSession(session, task: session.dataTask(with: url), willPerformHTTPRedirection: response, newRequest: URLRequest(url: url)) { next in
            asked.fulfill()
            XCTAssertNil(next)
        }
        wait(for: [asked], timeout: 5)
    }

    #if canImport(CryptoKit)
    func testCryptoKitSignsWhatAppleCanVerify() throws {
        let privateKey = P256.Signing.PrivateKey()
        let key = try AppStoreConnectKey(keyID: FakeKey.id, issuerID: FakeKey.issuer, pem: privateKey.pemRepresentation)
        let bytes = Data("header.claims".utf8)
        let signature = try AppStoreConnect.liveSign(key: key)(bytes)
        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(privateKey.publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signature), for: bytes))
    }
    #endif

    func testAKeyThatIsNotAKeyIsRefusedQuietly() async {
        _ = await message { _ = try AppStoreConnect.live(key: FakeKey.make()) }
    }
}

final class AppStoreConnectConfirmAppTests: XCTestCase {
    private func confirm(_ answers: FakeApple.Answer, bundleID: String = "com.example.app", appID: String = "1234567890") async throws {
        let apple = FakeApple()
        apple.on(appsPath, answers)
        try await apple.client.confirmApp(bundleID: bundleID, appID: appID)
    }

    func testTheRightAppPassesEvenNextToSimilarOnes() async throws {
        try await confirm(.json(apps((id: "1234567890", bundle: "com.example.app"))))
        try await confirm(.json(apps((id: "1", bundle: "com.example.app.beta"), (id: "1234567890", bundle: "com.example.app"), (id: "2", bundle: "com.example.app2"))))
    }

    func testAnythingElseMayBeAnotherTeam() async {
        let wrong = [
            empty,
            apps((id: "1234567890", bundle: "com.example.app.beta")), // the filter matched a longer ID
            apps((id: "1234567890", bundle: "com.example.App")),
            apps((id: "999", bundle: "com.example.app")), // another team's app record
            apps((id: "1234567890", bundle: "com.example.app"), (id: "999", bundle: "com.example.app")),
            #"{"data": [{"type": "apps", "id": "1234567890"}], "links": {}}"#,
        ]
        for body in wrong {
            let text = await message { try await confirm(.json(body)) }
            XCTAssertTrue(text.contains("another team"), text)
            XCTAssertTrue(text.contains("nothing was uploaded"), text)
        }
    }

    func testASecondMatchOnALaterPageCounts() async {
        let apple = FakeApple()
        apple.on(appsPath, .json(#"{"data": [{"id": "1234567890", "attributes": {"bundleId": "com.example.app"}}], "links": {"next": "https://x/v1/apps?cursor=2"}}"#), .json(apps((id: "5", bundle: "com.example.app"))))
        let text = await message { try await apple.client.confirmApp(bundleID: "com.example.app", appID: "1234567890") }
        XCTAssertTrue(text.contains("sees 2 apps"), text)
    }

    func testNoAnswerIsARefusal() async {
        for answer: FakeApple.Answer in [.offline, .status(500), .status(429), .status(401), .status(403), .status(404), .status(302), .json("<html>"), .json("{}"), .status(204, apps((id: "1234567890", bundle: "com.example.app")))] {
            let text = await message { try await confirm(answer) }
            XCTAssertTrue(text.contains("Nothing was uploaded."), text)
        }
        let text = await message { try await confirm(.status(401, #"{"errors": [{"status": "401", "code": "NOT_AUTHORIZED", "title": "No", "detail": "Provide a\nproperly configured token eyJhbGciOiJFUzI1NiJ9.eyJpc3MiOiJ4In0.c2ln"}]}"#)) }
        XCTAssertTrue(text.contains("HTTP 401"), text)
        XCTAssertTrue(text.contains("Apple said: Provide a properly configured token [hidden]"), text)
    }

    func testStrangeIDsNeverReachApple() async {
        for (bundle, app) in [("", "1"), ("com.example.app&filter[id]=1", "1"), ("com example", "1"), ("--verbose", "1"), ("com.éxample", "1"), ("com.example.app", ""), ("com.example.app", "1/../2"), ("com.example.app", "abc"), ("com.example.app", "١٢")] {
            let apple = FakeApple()
            _ = await message { try await apple.client.confirmApp(bundleID: bundle, appID: app) }
            XCTAssertEqual(apple.requests.count, 0)
        }
    }
}

final class AppStoreConnectBuildNumberTests: XCTestCase {
    private var apple = FakeApple()

    @discardableResult
    private func check(_ number: String, version: String = "1.2.0") async throws -> Set<String> {
        try await apple.client.ensureBuildNumberIsFree(appID: "1234567890", version: version, build: number, log: { self.apple.note($0) })
    }

    override func setUp() {
        apple.on(uploadsPath, .json(empty))
        apple.on(buildsPath, .json(empty))
    }

    func testANewVersionTakesAnyNumber() async throws {
        let failed = try await check("1")
        XCTAssertEqual(failed, [])
        XCTAssertEqual(Set(apple.requests.compactMap { $0.url?.path }), [uploadsPath, buildsPath], "both lists are read")
    }

    func testNumbersCompareAsNumbers() async throws {
        apple.on(buildsPath, .json(page(build("9"), build("1.9"), included: releaseJSON("1.2.0"))))
        try await check("10")
        try await check("9.0.1")
        for number in ["9", "9.0", "9.0.0", "09", "8", "8.99.99", "1.10"] {
            let text = await message { try await check(number) }
            XCTAssertTrue(text.contains("Nothing was uploaded."), text)
        }
        let same = await message { try await check("9") }
        XCTAssertTrue(same.contains("already has a build 9"), same)
        let lower = await message { try await check("8") }
        XCTAssertTrue(lower.contains("isn't higher"), lower)
    }

    func testUploadsStillOnTheirWayCount() async {
        for state in ["PROCESSING", "AWAITING_UPLOAD", "COMPLETE", "SOMETHING_NEW"] {
            apple.on(uploadsPath, .json(page(upload("7", state))))
            _ = await message { try await check("7") }
            _ = await message { try await check("6") }
        }
    }

    func testAFailedUploadsNumberCanBeUsedAgain() async throws {
        apple.on(uploadsPath, .json(page(upload("7", "FAILED", id: "old"), upload("9", "FAILED", id: "other"), upload("6", "COMPLETE", id: "six"))))
        let failed = try await check("7")
        XCTAssertEqual(failed, ["old"])
        // Unless it made a build after all, or a later upload with the number worked.
        apple.on(buildsPath, .json(page(build("7", "FAILED"), included: releaseJSON("1.2.0"))))
        _ = await message { try await check("7") }
        apple.on(buildsPath, .json(empty))
        apple.on(uploadsPath, .json(page(upload("7", "FAILED"), upload("7", "PROCESSING"))))
        _ = await message { try await check("7") }
    }

    func testOtherVersionsDoNotCount() async throws {
        apple.on(uploadsPath, .json(page(upload("50", "COMPLETE", version: "1.2.1"))))
        apple.on(buildsPath, .json(page(build("50", release: "r2"), included: releaseJSON("1.2.10", id: "r2"))))
        try await check("3")
        // 1.2 and 1.2.0 are the same version, and a build that doesn't say counts.
        apple.on(uploadsPath, .json(page(upload("50", "COMPLETE", version: "1.2"))))
        _ = await message { try await check("3") }
        apple.on(uploadsPath, .json(empty))
        apple.on(buildsPath, .json(page(build("50", release: "r2"))))
        _ = await message { try await check("3") }
    }

    func testLaterPagesAreRead() async {
        apple.on(buildsPath, .json(page(build("1"), included: releaseJSON("1.2.0"), next: "https://x/v1/builds?cursor=B")), .json(page(build("8"), included: releaseJSON("1.2.0"))))
        let text = await message { try await check("5") }
        XCTAssertTrue(text.contains("already has build 8"), text)
        apple.on(buildsPath, .json(page(meta: #", "meta": {"paging": {"limit": 200, "nextCursor": "C"}}"#)), .json(page(build("8"), included: releaseJSON("1.2.0"))))
        _ = await message { try await check("5") }
        XCTAssertTrue(apple.requests.last?.url?.absoluteString.hasSuffix("cursor=C") == true)
    }

    func testAnIncompleteListIsARefusal() async {
        for body in [page(next: "https://x/v1/builds?cursor=same"), page(next: "https://x/v1/builds?page=2")] {
            apple.on(buildsPath, .json(body))
            let text = await message { try await check("5") }
            XCTAssertTrue(text.contains("Nothing was uploaded."), text)
        }
    }

    func testNumbersThatCannotBeComparedAreARefusal() async {
        apple.on(buildsPath, .json(page(build("2026.1.2.3"), included: releaseJSON("1.2.0"))))
        _ = await message { try await check("5") }
        apple.on(buildsPath, .json(#"{"data": [{"type": "builds", "id": "b"}], "links": {}}"#))
        _ = await message { try await check("5") }
        for number in ["", "1.2.3.4", "1a", "-1", "1..2", "1.", "9999999999999999999999", "٣"] {
            _ = await message { try await check(number) }
        }
        for version in ["", "1.2-beta", "1.2&x=1"] { _ = await message { try await check("1", version: version) } }
    }

    func testAKeyThatCannotReadUploadsStillChecksBuilds() async throws {
        apple.on(uploadsPath, .status(403))
        try await check("3")
        XCTAssertEqual(apple.log.count, 1)
        apple.on(buildsPath, .json(page(build("3"), included: releaseJSON("1.2.0"))))
        _ = await message { try await check("3") }
        apple.on(buildsPath, .status(403))
        let text = await message { try await check("4") }
        XCTAssertTrue(text.contains("HTTP 403"), text)
    }

    func testAServerErrorIsAskedAgain() async throws {
        apple.on(uploadsPath, .status(500), .status(503), .json(empty))
        _ = try await check("7")
        XCTAssertEqual(apple.slept, [2, 5])
        XCTAssertEqual(apple.requests.map { $0.url?.path }, [uploadsPath, uploadsPath, uploadsPath, buildsPath])
        XCTAssertTrue(apple.requests.allSatisfy { $0.httpMethod == "GET" })
    }

    func testAServerErrorThatStaysNamesTheRequest() async {
        apple.on(buildsPath, .status(500, #"{"errors": [{"detail": "An unexpected error occurred."}]}"#))
        let text = await message { _ = try await self.check("7") }
        XCTAssertTrue(text.contains("HTTP 500 to GET \(buildsPath), and minirun asked 5 times. Apple said: An unexpected error occurred."), text)
        XCTAssertEqual(apple.slept, AppStoreConnect.retryDelays)
    }

    func testABrokenListOfUploadsStillChecksBuilds() async throws {
        apple.on(uploadsPath, .status(500, #"{"errors": [{"detail": "An unexpected error occurred."}]}"#))
        let failed = try await check("3")
        XCTAssertEqual(failed, [])
        XCTAssertEqual(apple.slept, AppStoreConnect.retryDelays, "only after asking again")
        XCTAssertEqual(apple.log.count, 1)
        XCTAssertTrue(apple.log[0].contains("HTTP 500 to GET \(uploadsPath), and minirun asked 5 times."), apple.log[0])
        // A finished build is still in the way, and with neither list nothing is sent.
        apple.on(buildsPath, .json(page(build("3"), included: releaseJSON("1.2.0"))))
        let taken = await message { try await check("3") }
        XCTAssertTrue(taken.contains("already has a build 3"), taken)
        apple.on(buildsPath, .status(500))
        let neither = await message { try await check("4") }
        XCTAssertTrue(neither.contains("Nothing was uploaded."), neither)
    }

    func testOnlyServerErrorsAreAskedAgain() async {
        for status in [401, 404, 429] {
            apple = FakeApple()
            apple.on(uploadsPath, .status(status))
            _ = await message { _ = try await self.check("7") }
            XCTAssertEqual(apple.requests.count, 1, "HTTP \(status)")
            XCTAssertEqual(apple.slept, [])
        }
    }

    func testNoAnswerIsARefusal() async {
        for answer: FakeApple.Answer in [.offline, .status(401), .status(404), .json("nope")] {
            apple.on(uploadsPath, answer)
            let text = await message { try await check("3") }
            XCTAssertTrue(text.contains("Nothing was uploaded."), text)
        }
    }
}

final class AppStoreConnectWaitTests: XCTestCase {
    private let apple = FakeApple()

    private func wait(ignoring: Set<String> = [], timeout: TimeInterval = 300, poll: TimeInterval = 30) async throws -> AppStoreConnect.Outcome {
        try await apple.client.waitForProcessing(
            appID: "1234567890", version: "1.2.0", build: "7", ignoring: ignoring, timeout: timeout, poll: poll,
            sleep: { self.apple.sleep($0) }, log: { self.apple.note($0) }
        )
    }

    func testFollowsAnUploadToTheEnd() async throws {
        apple.on(uploadsPath, .json(empty), .json(page(upload("7", "AWAITING_UPLOAD"))), .json(page(upload("7", "PROCESSING"))), .json(page(upload("7", "PROCESSING"))),
                 .json(page(upload("7", "COMPLETE", details: #", "errors": [], "warnings": [{"code": "90725", "description": "Old SDK"}], "infos": [{"description": "Hello"}]"#))))
        let outcome = try await wait()
        XCTAssertEqual(outcome, .complete(warnings: ["90725: Old SDK"]))
        XCTAssertEqual(apple.slept, [30, 30, 30, 30])
        XCTAssertEqual(apple.log, ["Build 7 of 1.2.0: not listed yet", "Build 7 of 1.2.0: waiting for the upload", "Build 7 of 1.2.0: processing", "Hello"], "one line per change")
    }

    func testAFailureHasApplesReasons() async throws {
        apple.on(uploadsPath, .json(page(upload("7", "FAILED", details: #", "errors": [{"code": "90189", "description": "Redundant\nupload"}, {"code": "1"}]"#))))
        var outcome = try await wait()
        XCTAssertEqual(outcome, .failed(errors: ["90189: Redundant upload", "1"]))
        apple.on(uploadsPath, .json(page(upload("7", "FAILED"))))
        outcome = try await wait()
        guard case .failed(let errors) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(errors.count, 1, "never an empty reason")
    }

    func testAnOldFailureIsNotTheNewUploads() async throws {
        let old = upload("7", "FAILED", id: "old")
        apple.on(uploadsPath, .json(page(old)), .json(page(old, upload("7", "PROCESSING", id: "new"))), .json(page(old, upload("7", "COMPLETE", id: "new", ascBuild: "asc-7"))))
        let outcome = try await wait(ignoring: ["old"])
        XCTAssertEqual(outcome, .complete(warnings: [], buildID: "asc-7"))
        apple.on(uploadsPath, .json(page(old, upload("7", "PROCESSING", id: "new"))))
        let pending = try await wait()
        XCTAssertEqual(pending, .stillProcessing(listed: true), "one under way outweighs an old failure")
    }

    func testOtherBuildsAreNotThisOne() async throws {
        apple.on(uploadsPath, .json(page(upload("70", "COMPLETE"), upload("7", "FAILED", version: "1.2.1"))))
        let outcome = try await wait()
        XCTAssertEqual(outcome, .stillProcessing(listed: false))
    }

    func testTheWaitEndsOnTime() async throws {
        apple.on(uploadsPath, .json(page(upload("7", "PROCESSING"))))
        var outcome = try await wait(timeout: 70)
        XCTAssertEqual(outcome, .stillProcessing(listed: true))
        XCTAssertEqual(apple.slept, [30, 30, 10])
        outcome = try await wait(timeout: 2, poll: 0)
        XCTAssertEqual(outcome, .stillProcessing(listed: true))
        XCTAssertEqual(apple.slept.suffix(2), [1, 1], "never a busy loop")
    }

    func testTroubleReachingAppleIsRiddenOut() async throws {
        apple.on(buildsPath, .status(503))
        apple.on(uploadsPath, .offline, .status(500), .status(503), .status(429), .json("<html>"), .json(page(upload("7", "COMPLETE"))))
        var outcome = try await wait()
        XCTAssertEqual(outcome, .complete(warnings: []))
        apple.on(uploadsPath, .offline)
        outcome = try await wait()
        XCTAssertEqual(outcome, .stillProcessing(listed: false))
    }

    func testABrokenListOfUploadsWatchesBuildsToo() async throws {
        apple.on(uploadsPath, .status(500))
        apple.on(buildsPath, .json(empty), .json(page(build("7", "PROCESSING"), included: releaseJSON("1.2.0"))), .json(page(build("7", "VALID"), included: releaseJSON("1.2.0"))))
        var outcome = try await wait()
        XCTAssertEqual(outcome, .complete(warnings: [], buildID: "b7"))
        XCTAssertEqual(apple.log.filter { $0.contains("isn't working") }.count, 1, "said once")
        // The uploads are still asked for, because only they have Apple's reasons.
        apple.on(uploadsPath, .status(500), .json(page(upload("7", "FAILED", details: #", "errors": [{"code": "90189"}]"#))))
        apple.on(buildsPath, .json(empty))
        outcome = try await wait()
        XCTAssertEqual(outcome, .failed(errors: ["90189"]))
    }

    func testARefusedKeyIsExplained() async {
        for status in [401, 404] {
            apple.on(uploadsPath, .status(status))
            let text = await message { _ = try await wait() }
            XCTAssertTrue(text.contains("HTTP \(status)") && text.contains("was uploaded") && text.contains("don't upload it again"), text)
        }
        XCTAssertEqual(apple.slept, [], "asking again wouldn't help")
        apple.on(uploadsPath, .status(403))
        apple.on(buildsPath, .status(403))
        let text = await message { _ = try await wait() }
        XCTAssertTrue(text.contains("HTTP 403"), text)
    }

    func testAKeyThatCannotReadUploadsWatchesBuilds() async throws {
        apple.on(uploadsPath, .status(403))
        apple.on(buildsPath, .json(empty), .json(page(build("7", "PROCESSING"), included: releaseJSON("1.2.0"))), .json(page(build("70"), build("7", "VALID"), included: releaseJSON("1.2.0"))))
        var outcome = try await wait()
        XCTAssertEqual(outcome, .complete(warnings: [], buildID: "b7"))
        XCTAssertEqual(apple.requests.filter { $0.url?.path == uploadsPath }.count, 1, "asked once")
        for state in ["FAILED", "INVALID"] {
            apple.on(buildsPath, .json(page(build("7", state), included: releaseJSON("1.2.0"))))
            outcome = try await wait()
            guard case .failed(let errors) = outcome else { return XCTFail("\(outcome)") }
            XCTAssertTrue(errors[0].contains(state))
        }
    }

    func testCancellingStopsTheWait() async {
        apple.on(uploadsPath, .json(page(upload("7", "PROCESSING"))))
        let client = apple.client
        let task = Task { try await client.waitForProcessing(appID: "1234567890", version: "1.2.0", build: "7") }
        while apple.requests.isEmpty { await Task.yield() }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("should have stopped")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
    }
}
