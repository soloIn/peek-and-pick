import Foundation
import Testing
import PeekPickCore
@testable import PeekPick

@MainActor
@Suite("会话表与收口")
struct SessionStoreTests {

    private func request(
        count: Int,
        session: String = "",
        hasMore: Bool = false,
        title: String? = nil,
        startingOrdinal: Int = 1
    ) -> SessionStore.BatchRequest {
        let items = (1...max(count, 1)).map { "https://example.com/\($0).jpg" }
        let candidates = count == 0
            ? []
            : CandidateBatch.build(rawItems: items, startingOrdinal: startingOrdinal)
        return SessionStore.BatchRequest(
            candidates: candidates,
            sessionIdentifier: session,
            hasMore: hasMore,
            title: title
        )
    }

    @Test("新调用带 5 项 → 会话可见，首项序号为 1")
    func freshInstallPresentsFirstItem() {
        let store = SessionStore()
        let install = store.install(request(count: 5))
        guard case .presenting = install else {
            Issue.record("应当进入呈现态，实际是 \(install)")
            return
        }
        #expect(store.presented?.candidates.count == 5)
        #expect(store.presented?.currentOrdinal == 1)
        #expect(store.presented?.hasMore == false)
    }

    @Test("先装会话再请求前台：视图第一次求值就读到会话（KTD3）")
    func sessionVisibleBeforeForegroundRequest() {
        let store = SessionStore()
        _ = store.install(request(count: 3))
        // 意图此刻还没 await 前台请求，视图已经能读到非 nil 的快照。
        #expect(store.presented != nil)
    }

    @Test("同一会话追加 5 项 → 候选变 10 项、停留序号不变（AE7）")
    func appendKeepsFocus() async {
        let store = SessionStore()
        guard case .presenting(let firstToken) = store.install(request(count: 5)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        store.updateFocus(candidateIndex: 2, isOnTailCard: false)
        _ = store.settleAsNeedsMore(token: firstToken)

        guard case .presenting = store.install(request(count: 5, session: key)) else {
            Issue.record("续加载应当再次呈现")
            return
        }
        #expect(store.presented?.candidates.count == 10)
        #expect(store.presented?.focusedIndex == 2)
        #expect(store.presented?.candidates.last?.id == 10)
    }

    @Test("同一会话追加空批次 → 标记已无更多，候选仍是 10 项（AE10）")
    func emptyBatchMarksExhausted() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 5, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        _ = store.settleAsNeedsMore(token: token)
        guard case .presenting(let secondToken) = store.install(request(count: 5, session: key, hasMore: true)) else {
            Issue.record("第二轮应当呈现")
            return
        }
        _ = store.settleAsNeedsMore(token: secondToken)
        // 第三轮：空批次。已加载的卡片保留，只是不再声明还有更多。
        _ = store.install(request(count: 0, session: key))
        #expect(store.presented?.candidates.count == 10)
        #expect(store.presented?.hasMore == false)
    }

    @Test("首次调用 0 项 → 取消、原因初始为空、不呈现（AE12）")
    func emptyInitialBatchSettlesImmediately() {
        let store = SessionStore()
        guard case .immediate(let outcome) = store.install(request(count: 0)) else {
            Issue.record("空初始批次不该呈现")
            return
        }
        #expect(outcome == .cancelled(.emptyInitialBatch))
        #expect(store.presented == nil)
    }

    @Test("传入不存在的会话标识 → 取消、未知会话、不呈现、也不新建会话（AE11）")
    func unknownSessionSettlesSilently() {
        let store = SessionStore()
        guard case .immediate(let outcome) = store.install(request(count: 3, session: "不存在的标识")) else {
            Issue.record("未知会话不该呈现")
            return
        }
        #expect(outcome == .cancelled(.unknownSession))
        #expect(store.presented == nil)
        // 没有新建会话：同一个未知标识再来一次，仍然是未知会话。
        #expect(store.install(request(count: 3, session: "不存在的标识")) == .immediate(.cancelled(.unknownSession)))
    }

    @Test("会话开着时来一个新调用 → 旧调用以「被抢占」返回且只返回一次")
    func newSessionPreemptsOld() async {
        let store = SessionStore()
        guard case .presenting(let oldToken) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let oldValue = Task { await store.waitForSelection(token: oldToken) }
        _ = store.install(request(count: 4))
        let outcome = await oldValue.value
        #expect(outcome == .cancelled(.superseded))
        #expect(store.presented?.candidates.count == 4)
        // 再撤一次不该有任何效果。
        #expect(store.settleAsCancelled(token: oldToken, reason: .userCancelled) == false)
    }

