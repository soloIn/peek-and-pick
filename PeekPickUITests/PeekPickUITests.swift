import XCTest

final class PeekPickUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 直接打开 App 只看到空态，没有任何可点入口（R14，清单 c 项）。
    func testLaunchWithoutInvocationShowsEmptyState() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        XCTAssertFalse(app.buttons["还有更多"].exists)
    }
}
