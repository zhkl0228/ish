import XCTest

final class GestureTests: XCTestCase {
    @MainActor
    func testTapAndScroll() {
        let app = XCUIApplication()
        app.launchArguments = ["--gesture-test"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Ready"].waitForExistence(timeout: 10))
        XCTAssertTrue(["Ready 1337 #000 dark", "Ready 1337 #fff light"].contains(app.staticTexts["Ready"].label))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap()
        XCTAssertTrue(app.staticTexts["Keyboard"].waitForExistence(timeout: 3))
        app.swipeDown(velocity: .fast)
        XCTAssertTrue(app.staticTexts["History"].waitForExistence(timeout: 5))
    }
}
