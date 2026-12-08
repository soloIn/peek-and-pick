import Foundation

/// 每次调用恰好返回一次的三选一（R2）。
public enum PickOutcome: Sendable, Equatable {
    case picked(PickedSelection)
    case cancelled(PickCancelReason)
    case needsMore(sessionID: String)
}

/// 选中项的内容、位置与透传标识（R12）。
public struct PickedSelection: Sendable, Equatable {
    /// 候选项原文，逐字节回传。
    public let content: String
    /// 全会话累计序号，1-based。
    public let sessionOrdinal: Int
    /// 当前批次内序号，1-based。选区落在此前批次时为 `nil`。
    public let batchOrdinal: Int?
    public let passthroughID: String
    public let title: String?

    public init(
        content: String,
        sessionOrdinal: Int,
        batchOrdinal: Int?,
        passthroughID: String,
        title: String? = nil
    ) {
        self.content = content
        self.sessionOrdinal = sessionOrdinal
        self.batchOrdinal = batchOrdinal
        self.passthroughID = passthroughID
        self.title = title
    }

    public init(candidate: PreviewCandidate, index: Int, batchStart: Int) {
        self.init(
            content: candidate.rawValue,
            sessionOrdinal: CandidatePosition.sessionOrdinal(forIndex: index),
            batchOrdinal: CandidatePosition.batchOrdinal(forIndex: index, batchStart: batchStart),
            passthroughID: candidate.passthroughID,
            title: candidate.title
        )
    }
}

/// 取消原因是与快捷指令之间的公开契约，必须封闭且完整（KTD11）。
/// 「无呈现方」在 iOS 上不会产生，保留只为维持返回结构一致。
public enum PickCancelReason: String, Sendable, CaseIterable, Equatable {
    /// 用户主动离开：上滑、或点左上角返回。转后台即按此收口（R9、KTD11）。
    case userCancelled
    /// 被一个新会话抢占。
    case superseded
    /// intent 任务被取消（用户停掉快捷指令、系统掐断）——系统收走了这条调用，不是用户的选择。
    case systemCancelled
    /// 前台无交互计时到期。
    case timedOut
    /// 会话标识对不上任何存活会话。
    case unknownSession
    /// 初始批次为空，压根不呈现选择器。
    case emptyInitialBatch
    /// 缓存标识缺失，或数量与候选项对不上。整批拒绝——静默降级会让调用方的错位永远不被发现。
    case invalidCacheKeys
    /// 请求转入前台失败。
    case foregroundUnavailable
    /// 没有呈现方。iOS 上不会产生。
    case noPresenter
}

/// 位置计算：一律 1-based。快捷指令的「从列表中获取项目」是 1-based，给 0-based 会让调用方静默错位。
public enum CandidatePosition {

    /// 全会话累计序号。
    public static func sessionOrdinal(forIndex index: Int) -> Int {
        index + 1
    }

    /// 当前批次内序号。早于当前批次起点时为空。
    public static func batchOrdinal(forIndex index: Int, batchStart: Int) -> Int? {
        guard index >= batchStart else { return nil }
        return index - batchStart + 1
    }
}

/// 顶部栏右侧位置指示的文案：「当前序号 / 已加载数」。
///
/// 不追加「+」。加号表达的是「还有更多」这个调用方语义，而用户读到的是「到底十张还是更多」——
/// 一个没有答案的问题。还有更多这件事由末尾那张正在加载的卡自己说（R10a），
/// 位置指示只报已经数得出来的部分。
///
/// 尾部状态卡不占序号，所以滚到它时数字停住不变——调用方传的是最近一张候选的序号。
public enum PositionIndicator {
    public static func text(current: Int?, loaded: Int) -> String {
        guard let current, loaded > 0 else { return "" }
        return "\(current) / \(loaded)"
    }
}
