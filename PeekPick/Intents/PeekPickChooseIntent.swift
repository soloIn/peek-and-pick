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

    @Parameter(title: "名称", description: "与候选项按位置一一对应的显示名称，可留空")
    var titles: [String]?

    @Parameter(title: "透传标识", description: "与候选项按位置一一对应的标识，回传时原样带回，可留空")
    var passthroughIDs: [String]?

    @Parameter(title: "会话标识", description: "循环续加载时传入上一轮返回的会话标识；首次调用请留空")
    var sessionIdentifier: String?

    @Parameter(title: "还有更多", description: "调用方是否还有下一批；为真时列表末尾显示「还有更多」", default: false)
    var hasMore: Bool

    @Parameter(title: "窗口标题", description: "选择器顶部中部显示的自定义标题")
    var windowTitle: String?

    /// 三个列表参数必须出现在主摘要行。放任编辑器默认渲染，重新打开这条动作时
    /// 已绑定的列表会显示成空白，用户会以为自己绑定丢了（U4）。
    static var parameterSummary: some ParameterSummary {
        Summary("预览并选择：候选项 \(\.$candidates)，名称 \(\.$titles)，透传标识 \(\.$passthroughIDs)") {
            \.$sessionIdentifier
            \.$hasMore
            \.$windowTitle
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<ChooseResultEntity> & ProvidesDialog {
        let models = CandidateBatch.build(
            rawItems: candidates,
            titles: titles ?? [],
            passthroughIDs: passthroughIDs ?? []
        )
        let request = SessionStore.BatchRequest(
            candidates: models,
            sessionIdentifier: sessionIdentifier ?? "",
            hasMore: hasMore,
            title: windowTitle
        )

        // KTD3：会话与挂起句柄先落表，再去请求前台。反过来写，根视图在前台上台那一刻
        // 会读到空表，首帧必然先闪一下空态。
        let install = await SessionStore.shared.install(request)

        switch install {
        case .immediate(let outcome):
            // 空初始批次、认不出的会话标识：连前台都不必请求。
            PickerLog.logger(.intent).notice(
                "\(PickerLog.milestone(PickerLog.describe(outcome), isForeground: systemContext.currentMode == .foreground), privacy: .public)"
            )
            return .result(value: ChooseResultEntity(outcome: outcome), dialog: Self.dialog(for: outcome))

        case .presenting(let token):
            let startedInForeground = systemContext.currentMode == .foreground
            PickerLog.logger(.intent).notice(
                "\(PickerLog.milestone("intent installed", isForeground: startedInForeground), privacy: .public) count=\(candidates.count, privacy: .public) hasMore=\(hasMore, privacy: .public)"
            )
            if !startedInForeground {
                do {
                    // alwaysConfirm 传 true 会无条件要求一次系统确认，那不是我们要的。
                    try await continueInForeground(alwaysConfirm: false)
                } catch {
                    await SessionStore.shared.settleAsCancelled(token: token, reason: .foregroundUnavailable)
                    let outcome = PickOutcome.cancelled(.foregroundUnavailable)
                    return .result(value: ChooseResultEntity(outcome: outcome), dialog: Self.dialog(for: outcome))
                }
            }
            let outcome = await SessionStore.shared.waitForSelection(token: token)
            return .result(value: ChooseResultEntity(outcome: outcome), dialog: Self.dialog(for: outcome))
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
