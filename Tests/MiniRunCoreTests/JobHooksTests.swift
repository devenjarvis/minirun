import XCTest
@testable import MiniRunCore
@testable import MiniRunKit

final class JobHooksTests: XCTestCase {
    let hook = ControlProtocol.JobHook(stage: .newInstalled, udid: "U", bundleID: "b", app: "/a", data: "/d")

    func testWaitsForTheAnswerAndTakesOne() async throws {
        let hooks = JobHooks()
        for failure in [nil, "exit status 2."] as [String?] {
            async let answer = hooks.wait("/log", for: hook, poll: 0.01)
            while await hooks.waiting("/log") == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            let other = await hooks.resume("/other", failure: nil), first = await hooks.resume("/log", failure: failure), again = await hooks.resume("/log", failure: "late")
            XCTAssertEqual([other, first, again], [false, true, false])
            let got = try await answer
            XCTAssertEqual(got, failure)
        }
        let left = await hooks.waiting("/log")
        XCTAssertNil(left)
    }

    func testDoesNotWaitForever() async throws {
        let hooks = JobHooks()
        let answer = try await hooks.wait("/log", for: hook, limit: 0.05, poll: 0.01)
        XCTAssertNotNil(answer)
        let task = Task { try await hooks.wait("/log", for: self.hook) }
        task.cancel()
        let result = await task.result
        XCTAssertThrowsError(try result.get())
        let left = await hooks.waiting("/log")
        XCTAssertNil(left)
    }
}
