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
    @Test("逐项参数按位装配成请求：名称、透传标识与缓存标识都不串位（R5、R6、R14）")
    func parametersMapIntoRequestByPosition() {
        let intent = PeekPickChooseIntent()
        intent.candidates = ["https://example.com/1.jpg", "https://example.com/2.jpg"]
        intent.keys = ["c-1", "c-2"]
        intent.titles = ["第一张", "第二张"]
        intent.passthroughIDs = ["id-1", "id-2"]
        intent.sessionIdentifier = "会话-9"
        intent.hasMore = "true"
        intent.windowTitle = "挑一张"

        let request = intent.makeRequest()

        #expect(request.candidates.count == 2)
        #expect(request.candidates[0].title == "第一张")
        #expect(request.candidates[1].title == "第二张")
        #expect(request.candidates[0].passthroughID == "id-1")
        #expect(request.candidates[1].passthroughID == "id-2")
        #expect(request.candidates[0].rawValue == "https://example.com/1.jpg")
        // 缓存标识两边都要给：只看一边会变成「长度校验通过、缓存却全部落空」。
        #expect(request.cacheKeys == ["c-1", "c-2"])
        #expect(request.candidates[0].cacheIdentity == "c-1")
        #expect(request.candidates[1].cacheIdentity == "c-2")
        #expect(request.sessionIdentifier == "会话-9")
        #expect(request.hasMore)
        #expect(request.title == "挑一张")
    }

    @Test("可留空的三个参数缺席时各自兜底，不整体失败（AE1）")
    func optionalParametersFallBack() {
        let intent = PeekPickChooseIntent()
        intent.candidates = ["纯文本候选"]
        intent.keys = nil
        intent.titles = nil
        intent.passthroughIDs = nil
        intent.sessionIdentifier = nil
        intent.hasMore = "false"
        intent.windowTitle = nil

        let request = intent.makeRequest()

        #expect(request.candidates.count == 1)
        #expect(request.candidates[0].title == nil)
        // 标识缺失时回退为候选项原文（R5）。
        #expect(request.candidates[0].passthroughID == "纯文本候选")
        // 缓存标识缺席就是空的：它不借用透传标识，也不借用原文（R1）。
        #expect(request.cacheKeys.isEmpty)
        #expect(request.candidates[0].cacheIdentity == nil)
        #expect(request.sessionIdentifier.isEmpty)
        #expect(!request.hasMore)
        #expect(request.title == nil)
    }

    /// 「还有更多」是文本参数而不是开关，正是为了能接住上一轮的 `状态`；这条用例钉的是
    /// 从快捷指令里可能出现的几种写法到 `BatchRequest.hasMore` 的那段翻译。
    @Test(
        "「还有更多」接受绑定变量的各种写法，留空按没有下一批处理（R9、R10a）",
        arguments: [
            (String?.none, false),
            ("true", true),
            ("false", false),
            ("1", true),
            ("0", false),
            ("是", true),
            ("否", false),
            ("  1  ", true),
        ]
    )
    func hasMoreAcceptsBoundTexts(raw: String?, expected: Bool) {
        let intent = PeekPickChooseIntent()
        intent.candidates = ["a"]
        intent.keys = ["a"]
        intent.hasMore = raw

        #expect(intent.makeRequest().hasMore == expected)
    }

    private func resolve(
        rawItems: [String],
        keys: [String]? = nil,
        session: String = "",
        using store: SessionStore
    ) async -> PickOutcome {
        // 参数存储走 `@Parameter` 的引用盒，属性赋值不改变这个绑定本身，所以是 `let`。
        let intent = PeekPickChooseIntent()
        intent.candidates = rawItems
        // 默认按位配齐：这些用例要验的是别的分支，不该被长度校验拦下。
        intent.keys = keys ?? rawItems
        intent.titles = nil
        intent.passthroughIDs = nil
        intent.sessionIdentifier = session.isEmpty ? nil : session
        intent.hasMore = "false"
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

    @Test("五条候选只给四条标识：不呈现选择器，原因与「无候选项」可区分（AE3）")
    func mismatchedKeyCountRejectsTheBatch() async {
        let store = SessionStore()
        let items = (1...5).map { "https://example.com/\($0).jpg" }
        let outcome = await resolve(rawItems: items, keys: Array(items.prefix(4)), using: store)

        #expect(outcome == .cancelled(.invalidCacheKeys))
        #expect(outcome != .cancelled(.emptyInitialBatch))
        #expect(store.presented == nil, "整批拒了就不该留下选择器")
    }

    @Test("一条标识都没给：同样整批拒绝，不会被当成空批次放过")
    func missingKeysAreNotSilentlyIgnored() async {
        let store = SessionStore()
        let outcome = await resolve(rawItems: ["a.jpg", "b.jpg", "c.jpg"], keys: [], using: store)

        #expect(outcome == .cancelled(.invalidCacheKeys))
        #expect(store.presented == nil)
    }

    /// R3 的显式用例：不靠「实体恰好没有这个字段」默认成立。
    @Test("缓存标识只在本地用，绝不随结果回传（R3）")
    func cacheIdentityNeverAppearsInTheResult() {
        let candidates = CandidateBatch.build(
            rawItems: ["https://example.com/1.jpg"],
            passthroughIDs: ["id-1"],
            cacheIdentities: ["cache-key-xyz"]
        )
        let selection = PickedSelection(candidate: candidates[0], index: 0, batchStart: 0)
        let entity = ChooseResultEntity(outcome: .picked(selection))

        // 透传标识与缓存标识是两件事，拿错一个在界面上看不出任何异常。
        #expect(selection.passthroughID == "id-1")
        let exposed = [entity.content, entity.passthroughID, entity.sessionID]
        #expect(!exposed.contains("cache-key-xyz"), "缓存标识泄进了回传结果")
        #expect(candidates[0].cacheIdentity == "cache-key-xyz")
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

    /// 快捷指令里能不能展开出「状态」「会话标识」这些单项，只取决于每个字段有没有标
    /// `@Property`：漏标一处，那个字段就只剩在「选择结果」整体里，下游动作引用不到。
    /// 属性包装器的存储名带下划线前缀，所以这里数的是「被包装过的字段」——把它当成
    /// 「实体对外暴露了几个变量」的探针。
    @Test("七个字段都被 @Property 暴露成快捷指令变量，漏一个就断链（R12）")
    func everyFieldIsExposedAsProperty() {
        let labels = Mirror(reflecting: ChooseResultEntity()).children.compactMap(\.label)
        #expect(labels.count == 7, "实体的字段数变了：新增字段也要一并标 @Property")
        for label in labels {
            #expect(
                label.hasPrefix("_"),
                "字段 \(label) 没有标 @Property，快捷指令里取不到它"
            )
        }
    }
}