    @Test("计时到期 → 取消、原因等待超时（AE14 的第一条路径）")
    func inactivityTimeoutSettles() async {
        let store = SessionStore()
        store.idleTimeout = .milliseconds(20)
        // 超时也走退场，这里只关心它退完之后的样子，所以把退场压到最短。
        store.dismissalDuration = .milliseconds(1)
        // 上台前是计时的前提：KTD11 量的是「前台无交互」，不是「已安装」。
        store.applicationDidBecomeActive()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let outcome = await store.waitForSelection(token: token)
        #expect(outcome == .cancelled(.timedOut))
        await waitUntil { store.presented == nil }
    }

    /// 安装发生在 `continueInForeground` 之前，用户还停在系统确认弹窗上。
    /// 那段时间若被计入超时预算，用户 40 秒后才点「打开」就会看到空态，
    /// 调用方拿到「等待超时」——而他从没看见过一张卡。
    @Test("还没上台前就不计时：安装后干等不会超时")
    func timerDoesNotRunBeforeForeground() async {
        let store = SessionStore()
        store.idleTimeout = .milliseconds(20)
        store.dismissalDuration = .milliseconds(1)
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(store.presented != nil, "上台前不该走表")
        // 上台前之后才开始算。
        store.applicationDidBecomeActive()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(store.presented == nil, "上台前之后应当开始计时")
        _ = store.settleAsCancelled(token: token, reason: .userCancelled)
    }

    @Test("用户有动作会重置计时")
    func interactionPostponesTimeout() async {
        let store = SessionStore()
        store.idleTimeout = .milliseconds(60)
        store.applicationDidBecomeActive()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        try? await Task.sleep(for: .milliseconds(40))
        store.noteInteraction()
        try? await Task.sleep(for: .milliseconds(40))
        // 若计时没被重置，这里已经收口了。
        #expect(store.presented != nil)
        _ = store.settleAsCancelled(token: token, reason: .userCancelled)
    }

    /// 用户在确认屏上读大图/长文本，屏幕上没有任何可滚动的东西，
    /// 这不是「无交互」——挂起期间不许收口，退场后计时才恢复。
    @Test("确认屏挂起期间不计时，退场后恢复")
    func confirmSheetSuspendsTimer() async {
        let store = SessionStore()
        store.idleTimeout = .milliseconds(40)
        store.dismissalDuration = .milliseconds(1)
        store.applicationDidBecomeActive()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        store.suspendIdleTimer()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.presented != nil, "挂起期间不该收口")

