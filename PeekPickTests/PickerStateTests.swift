import Foundation
import Testing

import PeekPickCore

@testable import PeekPick

@MainActor
@Suite("卡片流形态")
struct PickerStateTests {

    private func presented(
        count: Int,
        hasMore: Bool = false,
        focused: Int = 0,
        onTail: Bool = false,
        title: String? = nil,
        awaiting: Bool = false
    ) -> SessionStore.Presented {
        SessionStore.Presented(
            sessionKey: "会话-测试",
            candidates: CandidateBatch.build(rawItems: (0..<count).map { "https://example.com/\($0 + 1).jpg" }),
            hasMore: hasMore,
            title: title,
            focusedIndex: focused,
            isOnTailCard: onTail,
            isAwaitingNextBatch: awaiting
        )
    }

    // MARK: 形态

    @Test("12 项、无续加载 → 首帧在第 1 项，指示「1 / 12」，尾卡是静态提示")
    func basicLayout() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.pages.count == 13)
        #expect(layout.pages.first == .candidate(0))
        #expect(layout.pages.last == .tail)
        #expect(layout.initialPage == .candidate(0))
        #expect(layout.positionText == "1 / 12")
        #expect(layout.tailKind == .exhausted)
    }

    @Test("声明还有更多 → 指示不变，尾卡是可续加载的那一张")
    func hasMoreLayout() {
        let layout = PickerLayout(presented: presented(count: 12, hasMore: true))
        // 「还有更多」不写进位置指示：那是调用方的语义，用户读不懂也不需要读。
        #expect(layout.positionText == "1 / 12")
        #expect(layout.tailKind == .more)
    }

    @Test("1 项 → 只有一张卡加尾卡，首帧停在第 1 项（尾部哨兵的首帧误判是这个 bug 的经典形态）")
    func singleItem() {
        let layout = PickerLayout(presented: presented(count: 1))
        #expect(layout.pages == [.candidate(0), .tail])
        #expect(layout.initialPage == .candidate(0))
        #expect(layout.positionText == "1 / 1")
    }

    @Test("从第 5 项重进同一会话 → 首帧落在第 5 项，不是第 1 项（AE7）")
    func resumesAtFocus() {
        let layout = PickerLayout(presented: presented(count: 12, focused: 4))
        #expect(layout.initialPage == .candidate(4))
        #expect(layout.positionText == "5 / 12")
    }

    @Test("停在尾部状态卡 → 首帧在尾卡，指示仍是「12 / 12」，不清空也不跳成 13（R9）")
    func tailCardKeepsPosition() {
        let layout = PickerLayout(presented: presented(count: 12, focused: 11, onTail: true))
        #expect(layout.initialPage == .tail)
        #expect(layout.positionText == "12 / 12")
        #expect(layout.positionText != "13 / 12")
        // 尾卡不占序号：页里没有第 13 张候选。
        #expect(layout.pages.filter { $0 == .candidate(12) }.isEmpty)
    }

    @Test("标题原样透传，没给就是空（不代填名称为标题，AE13）")
    func titlePassesThrough() {
        #expect(PickerLayout(presented: presented(count: 3, title: "选一张壁纸")).title == "选一张壁纸")
        #expect(PickerLayout(presented: presented(count: 3)).title == nil)
    }

    @Test("焦点越界被夹回最后一张")
    func focusIsClamped() {
        let layout = PickerLayout(presented: presented(count: 5, focused: 99))
        #expect(layout.initialPage == .candidate(4))
    }

    @Test(
        "位置指示的朗读标签说清「在第几项」与「共多少」",
        arguments: [
            (false, "第 5 项，共 12 项"),
            (true, "第 5 项，已加载 12 项，还有更多")
        ]
    )
    func positionAccessibilityLabel(hasMore: Bool, expected: String) {
        let layout = PickerLayout(presented: presented(count: 12, hasMore: hasMore, focused: 4))
        #expect(layout.positionAccessibilityLabel == expected)
    }

    // MARK: 交互

    private func storeWithSession(count: Int, hasMore: Bool = false) -> (SessionStore, UUID) {
        let store = SessionStore()
        let candidates = CandidateBatch.build(rawItems: (1...count).map { "https://example.com/\($0).jpg" })
        guard case .presenting(let token) = store.install(
            SessionStore.BatchRequest(candidates: candidates, sessionIdentifier: "", hasMore: hasMore, title: nil)
        ) else {
            Issue.record("安装应当呈现")
            return (store, UUID())
        }
        return (store, token)
    }

    @Test("选中第 3 项 → 结果带内容与两项序号，屏幕回到空态")
    func pickingSettles() async {
        let (store, token) = storeWithSession(count: 12)
        let waiting = Task { await store.waitForSelection(token: token) }

        let accepted = store.pick(candidateIndex: 2)
        #expect(accepted)
        #expect(store.presented == nil)

        let outcome = await waiting.value
        guard case .picked(let selection) = outcome else {
            Issue.record("应当返回选中结果，实际是 \(outcome)")
            return
        }
        #expect(selection.content == "https://example.com/3.jpg")
        #expect(selection.sessionOrdinal == 3)
        #expect(selection.batchOrdinal == 3)
    }

    @Test("连点两次「选中」→ 第二次无效，等待方只被放行一次")
    func doubleTapPicksOnce() async {
        let (store, token) = storeWithSession(count: 12)
        let waiting = Task { await store.waitForSelection(token: token) }

        #expect(store.pick(candidateIndex: 0))
        #expect(store.pick(candidateIndex: 1) == false)

        let outcome = await waiting.value
        guard case .picked(let selection) = outcome else {
            Issue.record("应当返回选中结果，实际是 \(outcome)")
            return
        }
        // 第一次点击的那一项，不是第二次的。
        #expect(selection.sessionOrdinal == 1)
    }

    @Test("尾部请求 → 返回需要下一批，且连点两次只返回一次")
    func tailRequestsMoreOnce() async {
        let (store, token) = storeWithSession(count: 12, hasMore: true)
        let waiting = Task { await store.waitForSelection(token: token) }
        let key = store.presented!.sessionKey

        #expect(store.requestMoreFromTail())
        #expect(store.requestMoreFromTail() == false)
        // 屏幕不交出去：调用方正在取下一批，用户该看着尾部那张在转圈的卡。
        #expect(store.presented?.isAwaitingNextBatch == true)

        let outcome = await waiting.value
        guard case .needsMore(let sessionID) = outcome else {
            Issue.record("应当返回需要下一批，实际是 \(outcome)")
            return
        }
        #expect(sessionID == key)
        // 会话留着：用同一标识再来一次，候选会从第 13 项接着排。
        guard case .presenting = store.install(
            SessionStore.BatchRequest(
                candidates: CandidateBatch.build(rawItems: ["https://example.com/13.jpg"], startingOrdinal: 13),
                sessionIdentifier: sessionID,
                hasMore: false,
                title: nil
            )
        ) else {
            Issue.record("续加载应当再次呈现")
            return
        }
        #expect(store.presented?.candidates.count == 13)
        #expect(store.presented?.candidates.last?.id == 13)
    }

    @Test("顶栏取消 → 取消原因是用取消，屏幕回到空态")
    func cancelSettles() async {
        let (store, token) = storeWithSession(count: 12)
        let waiting = Task { await store.waitForSelection(token: token) }

        store.cancelByUser()
        #expect(store.presented == nil)

        let outcome = await waiting.value
        #expect(outcome == .cancelled(.userCancelled))
    }

    // MARK: 容器级翻页

    /// KTD7 放弃 `TabView(.page)` 之后，容器级「上一张 / 下一张」要自己补。
    /// 补的时候最容易漏的就是从尾部状态卡往回走这一格——漏了，读屏用户滑到末尾
    /// 就再也回不到最后一张候选，只能逐卡拉焦点过去。
    @Test("从尾部状态卡按「上一张」回到最后一张候选")
    func steppingBackFromTail() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.page(steppingFrom: .tail, by: -1) == .candidate(11))
        // 尾卡已经是最末一格，「下一张」原地不动。
        #expect(layout.page(steppingFrom: .tail, by: 1) == nil)
    }

    @Test("最后一张候选再「下一张」进入尾部状态卡，不是原地不动")
    func steppingForwardIntoTail() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.page(steppingFrom: .candidate(11), by: 1) == .tail)
        #expect(layout.page(steppingFrom: .candidate(5), by: 1) == .candidate(6))
    }

    @Test("两端越界时原地不动")
    func steppingStopsAtEnds() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.page(steppingFrom: .candidate(0), by: -1) == nil)
        #expect(layout.page(steppingFrom: .candidate(6), by: 0) == nil)
    }

    /// 空批次不会呈现选择器，但布局仍要能算出来且不越界（尾卡是唯一一页）。
    @Test("没有候选项时尾卡上翻页原地不动")
    func steppingWithNoCandidates() {
        let layout = PickerLayout(presented: presented(count: 0))
        #expect(layout.page(steppingFrom: .tail, by: -1) == nil)
        #expect(layout.page(steppingFrom: .tail, by: 1) == nil)
    }
}
