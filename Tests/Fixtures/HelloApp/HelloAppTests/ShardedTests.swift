import Testing
import XCTest

// One of each kind of test, for the smoke test to split over two simulators: none may be lost.

/// Its name isn't its type's, which is what -only-testing goes by.
@Suite("A suite by another name")
struct NamedSuite {
    @Test("By another name too") func named() {}
    @Test(arguments: [1, 2, 3]) func each(number: Int) { #expect(number > 0) }
    @Test(.disabled("so it's skipped")) func off() {}

    @Suite struct Inner {
        @Test func deep() {}
    }
}

/// Long enough beside the others to be split.
@Suite struct SlowSuite {
    @Test func first() async throws { try await Task.sleep(for: .seconds(12)) }
    @Test func second() async throws { try await Task.sleep(for: .seconds(12)) }
}

@Test func outsideAnySuite() {}

final class OldStyleTests: XCTestCase {
    func testOne() {}
    func testTwo() {}
}