        store.resumeIdleTimer()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(store.presented == nil, "退场后应当重新开始计时")
        _ = store.settleAsCancelled(token: token, reason: .userCancelled)
    }

    @Test("离开前台只停表，不收口")
    func resigningActiveOnlyStopsTimer() async {
        let store = SessionStore()
        store.idleTimeout = .milliseconds(20)
        store.applicationDidBecomeActive()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        store.applicationWillResignActive()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(store.presented != nil, "inactive 不是后台，不该收口")
        _ = store.settleAsCancelled(token: token, reason: .userCancelled)
    }

    @Test("转入后台即收口（AE14 的第二条路径）")
    func backgroundSettles() async {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let waiting = Task { await store.waitForSelection(token: token) }
        store.applicationDidEnterBackground()
        let outcome = await waiting.value
        #expect(outcome == .cancelled(.systemCancelled))
        #expect(store.presented == nil)
    }

    @Test("返回「需要下一批」→ 选择器留在屏幕上等，会话仍能续上原位")
    func needsMoreKeepsSessionOnScreen() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        _ = store.settleAsNeedsMore(token: token)
        // 屏幕不交出去：调用方正在取下一批，那几秒里用户该看着尾部那张转圈的卡。
        #expect(store.presented?.isAwaitingNextBatch == true)
        #expect(store.presented?.candidates.count == 3)
        // 会话本身也在，所以下一轮还能续上原位而不是从第 1 项重开。
        #expect(store.install(request(count: 2, session: key)).isPresenting)
        #expect(store.presented?.candidates.count == 5)
        #expect(store.presented?.isAwaitingNextBatch == false)
    }

    @Test("等下一批时点取消 → 会话作废，调用方随后按未知会话被拒")
    func cancelWhileAwaitingDropsSession() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        _ = store.settleAsNeedsMore(token: token)

        store.cancelByUser()

        #expect(store.presented == nil)
        #expect(store.install(request(count: 2, session: key)) == .immediate(.cancelled(.unknownSession)))
    }

    @Test("等下一批时退到后台 → 会话丢掉，不留僵尸选择器（R14）")
    func backgroundWhileAwaitingDropsSession() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        _ = store.settleAsNeedsMore(token: token)
        store.applicationDidEnterBackground()
        #expect(store.presented == nil)
    }

    // MARK: 交还前台

    /// 轮询到条件成立为止。整个套件并行跑，主 actor 上挤着几十个测试，
    /// 固定 sleep 在这里只是碰运气——已经见过 60 毫秒不够的时候。
    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: 退场

    /// 结果与界面是分开的两件事：句柄在收口那一刻就恢复了、结果已经交给调用方，
    /// 而屏幕还要再留一会儿把退场走完。少了这一段，用户看到的是「画面突然没了」。
    @Test("选中之后先退场，退完才回空态")
    func pickDismissesBeforeEmptying() async {
        let store = SessionStore()
        store.dismissalDuration = .milliseconds(20)
        // 退场只在人看得见的时候发生：不在台前时屏幕直接交回空态。
        store.applicationDidBecomeActive()
        _ = store.install(request(count: 3))

        #expect(store.pick(candidateIndex: 1))
        #expect(store.dismissal == .picked)
        // 退场期间视图必须还在，否则没有东西可以动。
        #expect(store.presented != nil)

        await waitUntil { store.presented == nil }
        #expect(store.dismissal == nil)
        // 「已交回…」这句属于上一轮，空态上还得留着——那是退场之后唯一的交代。
        #expect(store.settledNote == "已交回选择结果")
    }

    @Test("取消也退场：取消同样是一次结束")
    func cancelDismisses() async {
        let store = SessionStore()
        store.dismissalDuration = .milliseconds(20)
        // 退场只在人看得见的时候发生：不在台前时屏幕直接交回空态。
        store.applicationDidBecomeActive()
        _ = store.install(request(count: 3))

        store.cancelByUser()
        #expect(store.dismissal == .cancelled)
        #expect(store.settledNote == "已交回：已取消")
        await waitUntil { store.presented == nil }
    }

    /// 实验分支：终态之后屏幕立刻腾空、不画退场、只留一行读数。
    ///
    /// 这一条钉的不是产品行为，是实验本身成立的条件——留着收尾卡或半秒动画，
    /// 测到的就永远是我们的界面，而不是「系统会不会把前台还回去」。
    /// 三条判定也一并走完：一条永远不出现的结论，等于没做实验。
    /// 两段断言必须挤在同一条表里：探针的结果是进程级的，拆成两条并行跑会互相作废。
    @Test("探针模式：终态后立刻腾空，三条判定都接得上")
    func probeReleasesScreenImmediately() async {
        SystemExitProbe.waitTimeout = .milliseconds(40)
        defer {
            SystemExitProbe.waitTimeout = .seconds(2)
            SystemExitProbe.reset()
        }
        let store = SessionStore()
        store.systemExitProbeOverride = true
        // 若错走了退场分支，这个时长会把测试拖住，断言也就不可能成立。
        store.dismissalDuration = .seconds(5)
        store.applicationDidBecomeActive()
        _ = store.install(request(count: 3))

        #expect(store.pick(candidateIndex: 1))
        #expect(store.presented == nil, "探针模式下屏幕立刻腾空")
        #expect(store.dismissal == nil, "不画退场动画")
        // 收尾话不再出现——它属于产品行为，会把「系统接管了没有」这个问题盖住。
        // 留下的只有一行实验读数。
        #expect(store.settledNote?.hasPrefix("探针") == true, "只留一行实验读数")
        #expect(store.settledNote?.contains("已交回") == false, "不留收尾话")

        // 这条表里没人接手（模拟器没有调用方），所以等到的是「没接管」。
        await waitUntil { SystemExitProbe.lastVerdict != nil }
        #expect(SystemExitProbe.lastVerdict == "systemDidNotTakeOver")
        // 判定要真的落到屏幕上：侧载的包看不了 Console，这是唯一的读法。
        #expect(store.settledNote == SystemExitProbe.displayText(for: "systemDidNotTakeOver"))

        // 另外两条判定分别挂在前后台与新一轮调用上。接不上，真机上系统明明把我们
        // 收走了，日志也会说「没接管」——结论就会反着读。
        SystemExitProbe.arm()
        store.applicationDidEnterBackground()
        #expect(SystemExitProbe.lastVerdict == "systemTookOver")

        SystemExitProbe.arm()
        SystemExitProbe.noteNewRound()
        #expect(SystemExitProbe.lastVerdict == "systemReused")
    }

    @Test("「需要下一批」不退场：用户还站在这一批图的末尾")
    func needsMoreKeepsScreen() async {
        let store = SessionStore()
        store.dismissalDuration = .milliseconds(1)
        guard case .presenting(let token) = store.install(request(count: 3, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        _ = store.settleAsNeedsMore(token: token)
        try? await Task.sleep(for: .milliseconds(60))

        #expect(store.dismissal == nil)
        #expect(store.presented?.isAwaitingNextBatch == true)
        #expect(store.settledNote == nil)
    }

    /// 退场是一次「旧屏幕离开」的承诺。新调用进来时必须作废：
    /// 否则新会话会被一张还在飞走的旧卡片挡着，随后还得被清一次。
    @Test("退场期间新调用到来：退场作废，旧屏幕不再收走新屏幕")
    func installCancelsDismissal() async {
        let store = SessionStore()
        store.dismissalDuration = .milliseconds(80)
        store.applicationDidBecomeActive()
        _ = store.install(request(count: 3))
        #expect(store.pick(candidateIndex: 0))
        #expect(store.dismissal == .picked)

        #expect(store.install(request(count: 2)).isPresenting)
        #expect(store.dismissal == nil)
        #expect(store.settledNote == nil)

        // 过了原来那个时间点，新一轮的屏幕也不该被收走。
        try? await Task.sleep(for: .milliseconds(140))
        #expect(store.presented != nil)
    }

    @Test("同一会话被恢复两次（模拟重复点击）→ 第二次无效，不崩溃")
    func doubleSettleIsNoOp() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        #expect(store.settleAsPicked(token: token, index: 0) == true)
        #expect(store.settleAsPicked(token: token, index: 0) == false)
        #expect(store.settleAsCancelled(token: token, reason: .userCancelled) == false)
    }

    @Test("选中回传内容、两道序号与透传标识（R12）")
    func pickCarriesBothOrdinals() async {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 12)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let waiting = Task { await store.waitForSelection(token: token) }
        _ = store.settleAsPicked(token: token, index: 7)
        guard case .picked(let selection) = await waiting.value else {
            Issue.record("应当返回选中")
            return
        }
        #expect(selection.sessionOrdinal == 8)
        #expect(selection.batchOrdinal == 8)
        #expect(selection.content == "https://example.com/8.jpg")
        #expect(selection.passthroughID == "https://example.com/8.jpg")
    }

    @Test("选区落在上一批时批次内序号为空")
    func earlierBatchHasNilBatchOrdinal() async {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 5)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        _ = store.settleAsNeedsMore(token: token)
        guard case .presenting(let secondToken) = store.install(request(count: 5, session: key)) else {
            Issue.record("第二轮应当呈现")
            return
        }
        let waiting = Task { await store.waitForSelection(token: secondToken) }
        _ = store.settleAsPicked(token: secondToken, index: 2)
        guard case .picked(let selection) = await waiting.value else {
            Issue.record("应当返回选中")
            return
        }
        #expect(selection.sessionOrdinal == 3)
        #expect(selection.batchOrdinal == nil)
    }

    @Test("站在尾部状态卡上按「还有更多」→ 下一轮落在追加后的第一张新卡")
    func tailCardFocusLandsOnFirstNewCandidate() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 5, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        store.updateFocus(candidateIndex: nil, isOnTailCard: true)
        _ = store.settleAsNeedsMore(token: token)
        _ = store.install(request(count: 3, session: key))
        #expect(store.presented?.focusedIndex == 5)
        #expect(store.presented?.isOnTailCard == false)
    }

    @Test("停在候选卡上按「还有更多」→ 落回原卡")
    func candidateFocusIsPreserved() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 5, hasMore: true)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        store.updateFocus(candidateIndex: 3, isOnTailCard: false)
        _ = store.settleAsNeedsMore(token: token)
        _ = store.install(request(count: 3, session: key))
        #expect(store.presented?.focusedIndex == 3)
    }

    @Test("同一会话标识连续两次调用 → 前一次的句柄被显式恢复")
    func duplicateInvocationResumesPreviousHandle() async {
        let store = SessionStore()
        guard case .presenting(let firstToken) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let key = store.presented!.sessionKey
        let waiting = Task { await store.waitForSelection(token: firstToken) }
        // 同一个标识再来一次，此时上一轮还挂着。
        guard case .presenting = store.install(request(count: 2, session: key)) else {
            Issue.record("重复调用应当呈现")
            return
        }
        let outcome = await waiting.value
        #expect(outcome == .cancelled(.superseded))
    }

    @Test("intent 任务被取消 → 以「被系统取消」收口，句柄不残留")
    func taskCancellationSettles() async {
        let store = SessionStore()
        store.idleTimeout = .seconds(30)
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        let waiting = Task { await store.waitForSelection(token: token) }
        try? await Task.sleep(for: .milliseconds(10))
        waiting.cancel()
        let outcome = await waiting.value
        #expect(outcome == .cancelled(.systemCancelled))
        #expect(store.presented == nil)
    }

    @Test("请求转入前台失败 → 以「无法转入前台」返回，会话不留在屏幕上")
    func foregroundFailureSettles() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("首次安装应当呈现")
            return
        }
        #expect(store.settleAsCancelled(token: token, reason: .foregroundUnavailable))
        #expect(store.presented == nil)
    }
}

private extension SessionStore.InstallResult {
    var isPresenting: Bool {
        if case .presenting = self { return true }
        return false
    }
}
