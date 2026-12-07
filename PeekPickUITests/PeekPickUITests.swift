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

    // MARK: 选择器（`-uiTestSeed` 喂一个三张文本候选的会话）

    /// 选中的规则是「点一次定格、同一张再点一次才生效」。这条在真机上最容易被改成
    /// 「点一下就回」——那样误触一次就把整条工作流的素材换掉了，而界面上看不出来。
    @MainActor
    func testFirstTapOnlyConfirmsSecondTapPicks() {
        let app = launchSeeded()
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '第一张'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "首帧就该是第一张")

        card.tap()
        // 定格：读屏标签里出现「已选中」。底部的提示文字挂在遮罩里、对读屏不可见，
        // 所以断言只能落在卡片自己的标签上。
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label CONTAINS '已选中'")).firstMatch
                .waitForExistence(timeout: 5),
            "第一次点按应当只定格"
        )
        XCTAssertTrue(card.exists, "定格之后用户还留在选择器里")

        card.tap()
        // 第二次点按才收口：卡片退场，屏幕落回空态，并留下「已交回…」这一句交代。
        // 这一句不是装饰——终态之后我们不再跳转任何 App（那会把从 Spotlight 或控制中心
        // 进来的用户送进一个他没在用的地方），所以「刚才那一下成没成」只能由它来说。
        XCTAssertTrue(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@", "已交回"))
                .firstMatch
                .waitForExistence(timeout: 10),
            "第二次点按应当交回结果"
        )
        XCTAssertFalse(app.scrollViews["候选项"].exists, "退场之后选择器不该还在")
    }

    /// 续加载必须是「滑到末尾自己加载」，不是一个按钮——mac 端就是滑到头就开始取下一批。
    /// 这条同时钉住两件事：尾卡在停稳后自己发起请求，以及界面上没有「还有更多」这个按钮。
    @MainActor
    func testTailCardLoadsNextBatchWithoutButton() {
        let app = launchSeeded()
        let pager = app.scrollViews["候选项"]
        XCTAssertTrue(pager.waitForExistence(timeout: 10))

        for _ in 0..<3 { pager.swipeLeft() }

        XCTAssertTrue(
            app.staticTexts["正在加载下一批…"].waitForExistence(timeout: 10),
            "滑到末尾应当自动进入加载态"
        )
        XCTAssertFalse(app.buttons["还有更多"].exists, "续加载不该是一个按钮")
        // 加载期间屏幕仍是选择器：调用方取下一批的这几秒，用户不该看到空页。
        XCTAssertFalse(app.staticTexts["Peek & Pick"].exists, "等下一批时不该退回空态")
    }

    /// 新一批到了必须**跳到它的第一张**。这条以前是白送的：那一轮屏幕先收成空态、
    /// 视图随之被销毁重建，`initialPage` 自然落在新卡上。现在屏幕留着（那一闪正是要消掉的），
    /// 于是这一跳成了要自己走的一步——漏掉的话，用户会一直盯着尾部那张「正在加载」的卡。
    @MainActor
    func testNewBatchJumpsToItsFirstCard() {
        let app = launchSeeded(resume: true)
        let pager = app.scrollViews["候选项"]
        XCTAssertTrue(pager.waitForExistence(timeout: 10))
        for _ in 0..<3 { pager.swipeLeft() }

        let fourth = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '第四张'")).firstMatch
        XCTAssertTrue(fourth.waitForExistence(timeout: 20), "新一批到达后应当滑到它的第一张")
        // 位置指示从顶栏搬回了卡片：顶栏整条撤掉之后，序号读在卡片自己的标签里。
        XCTAssertTrue(
            app.buttons.matching(NSPredicate(format: "label CONTAINS '第 4 项，共 5 项'"))
                .firstMatch.exists,
            "序号应当跟着走到第 4 项"
        )
    }

    /// 探针模式（`-exitProbeSystem`）是拿去真机做实验的，屏幕上必须真的出现读数：
    /// 侧载的包没有 Console 可看，这一行字就是那条实验唯一的输出。
    /// 所以这里按「2 秒窗口走完」的原文断言，改文案或改窗口都该让这条红。
    @MainActor
    func testProbeModeShowsVerdictOnScreen() {
        let app = XCUIApplication()
        app.launchArguments = ["-uiTestSeed", "-exitProbeSystem"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))

        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '第一张'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 10), "首帧就该是第一张")
        card.tap()
        card.tap()

        // 读数是判定，不是那句「已交回」——收尾话属于产品行为，实验里要它消失。
        let verdict = app.staticTexts
            .matching(NSPredicate(format: "label CONTAINS %@", "没被收走"))
            .firstMatch
        XCTAssertTrue(verdict.waitForExistence(timeout: 15), "探针应当把判定写到屏幕上")
        XCTAssertFalse(
            app.staticTexts
                .matching(NSPredicate(format: "label CONTAINS %@", "已交回"))
                .firstMatch.exists,
            "探针模式下不该出现收尾话"
        )
        XCTAssertFalse(app.scrollViews["候选项"].exists, "终态之后选择器不该还在")
    }

    @MainActor
    private func launchSeeded(resume: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = resume ? ["-uiTestSeed", "-uiTestSeedResume"] : ["-uiTestSeed"]
        app.launch()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 20))
        return app
    }
}
