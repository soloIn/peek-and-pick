import Foundation

/// 快捷指令把布尔值传进文本参数时的那层翻译。
///
/// 为什么「还有更多」不声明成 `Bool`：Shortcuts 把 `Bool` 参数一律渲染成开关，而开关
/// 不接受魔法变量——于是这个值只能靠人每次手动点，没法由上一轮的 `状态` 推出来。文本
/// 参数可以放变量，代价是布尔在那条管道上被转成了字面量，所以这里要把各种写法认回来。
///
/// 认的是三类来源：Shortcuts 布尔转文本（`true` / `false`，中文环境可能给「真」/「假」）、
/// 数字（`1` / `0`）、以及人手动敲的中英文词。
public enum BooleanFlag {

    /// 认得出「是」返回 true，认得出「否」返回 false。
    ///
    /// 两条默认值的方向是刻意相反的：**空**返回 false（参数没填 = 没有下一批，与
    /// `default: false` 同义）；**认不出的非空写法**返回 true。理由在失败后果的不对称：
    /// 把「有更多」误判成 false，末尾那张卡会变成「已无更多」，续加载入口直接消失，
    /// 用户没有任何自救手段；误判成 true 只是多一个「还有更多」按钮，点下去走
    /// `needsMore`、调用方拿回会话标识，下一轮就能纠正。
    public static func parse(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !text.isEmpty else { return false }

        switch text {
        case "true", "yes", "y", "on", "1", "是", "真", "有":
            return true
        case "false", "no", "n", "off", "0", "否", "假", "无", "没有":
            return false
        default:
            // 绑进来的可能是任意数字（例如剩余批次数），非零即「还有」。
            if let number = Int(text) { return number != 0 }
            return true
        }
    }
}
