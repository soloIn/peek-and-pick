import AppIntents
import Foundation
import os
import PeekPickCore

/// 快捷指令里的那一步：把一批候选项摊开成整屏卡片，滑过去、点中一张，把结果交回去。
///
/// 运行位置是「后台 + 动态前台」——默认在后台起跑，需要人做选择时才请求转入前台。
/// 不用 `openAppWhenRun`：它在 iOS 26.0 已废弃，替代品就是 `supportedModes`。
struct PeekPickChooseIntent: AppIntent {

    static let title: LocalizedStringResource = "预览并选择"

    static let description = IntentDescription(
        "把一批候选项摊开成整屏卡片，滑过去、点中一张，把结果交回快捷指令继续执行。"
    )

    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "候选项列表", description: "远程图片 URL 或纯文本候选项列表")
    var candidates: [String]

    /// 缓存标识。**声明成可留空，是为了让「没给」落成一条可区分的原因**（R15）：
    /// 真必填的话，Shortcuts 会在动作开始之前就把它拦下，调用方只看得到一条系统错误，
    /// 看不到我们这句「缓存标识无效」，也就分不清「参数忘了绑定」和「批次本来就空」。
    ///
    /// 它与 `passthroughID` 是两件事：这个只决定本地要不要重新下载，绝不随结果回传（R3）。
    @Parameter(
        title: "缓存标识",
        description: "与候选项按位置一一对应的内容标识，只用于本地缓存、不回传；同一标识必须永远指向同一份内容"
    )
    var keys: [String]?

    @Parameter(title: "名称", description: "与候选项按位置一一对应的显示名称，可留空")
    var titles: [String]?

    @Parameter(title: "透传标识", description: "与候选项按位置一一对应的标识，回传时原样带回，可留空")
    var passthroughIDs: [String]?

    @Parameter(title: "会话标识", description: "循环续加载时传入上一轮返回的会话标识；首次调用请留空")
    var sessionIdentifier: String?

    /// 声明成文本而不是 `Bool`：Shortcuts 把 `Bool` 参数渲染成开关，开关不接受变量，
    /// 而「还有没有下一批」在真实工作流里是上一轮 `状态` 算出来的，必须能绑定变量。
    /// 文本参数可以放变量，写法由 `BooleanFlag.parse` 认回来（`true` / `1` / 「是」…，
    /// 留空视为没有下一批）。
    @Parameter(
        title: "还有更多",
        description: "调用方是否还有下一批。可绑定变量；留空或 false 视为没有下一批，为真时列表末尾出现「还有更多」"
    )
    var hasMore: String?

    @Parameter(title: "窗口标题", description: "选择器顶部中部显示的自定义标题")
    var windowTitle: String?

    /// 四个列表参数必须出现在主摘要行。放任编辑器默认渲染，重新打开这条动作时
    /// 已绑定的列表会显示成空白，用户会以为自己绑定丢了（U4）。
    static var parameterSummary: some ParameterSummary {
        Summary("预览并选择：候选项 \(\.$candidates)，缓存标识 \(\.$keys)，名称 \(\.$titles)，透传标识 \(\.$passthroughIDs)") {
            \.$sessionIdentifier
            \.$hasMore
            \.$windowTitle
        }
    }

    /// 七个参数到一次请求的装配。单独抽出来是因为这是名称、透传标识、缓存标识与会话标识
    /// 唯一被对位的地方：把 `titles` 与 `passthroughIDs` 写反、或把会话标识写死空串，
    /// 快捷指令就会拿到错的名称与标识，而界面上看不出任何异常。
    ///
    /// 缓存标识两边都要给：`candidates[i].cacheIdentity` 决定取图认谁，`cacheKeys` 决定
    /// 整批要不要被拒——只给一边，就会变成「长度校验通过、缓存却全部落空」。
    func makeRequest() -> SessionStore.BatchRequest {
        let cacheKeys = keys ?? []
        let models = CandidateBatch.build(
            rawItems: candidates,
            titles: titles ?? [],
            passthroughIDs: passthroughIDs ?? [],
            cacheIdentities: cacheKeys
        )
        return SessionStore.BatchRequest(
            candidates: models,
            cacheKeys: cacheKeys,
            sessionIdentifier: sessionIdentifier ?? "",
            hasMore: BooleanFlag.parse(hasMore),
            title: windowTitle
        )
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ChooseResultEntity> & ProvidesDialog {
        let request = makeRequest()

        let outcome = await resolve(request)
        PickerLog.logger(.intent).notice(
            "\(PickerLog.milestone(PickerLog.describe(outcome), isForeground: systemContext.currentMode == .foreground), privacy: .public) count=\(candidates.count, privacy: .public) hasMore=\(request.hasMore, privacy: .public)"
        )
        return .result(value: ChooseResultEntity(outcome: outcome), dialog: Self.dialog(for: outcome))
    }

    /// `perform()` 的可测内里：装会话、必要时请求前台、等用户决定。
    ///
    /// 单独抽出来是因为 `perform()` 的返回类型不透明——测试既拿不到 `.value` 也拿不到
    /// dialog，于是「空批次返回取消」「未知会话返回取消」这两条只有副作用可断言，
    /// 返回 `.picked`、原因变成 `userCancelled`、文案退化都不会让测试变红。
    /// `store` 可注入，是为了让测试用新实例而不是共用的 `.shared`。
    ///
    /// KTD3：会话与挂起句柄先落表，再去请求前台。反过来写，根视图在前台上台那一刻
    /// 会读到空表，首帧必然先闪一下空态。
    @MainActor
    func resolve(
        _ request: SessionStore.BatchRequest,
        using store: SessionStore = .shared
    ) async -> PickOutcome {
        switch store.install(request) {
        case .immediate(let outcome):
            // 空初始批次、缓存标识不齐、认不出的会话标识：连前台都不必请求。
            return outcome

        case .presenting(let token):
            if systemContext.currentMode != .foreground {
                do {
                    // alwaysConfirm 传 true 会无条件要求一次系统确认，那不是我们要的。
                    try await continueInForeground(alwaysConfirm: false)
                } catch {
                    store.settleAsCancelled(token: token, reason: .foregroundUnavailable)
                    return .cancelled(.foregroundUnavailable)
                }
            }
            return await store.waitForSelection(token: token)
        }
    }

    private static func dialog(for outcome: PickOutcome) -> IntentDialog {
        switch outcome {
        case .picked(let selection):
            let name = selection.title ?? "第 \(selection.sessionOrdinal) 项"
            return IntentDialog("已选中\(name)")
        case .cancelled(let reason):
            return IntentDialog("已取消：\(CancelReasonValue(reason).displayText)")
        case .needsMore:
            return IntentDialog("需要下一批")
        }
    }
}
