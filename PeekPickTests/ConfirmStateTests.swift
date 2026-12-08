import Foundation
import Testing

import PeekPickCore

@testable import PeekPick

@MainActor
@Suite("确认屏")
struct ConfirmStateTests {

    private func storeWithSession(count: Int) -> (SessionStore, UUID) {
        let store = SessionStore()
        let candidates = CandidateBatch.build(
            rawItems: (0..<count).map { "https://example.com/\($0 + 1).jpg" },
            titles: (0..<count).map { "第 \($0 + 1) 张" },
            passthroughIDs: (0..<count).map { "id-\($0 + 1)" },
            cacheIdentities: (0..<count).map { "key-\($0 + 1)" }
        )
        guard case .presenting(let token) = store.install(
            SessionStore.BatchRequest(
                candidates: candidates,
                cacheKeys: (0..<count).map { "key-\($0 + 1)" },
                sessionIdentifier: "",
                hasMore: false,
                title: "选一张"
            )
        ) else {
            Issue.record("安装应当呈现")
            return (store, UUID())
        }
        return (store, token)
    }

    @Test("主按钮 → 交回内容、两项序号与透传标识（R11、R12）")
    func primaryActionReturnsSelection() async {
        let (store, token) = storeWithSession(count: 5)
        let waiting = Task { await store.waitForSelection(token: token) }

        #expect(store.pick(candidateIndex: 3))

        let outcome = await waiting.value
        guard case .picked(let selection) = outcome else {
            Issue.record("应当返回选中结果，实际是 \(outcome)")
            return
        }
        #expect(selection.content == "https://example.com/4.jpg")
        #expect(selection.sessionOrdinal == 4)
        #expect(selection.batchOrdinal == 4)
        #expect(selection.passthroughID == "id-4")
        #expect(selection.title == "第 4 张")
    }

    /// 断言的是「会话存下的焦点 → 重选时恢复到的位置」这条桥，而不是把刚写进去的值读回来。
    /// 原来的写法先 `updateFocus(2)` 再 `#expect(focusedIndex == 2)`，删掉 `updateFocus` 的实现
    /// 也照样通过——它证的是自己，不是行为。
    @Test("重选回到原来的位置：焦点由会话记住，再由布局还原（AE6）")
    func focusIsRestoredOnReselect() {
        let (store, _) = storeWithSession(count: 5)
        store.updateFocus(candidateIndex: 2, isOnTailCard: false)

        guard let presented = store.presented else {
            Issue.record("会话不该在这一步消失")
            return
        }
        #expect(PickerLayout(presented: presented).initialPage == .candidate(2))
    }

    @Test("取消 → 返回取消状态与原因（AE8）")
    func cancelReturnsReason() async {
        let (store, token) = storeWithSession(count: 5)
        let waiting = Task { await store.waitForSelection(token: token) }

        store.cancelByUser()

        let outcome = await waiting.value
        #expect(outcome == .cancelled(.userCancelled))
        #expect(store.presented == nil)
    }

    @Test("名称为空 → 选中结果不带名称（与卡片同口径，R5）")
    func blankTitleIsNil() async {
        let store = SessionStore()
        let candidates = CandidateBatch.build(
            rawItems: ["https://example.com/1.jpg"],
            titles: [""],
            cacheIdentities: ["key-1"]
        )
        guard case .presenting(let token) = store.install(
            SessionStore.BatchRequest(
                candidates: candidates,
                cacheKeys: ["https://example.com/1.jpg"],
                sessionIdentifier: "",
                hasMore: false,
                title: nil
            )
        ) else {
            Issue.record("安装应当呈现")
            return
        }
        let waiting = Task { await store.waitForSelection(token: token) }
        #expect(store.pick(candidateIndex: 0))

        let outcome = await waiting.value
        guard case .picked(let selection) = outcome else {
            Issue.record("应当返回选中结果")
            return
        }
        #expect(selection.title == nil)
    }
}
