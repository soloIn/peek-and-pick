import Foundation
import PeekPickCore
import os

/// 四个分类，按「一次运行里谁在说话」分，而不是按代码目录分。
enum LogCategory: String, CaseIterable, Sendable {
    case intent
    case session
    case image
    case ui
}

/// 日志门面。
///
/// 三条纪律：只记标识不记内容、URL 只留 `scheme://host`、里程碑一律带上「当时在不在前台」——
/// 最后这条是判断整屏接管到底有没有发生的主要依据，一次运行里最想知道的往往就是它。
///
/// 不复刻 mac 的落盘环形日志：本 App 没有任何读它们的入口（R14 禁掉调试入口），
/// 验收本来就用系统日志工具看实时流，`os.Logger` 已经给了。
enum PickerLog {

    static let subsystem = "com.peekpick.app"

    static func logger(_ category: LogCategory) -> Logger {
        Logger(subsystem: subsystem, category: category.rawValue)
    }

    /// URL 缩成 `scheme://host[:port]`。路径与查询串一律不留——签名常常就在查询串里。
    static func address(_ url: URL?) -> String {
        guard let url,
              let scheme = url.scheme?.lowercased(),
              let host = url.host,
              !host.isEmpty
        else { return "(无地址)" }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    /// 会话标识只留前 8 位：够在日志里对照，又不必把整条标识抄进系统日志。
    static func shortID(_ id: String) -> String {
        id.isEmpty ? "(无)" : String(id.prefix(8))
    }

    /// 里程碑行。`isForeground` 取自 `systemContext.currentMode`，不是 App 自己猜的。
    static func milestone(_ event: String, isForeground: Bool) -> String {
        "\(event) mode=\(isForeground ? "foreground" : "background")"
    }

    static func describe(_ outcome: PickOutcome) -> String {
        switch outcome {
        case .picked(let selection):
            return "settle picked ordinal=\(selection.sessionOrdinal)"
        case .cancelled(let reason):
            return "settle cancelled reason=\(reason.rawValue)"
        case .needsMore:
            return "settle needsMore"
        }
    }

    static func describe(_ failure: ImageFetchFailure) -> String {
        switch failure {
        case .invalidURL: return "invalidURL"
        case .blockedByPolicy(let rejection): return "blockedByPolicy \(rejection)"
        case .notFound: return "notFound"
        case .httpStatus(let code): return "httpStatus \(code)"
        case .payloadTooLarge(let limit): return "payloadTooLarge \(limit)"
        case .transport(let transport): return "transport \(transport)"
        case .insecureConnectionBlocked: return "insecureConnectionBlocked"
        case .decodeFailed: return "decodeFailed"
        }
    }
}
