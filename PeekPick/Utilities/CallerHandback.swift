import os
import UIKit

/// 把前台交还给调用方（快捷指令）。
///
/// 这一步系统不替我们做，而且很容易误以为它会做：intent 被拉到前台之后，`perform()`
/// 返回时系统交回的是**控制权**，屏幕仍留在本 App，快捷指令在后台继续跑。于是用户
/// 看到的是「选完了，进了一个没内容的 App」，而工作流其实已经往下走了——两边都像卡死。
/// 同一件事在别的 App 上被当作缺陷报过（Scriptable 1.8 在 iOS 27 上：动作跑完了、
/// 输出也交回去了，App 却留在前台），`OpenIntent` 更是设计如此：把用户送进目标 App
/// 本来就是它的目的。所以「看完图回快捷指令」只能由我们自己走。
///
/// 走的是 `shortcuts://`：公开 scheme，不碰私有选择器。运行时如果那里正有一条快捷指令
/// 在跑，打开后看到的就是它，接着往下执行——「回到快捷指令」的字面意思。
enum CallerHandback {

    static let shortcutsURL = URL(string: "shortcuts://")!

    /// 只在前台时走：从后台把自己弹回来，会把用户正在做的事顶掉。
    /// 「退到后台」本来就是用户自己的离开动作，不需要我们再补一脚。
    @MainActor
    static func toShortcuts() {
        guard UIApplication.shared.applicationState == .active else {
            PickerLog.logger(.session).notice("handback skipped: app not active")
            return
        }
        PickerLog.logger(.session).notice("handback -> shortcuts")
        UIApplication.shared.open(shortcutsURL, options: [:]) { opened in
            guard !opened else { return }
            // 打不开不是灾难：空态上还有一个「打开快捷指令」，用户不会被困住。
            PickerLog.logger(.session).error("handback failed: shortcuts not opened")
        }
    }
}
