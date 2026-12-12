import XCTest

/// ホーム画面を下に引っ張っても、見出しの「Mask Me」が「新しく作る」に重ならないこと。
final class HomeHeaderUITests: XCTestCase {
    @MainActor
    func test_pullDown_keepsTitleAboveCreateButton() {
        let app = XCUIApplication()
        app.launchArguments = ["-didSeeOnboarding", "YES"]
        app.launch()
        let create = app.buttons["home.create"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        let title = app.navigationBars.staticTexts["Mask Me"]
        XCTAssertTrue(title.exists)

        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        // 引っ張ったまま少し止める（目視確認用の撮影をこの間に行える）。
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 6)
        XCTAssertLessThanOrEqual(title.frame.maxY, create.frame.minY)
        XCTAssertLessThan(title.frame.height, 30, "見出しは大きく伸びない")
    }
}
