import Foundation
import Testing
import PeekPickCore
@testable import PeekPick

@MainActor
@Suite("意图契约与返回实体")
struct IntentContractTests {

    @Test("选中 → 实体带内容、两道序号与透传标识（R12）")
    func pickedEntityCarriesBothOrdinals() {
        let selection = PickedSelection(
            content: "https://example.com/8.jpg",
            sessionOrdinal: 8,
            batchOrdinal: 3,
            passthroughID: "id-8",
            title: "第八张"
        )
        let entity = ChooseResultEntity(outcome: .picked(selection))
        #expect(entity.status == .picked)
        #expect(entity.content == "https://example.com/8.jpg")
        #expect(entity.sessionOrdinal == 8)
        #expect(entity.batchOrdinal == 3)
        #expect(entity.passthroughID == "id-8")
        #expect(entity.cancelReason == nil)
    }

    @Test("选区落在上一批 → 批次内序号为空")
    func earlierBatchHasNoBatchOrdinal() {
        let selection = PickedSelection(
            content: "a",
            sessionOrdinal: 3,
            batchOrdinal: nil,
            passthroughID: "a"
        )
        #expect(ChooseResultEntity(outcome: .picked(selection)).batchOrdinal == nil)
    }

    @Test("需要下一批 → 实体带回会话标识")
    func needsMoreCarriesSessionID() {
        let entity = ChooseResultEntity(outcome: .needsMore(sessionID: "会话-1"))
        #expect(entity.status == .needsMore)
        #expect(entity.sessionID == "会话-1")
        #expect(entity.content.isEmpty)
    }

    @Test("每个取消原因都能映射成实体上的一个原因")
    func everyCancelReasonMaps() {
        for reason in PickCancelReason.allCases {
            let entity = ChooseResultEntity(outcome: .cancelled(reason))
            #expect(entity.status == .cancelled)
            #expect(entity.cancelReason != nil, "原因 \(reason.rawValue) 没有对应实体值")
            #expect(entity.cancelReason?.displayText.isEmpty == false)
        }
    }

    @Test("空初始批次：意图不必请求前台，直接返回取消（AE12）")
    func emptyBatchReturnsImmediatelyWithoutForeground() async throws {
        let store = SessionStore.shared
        store.settleCurrent(reason: .userCancelled)

        var intent = PeekPickChooseIntent()
        intent.candidates = []
        intent.titles = nil
        intent.passthroughIDs = nil
        intent.sessionIdentifier = nil
        intent.hasMore = false
        intent.windowTitle = nil

        // 若这里错误地去请求前台，本测试会挂住或抛错——它必须是立即返回的那一支。
        _ = try await intent.perform()
        #expect(store.presented == nil)
    }

    @Test("认不出的会话标识：不弹窗、不新建会话，直接返回取消（AE11）")
    func unknownSessionReturnsImmediately() async throws {
        let store = SessionStore.shared
        store.settleCurrent(reason: .userCancelled)

        var intent = PeekPickChooseIntent()
        intent.candidates = ["https://example.com/1.jpg"]
        intent.titles = nil
        intent.passthroughIDs = nil
        intent.sessionIdentifier = "从来没发过的标识"
        intent.hasMore = false
        intent.windowTitle = nil

        _ = try await intent.perform()
        #expect(store.presented == nil)
    }

    @Test("名称为空或缺失时卡片不显示名称，且不回退成 URL 尾段（与 R5 同口径）")
    func blankNameProducesNoLabel() {
        let candidates = CandidateBatch.build(
            rawItems: ["https://example.com/photo.jpg"],
            titles: [""]
        )
        #expect(candidates[0].title == nil)
        let entity = ChooseResultEntity(outcome: .picked(
            PickedSelection(candidate: candidates[0], index: 0, batchStart: 0)
        ))
        #expect(entity.content == "https://example.com/photo.jpg")
    }

    @Test("名称列表短于候选项列表时按位置宽松对齐，不整体失败（AE1）")
    func shorterTitleListDoesNotFail() {
        let candidates = CandidateBatch.build(
            rawItems: (1...3).map { "https://example.com/\($0).jpg" },
            titles: ["只有这一个"]
        )
        #expect(candidates.count == 3)
        #expect(candidates[0].title == "只有这一个")
        #expect(candidates[1].title == nil)
        #expect(candidates[2].title == nil)
    }
}

@Suite("实体自省")
struct ResultEntityIntrospectionTests {

    @Test("TransientAppEntity 要求无参初始化，系统靠它重建实体")
    func hasEmptyInitializer() {
        let entity = ChooseResultEntity()
        #expect(entity.sessionOrdinal == 0)
        #expect(entity.content.isEmpty)
    }
}
