import Foundation
import PeekPickCore

/// 空态那行占用文案。
///
/// 抽成纯函数是为了让数字可测：`ByteCountFormatter` 的输出跟着区域设置走，而这个 App
/// 只有中文一种文案，尺寸换算、上限、以及 0 这样的边界都该被单测钉住。
enum CacheUsageText {

    /// 预算本身就是一句文案的上限，所以这里只引常量，不再另存一个数。
    static let limit = DiskCacheBudget.standardBytes

    /// 「缓存 12.3 MB / 500 MB」
    static func usage(bytes: Int) -> String {
        "缓存 \(size(bytes)) / \(size(limit))"
    }

    /// 读屏用的完整句式。
    ///
    /// 不能把上面那行直接交给 VoiceOver：斜杠会被逐字念成「M B 斜杠」，听不出
    /// 哪一个是已经用掉的、哪一个是上限。
    static func accessibilityLabel(bytes: Int) -> String {
        "已用 \(size(bytes))，共 \(size(limit))"
    }

    /// 字节数换成人读的尺寸。
    ///
    /// 0 走的是 `0 B`——「0 MB」读起来像是没有这个缓存层，而它其实在、只是空的。
    static func size(_ bytes: Int) -> String {
        let value = max(bytes, 0)
        guard value >= 1024 else { return "\(value) B" }
        let kilobytes = Double(value) / 1024
        guard kilobytes < 1000 else {
            return trimmed(kilobytes / 1024) + " MB"
        }
        return trimmed(kilobytes) + " KB"
    }

    /// 去掉小数点后那位 0：`500.0` 该写成 `500`，而 `12.3` 要留着。
    private static func trimmed(_ value: Double) -> String {
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}
