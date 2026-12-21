import XCTest

final class GestureTests: XCTestCase {
    @MainActor
    func testUsageHistory() {
        let app = XCUIApplication()
        app.launchArguments = ["--usage-test"]
        app.launch()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "codex")).firstMatch.waitForExistence(timeout: 10))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.48)).tap()
        XCTAssertTrue(app.buttons["Show All"].waitForExistence(timeout: 3))
        app.buttons["Show All"].tap()
        app.buttons["10 Days"].tap()
        app.buttons["Est. Energy"].tap()
        let warning = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Energy unavailable")).firstMatch
        XCTAssertTrue(warning.waitForExistence(timeout: 5))
        app.swipeUp()
        let record = app.switches["Record Usage"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 3))
        let initial = record.value as? String
        // The accessibility frame spans the row. Tap the actual switch.
        for expected in [initial == "1" ? "0" : "1", initial!] {
            record.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", expected), object: record)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 3), .completed)
        }
        app.buttons["Clear History"].tap()
        app.buttons["Delete All Usage Data"].tap()
        XCTAssertTrue(app.staticTexts["No recorded CPU time in this period."].waitForExistence(timeout: 5))
    }

    #if !ISH_TERMINAL_BASELINE
    @MainActor
    func testCodexFlickScrollsFartherThanSlowDrag() async throws {
        let app = XCUIApplication()
        app.launchArguments = ["--gesture-test", "--codex-scroll"]
        app.launch()
        let counter = app.staticTexts["Ready"]
        XCTAssertTrue(counter.waitForExistence(timeout: 10))
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
        func drag(speed: CGFloat) async throws -> Int {
            start.press(forDuration: 0.04, thenDragTo: end, withVelocity: XCUIGestureVelocity(rawValue: speed),
                        thenHoldForDuration: 0)
            // Include the entire deceleration after lift.
            try await Task.sleep(for: .milliseconds(450))
            return try XCTUnwrap((counter.value as? String).flatMap(Int.init))
        }
        let slow = try await drag(speed: 300)
        let fast = try await drag(speed: 2200) - slow
        XCTAssertGreaterThan(slow, 0)
        XCTAssertGreaterThan(fast, slow)
    }

    @MainActor
    func testMouseClickAwayFromCursorKeepsKeyboard() {
        checkKeyboardStaysOpen("--mouse-test")
    }

    @MainActor
    func testAgentPromptWithoutMouseTrackingKeepsKeyboard() {
        checkKeyboardStaysOpen("--agent-prompt")
    }

    @MainActor
    private func checkKeyboardStaysOpen(_ mode: String) {
        let app = XCUIApplication()
        app.launchArguments = ["--gesture-test", mode]
        app.launch()
        XCTAssertTrue(app.staticTexts["Ready"].waitForExistence(timeout: 10))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)).tap()
        XCTAssertTrue(app.staticTexts["Opened"].waitForExistence(timeout: 3))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.35)).tap()
        XCTAssertTrue(app.staticTexts["Keep keyboard"].waitForExistence(timeout: 3))
    }
    #endif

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
