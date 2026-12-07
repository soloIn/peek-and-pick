import XCTest

final class PeekPickUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    /// 直接打开 App 只看到空态，没有任何可点入口（R14，清单 c 项）。
    ///
    /// 断言必须正面落在空态本身。只否定某一个控件时，
    /// 白屏、卡在启动、或者渲染出一个恰好没有该控件的选择器，测试一样通过——
    /// 而这是 R14 唯一的自动化证据。
    /// 只给这一条用例加 `@MainActor`：`XCUIApplication` 的构造与 `launch()` 都是主线程隔离的，
    /// 而给整个类加会和 `setUpWithError` 的 nonisolated 签名冲突。
    @MainActor
    func testLaunchWithoutInvocationShowsEmptyState() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        // 空态把三段文字合并成一个无障碍元素（`.accessibilityElement(children: .combine)`），
        // 所以不能按「等于这段文案」去找，用包含匹配同时覆盖合并与未合并两种形态。
        let emptyHint = app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", "在快捷指令中调用「预览并选择」"))
            .firstMatch
        XCTAssertTrue(emptyHint.waitForExistence(timeout: 5), "直接打开 App 应当显示空态文案")
        // 空态不该出现任何属于选择器或确认态的控件。
        XCTAssertFalse(app.staticTexts["已无更多"].exists)
        XCTAssertFalse(app.staticTexts["正在加载下一批…"].exists)
        XCTAssertFalse(app.staticTexts["再点一次返回快捷指令"].exists)
        XCTAssertFalse(app.buttons["取消"].exists)
    }
}
