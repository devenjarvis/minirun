import XCTest

final class TapTests: XCTestCase {
    @MainActor
    func testATapCounts() {
        let app = XCUIApplication()
        app.launch()
        app.buttons["tapButton"].tap()
        XCTAssertTrue(app.staticTexts["Taps: 1"].waitForExistence(timeout: 10))
    }
}

/// For the smoke test, which wants to see the screen it failed on. Run it by name.
final class FailsOnPurpose: XCTestCase {
    @MainActor
    func testFails() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        app.buttons["tapButton"].tap()
        app.buttons["tapButton"].tap()
        XCTAssertTrue(app.staticTexts["Taps: 9"].waitForExistence(timeout: 2), "failed on purpose")
    }
}
