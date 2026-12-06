import AppIntents
import Foundation
import PeekPickCore

/// 一次调用的结果，交回快捷指令。瞬态实体：不进持久化存储，也不需要被重新解析成实体。
struct ChooseResultEntity: TransientAppEntity {

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "选择结果")

    /// 三种状态之一。
    var status: PickStatusValue = .cancelled
    /// 选中项的原文；取消与需要下一批时为空。
    var content: String = ""
    /// 全会话累计序号，1-based。取消时为 0。
    var sessionOrdinal: Int = 0
    /// 当前批次内序号，1-based。选区落在此前批次或非选中状态时为 nil。
    var batchOrdinal: Int?
    /// 透传标识；未选中时为空。
    var passthroughID: String = ""
    /// 续加载时把它带回去。
    var sessionID: String = ""
    /// 取消的原因；非取消状态为 nil。
    var cancelReason: CancelReasonValue?
    /// 是否已经取完所有批次。
    var isExhausted: Bool = false

    /// `TransientAppEntity` 要求的无参初始化。系统用它把实体从元数据里重建出来。
    init() {}

    init(
        status: PickStatusValue,
        content: String,
        sessionOrdinal: Int,
        batchOrdinal: Int?,
        passthroughID: String,
        sessionID: String,
        cancelReason: CancelReasonValue?,
        isExhausted: Bool
    ) {
        self.status = status
        self.content = content
        self.sessionOrdinal = sessionOrdinal
        self.batchOrdinal = batchOrdinal
        self.passthroughID = passthroughID
        self.sessionID = sessionID
        self.cancelReason = cancelReason
        self.isExhausted = isExhausted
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

    init(outcome: PickOutcome, isExhausted: Bool = false) {
        switch outcome {
        case .picked(let selection):
            self.init(
                status: .picked,
                content: selection.content,
                sessionOrdinal: selection.sessionOrdinal,
                batchOrdinal: selection.batchOrdinal,
                passthroughID: selection.passthroughID,
                sessionID: "",
                cancelReason: nil,
                isExhausted: isExhausted
            )
        case .cancelled(let reason):
            self.init(
                status: .cancelled,
                content: "",
                sessionOrdinal: 0,
                batchOrdinal: nil,
                passthroughID: "",
                sessionID: "",
                cancelReason: CancelReasonValue(reason),
                isExhausted: isExhausted
            )
        case .needsMore(let sessionID):
            self.init(
                status: .needsMore,
                content: "",
                sessionOrdinal: 0,
                batchOrdinal: nil,
                passthroughID: "",
                sessionID: sessionID,
                cancelReason: nil,
                isExhausted: false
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
    case foregroundUnavailable
    case noPresenter

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "取消原因")

    static let caseDisplayRepresentations: [CancelReasonValue: DisplayRepresentation] = [
        .userCancelled: DisplayRepresentation(title: "用户取消"),
        .superseded: DisplayRepresentation(title: "被新调用接管"),
        .systemCancelled: DisplayRepresentation(title: "被系统中断"),
        .timedOut: DisplayRepresentation(title: "等待超时"),
        .unknownSession: DisplayRepresentation(title: "未知会话"),
        .emptyInitialBatch: DisplayRepresentation(title: "无候选项"),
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
        case .foregroundUnavailable: "无法打开界面"
        case .noPresenter: "界面不可用"
        }
    }
}
