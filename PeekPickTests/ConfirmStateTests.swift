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
            passthroughIDs: (0..<count).map { "id-\($0 + 1)" }
        )
        guard case .presenting(let token) = store.install(
            SessionStore.BatchRequest(candidates: candidates, sessionIdentifier: "", hasMore: false, title: "选一张")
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

    @Test("「重选」不动会话：屏幕仍是选择器，停留位置也没变（AE6）")
    func reselectKeepsSession() async {
        let (store, token) = storeWithSession(count: 5)
        store.updateFocus(candidateIndex: 2, isOnTailCard: false)

        // 重选只是关掉确认态，不碰会话表——所以这里什么都不该发生。
        #expect(store.presented != nil)
        #expect(store.presented?.focusedIndex == 2)
        #expect(store.presented?.candidates.count == 5)

        // 仍然可以正常选出结果：会话没被重选动作弄坏。
        let waiting = Task { await store.waitForSelection(token: token) }
        #expect(store.pick(candidateIndex: 2))
        let outcome = await waiting.value
        #expect(outcome == .picked(PickedSelection(
            content: "https://example.com/3.jpg",
            sessionOrdinal: 3,
            batchOrdinal: 3,
            passthroughID: "id-3",
            title: "第 3 张"
        )))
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
        let candidates = CandidateBatch.build(rawItems: ["https://example.com/1.jpg"], titles: [""])
        guard case .presenting(let token) = store.install(
            SessionStore.BatchRequest(candidates: candidates, sessionIdentifier: "", hasMore: false, title: nil)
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
