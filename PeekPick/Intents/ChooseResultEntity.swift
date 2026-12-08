import AppIntents
import Foundation
import PeekPickCore

/// 一次调用的结果，交回快捷指令。瞬态实体：不进持久化存储，也不需要被重新解析成实体。
///
/// 每个字段都必须标 `@Property(title:)`：Shortcuts 只把带 `@Property` 的属性暴露成下游
/// 动作能引用的变量。不标的话，快捷指令里只拿得到「选择结果」这一个整体，展开不出
/// 「状态」「会话标识」这些单项——而整条续加载链（`如果 状态 是 需要下一批` → 取会话标识
/// → 再调一次本动作）正是建在单项上的，拿不到单项这一步就没法接下去。
///
/// 属性顺序决定下拉里的显示顺序，与 mac 端保持一致，便于同一份快捷指令两边照抄。
struct ChooseResultEntity: TransientAppEntity {

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "选择结果")

    /// 三种状态之一。
    @Property(title: "状态")
    var status: PickStatusValue
    /// 续加载时把它带回去。
    @Property(title: "会话标识")
    var sessionID: String
    /// 全会话累计序号，1-based。取消时为 0。
    @Property(title: "全会话累计选中位置（从 1 开始）")
    var sessionOrdinal: Int
    /// 当前批次内序号，1-based。选区落在此前批次或非选中状态时为 nil。
    @Property(title: "当前批次选中位置（从 1 开始）")
    var batchOrdinal: Int?
    /// 透传标识；未选中时为空。
    @Property(title: "选中项标识")
    var passthroughID: String
    /// 选中项的原文；取消与需要下一批时为空。
    @Property(title: "选中项内容")
    var content: String
    /// 取消的原因；非取消状态为 nil。
    @Property(title: "取消原因")
    var cancelReason: CancelReasonValue?

    /// `TransientAppEntity` 要求的无参初始化。系统用它把实体从元数据里重建出来。
    ///
    /// 默认值只写在这一处：`@Property` 不支持属性声明上的初始值，所以每个构造器都得
    /// 经由此处落一份全量赋值，否则漏赋的属性连编译都过不去。
    init() {
        status = .cancelled
        sessionID = ""
        sessionOrdinal = 0
        batchOrdinal = nil
        passthroughID = ""
        content = ""
        cancelReason = nil
    }

    init(
        status: PickStatusValue,
        content: String,
        sessionOrdinal: Int,
        batchOrdinal: Int?,
        passthroughID: String,
        sessionID: String,
        cancelReason: CancelReasonValue?
    ) {
        self.init()
        self.status = status
        self.content = content
        self.sessionOrdinal = sessionOrdinal
        self.batchOrdinal = batchOrdinal
        self.passthroughID = passthroughID
        self.sessionID = sessionID
        self.cancelReason = cancelReason
    }

    var displayRepresentation: DisplayRepresentation {
        switch status {
        case .picked:
            let name = content.isEmpty ? "第 \(sessionOrdinal) 项" : content
            return DisplayRepresentation(title: "已选中", subtitle: "\(name)")
        case .cancelled:
            return DisplayRepresentation(
                title: "已取消",
                subtitle: "\(cancelReason?.displayText ?? "未说明")"
            )
        case .needsMore:
            return DisplayRepresentation(title: "需要下一批", subtitle: "会话 \(sessionID)")
        }
    } 
}

extension ChooseResultEntity {

    init(outcome: PickOutcome) {
        switch outcome {
        case .picked(let selection):
            self.init(
                status: .picked,
                content: selection.content,
                sessionOrdinal: selection.sessionOrdinal,
                batchOrdinal: selection.batchOrdinal,
                passthroughID: selection.passthroughID,
                sessionID: "",
                cancelReason: nil
            )
        case .cancelled(let reason):
            self.init(
                status: .cancelled,
                content: "",
                sessionOrdinal: 0,
                batchOrdinal: nil,
                passthroughID: "",
                sessionID: "",
                cancelReason: CancelReasonValue(reason)
            )
        case .needsMore(let sessionID):
            self.init(
                status: .needsMore,
                content: "",
                sessionOrdinal: 0,
                batchOrdinal: nil,
                passthroughID: "",
                sessionID: sessionID,
                cancelReason: nil
            )
        }
    }
}

// MARK: - 两个枚举

enum PickStatusValue: String, AppEnum {
    case picked
    case cancelled
    case needsMore

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "状态")

    static let caseDisplayRepresentations: [PickStatusValue: DisplayRepresentation] = [
        .picked: DisplayRepresentation(title: "已选中"),
        .cancelled: DisplayRepresentation(title: "已取消"),
        .needsMore: DisplayRepresentation(title: "需要下一批"),
    ]
}

enum CancelReasonValue: String, AppEnum {
    case userCancelled
    case superseded
    case systemCancelled
    case timedOut
    case unknownSession
    case emptyInitialBatch
    case invalidCacheKeys
    case foregroundUnavailable
    case noPresenter

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "取消原因")

    /// 文案与 `displayText` 同源，但这里**必须是字典字面量**：`AppEnum` 要求这张表能被
    /// 编译器静态穷尽检查。用 `Dictionary(uniqueKeysWithValues:)` 运行时构造会同时报
    /// 「must be a dictionary」与「requires ... to be exhaustive」，并让
    /// `ExtractAppIntentsMetadata` 变成 halting 错误——整个 target 构建失败。
    ///
    /// 字面量换来的是编译期穷尽（新增第九个原因漏写就编不过），代价是文案抄了两份；
    /// 两份不许走散，由 `IntentContractTests.cancelReasonTablesAgree` 逐 case 对账兜住。
    static let caseDisplayRepresentations: [CancelReasonValue: DisplayRepresentation] = [
        .userCancelled: DisplayRepresentation(title: "用户取消"),
        .superseded: DisplayRepresentation(title: "被新调用接管"),
        .systemCancelled: DisplayRepresentation(title: "被系统中断"),
        .timedOut: DisplayRepresentation(title: "等待超时"),
        .unknownSession: DisplayRepresentation(title: "未知会话"),
        .emptyInitialBatch: DisplayRepresentation(title: "无候选项"),
        .invalidCacheKeys: DisplayRepresentation(title: "缓存标识无效"),
        .foregroundUnavailable: DisplayRepresentation(title: "无法打开界面"),
        .noPresenter: DisplayRepresentation(title: "界面不可用"),
    ]

    init(_ reason: PickCancelReason) {
        switch reason {
        case .userCancelled: self = .userCancelled
        case .superseded: self = .superseded
        case .systemCancelled: self = .systemCancelled
        case .timedOut: self = .timedOut
        case .unknownSession: self = .unknownSession
        case .emptyInitialBatch: self = .emptyInitialBatch
        case .invalidCacheKeys: self = .invalidCacheKeys
        case .foregroundUnavailable: self = .foregroundUnavailable
        case .noPresenter: self = .noPresenter
        }
    }

    var displayText: String {
        switch self {
        case .userCancelled: "用户取消"
        case .superseded: "被新调用接管"
        case .systemCancelled: "被系统中断"
        case .timedOut: "等待超时"
        case .unknownSession: "未知会话"
        case .emptyInitialBatch: "无候选项"
        case .invalidCacheKeys: "缓存标识无效"
        case .foregroundUnavailable: "无法打开界面"
        case .noPresenter: "界面不可用"
        }
    }
}
