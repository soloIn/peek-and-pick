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

    /// 断言的必须是「返回了哪个 outcome」，不能只是 `presented == nil`。
    /// 之前两条用例都只查副作用：返回 `.picked`、原因变成 `userCancelled`、
    /// dialog 文案退化，测试照样全绿——而快捷指令消费的正是这个结果。
    /// 断言的是「六个参数 → 一次请求」这条装配，而不是测试自己造的那份请求。
    /// 原来的辅助函数 `new` 了一个只喂 `rawItems` 的 `BatchRequest`，
    /// 把 `titles` 与 `passthroughIDs` 写反、或把会话标识写死空串，全线测试照绿，
    /// 而快捷指令会拿到错的名称与透传标识。
    @Test("六个参数按位装配成请求：名称与标识不串位，缺省值有兜底（R5、R6）")
    func parametersMapIntoRequestByPosition() {
        let intent = PeekPickChooseIntent()
        intent.candidates = ["https://example.com/1.jpg", "https://example.com/2.jpg"]
        intent.titles = ["第一张", "第二张"]
        intent.passthroughIDs = ["id-1", "id-2"]
        intent.sessionIdentifier = "会话-9"
        intent.hasMore = true
        intent.windowTitle = "挑一张"

        let request = intent.makeRequest()

        #expect(request.candidates.count == 2)
        #expect(request.candidates[0].title == "第一张")
        #expect(request.candidates[1].title == "第二张")
        #expect(request.candidates[0].passthroughID == "id-1")
        #expect(request.candidates[1].passthroughID == "id-2")
        #expect(request.candidates[0].rawValue == "https://example.com/1.jpg")
        #expect(request.sessionIdentifier == "会话-9")
        #expect(request.hasMore)
        #expect(request.title == "挑一张")
    }

    @Test("可留空的三个参数缺席时各自兜底，不整体失败（AE1）")
    func optionalParametersFallBack() {
        let intent = PeekPickChooseIntent()
        intent.candidates = ["纯文本候选"]
        intent.titles = nil
        intent.passthroughIDs = nil
        intent.sessionIdentifier = nil
        intent.hasMore = false
        intent.windowTitle = nil

        let request = intent.makeRequest()

        #expect(request.candidates.count == 1)
        #expect(request.candidates[0].title == nil)
        // 标识缺失时回退为候选项原文（R5）。
        #expect(request.candidates[0].passthroughID == "纯文本候选")
        #expect(request.sessionIdentifier.isEmpty)
        #expect(!request.hasMore)
        #expect(request.title == nil)
    }

    private func resolve(
        rawItems: [String],
        session: String = "",
        using store: SessionStore
    ) async -> PickOutcome {
        // 参数存储走 `@Parameter` 的引用盒，属性赋值不改变这个绑定本身，所以是 `let`。
        let intent = PeekPickChooseIntent()
        intent.candidates = rawItems
        intent.titles = nil
        intent.passthroughIDs = nil
        intent.sessionIdentifier = session.isEmpty ? nil : session
        intent.hasMore = false
        intent.windowTitle = nil
        // 走被测的那条装配，而不是在这里另造一份请求——两份各写一遍正是要消掉的东西。
        return await intent.resolve(intent.makeRequest(), using: store)
    }

    @Test("空初始批次：意图不必请求前台，直接返回取消（AE12）")
    func emptyBatchReturnsImmediatelyWithoutForeground() async {
        let store = SessionStore()
        let outcome = await resolve(rawItems: [], using: store)
        #expect(outcome == .cancelled(.emptyInitialBatch))
        #expect(store.presented == nil, "空批次不该留下选择器")
    }

    @Test("认不出的会话标识：不弹窗、不新建会话，直接返回取消（AE11）")
    func unknownSessionReturnsImmediately() async {
        let store = SessionStore()
        let outcome = await resolve(
            rawItems: ["https://example.com/1.jpg"],
            session: "从来没发过的标识",
            using: store
        )
        #expect(outcome == .cancelled(.unknownSession))
        #expect(store.presented == nil, "认不出的标识不该重新弹窗")
    }

    @Test("取消原因两张文案表逐 case 一致")
    func cancelReasonTablesAgree() {
        #expect(
            CancelReasonValue.caseDisplayRepresentations.count == CancelReasonValue.allCases.count,
            "有原因没被展示表示覆盖：它在快捷指令参数 UI 里会显示成原始值"
        )
        for reason in CancelReasonValue.allCases {
            guard let representation = CancelReasonValue.caseDisplayRepresentations[reason] else {
                Issue.record("原因 \(reason.rawValue) 没有展示表示")
                continue
            }
            // 比的是用户真正读到的字，不是存储形态：dialog 里那句「已取消：X」用的也是 displayText。
            #expect(
                String(localized: representation.title) == reason.displayText,
                "原因 \(reason.rawValue) 的两处文案不一致：快捷指令参数 UI 与 dialog 会显示不同文字"
            )
        }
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
