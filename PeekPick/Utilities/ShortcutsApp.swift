import UIKit

/// 打开快捷指令 App。**只作为出口按钮存在，不再是终态后的自动动作。**
///
/// 上一版在这里自动把用户送进快捷指令，理由看起来充分：`perform()` 返回时系统只交回
/// 控制权、屏幕还留在本 App。但那个理由推不出「送去快捷指令」——入口多半是 Spotlight
/// 或控制中心，用户根本没在快捷指令里，把他送进去等于打开了一个无关的 App。
///
/// 而「回到上一个 App」这件事，iOS 没有公开 API 可做（`continueInForeground` 只有进的
/// 一半）。所以自动跳转整个删掉，只留这一个按钮：谁想去看工作流的结果，谁自己点。
enum ShortcutsApp {

    static let url = URL(string: "shortcuts://")!

    @MainActor
    static func open() {
        UIApplication.shared.open(url, options: [:]) { opened in
            guard !opened else { return }
            PickerLog.logger(.session).error("open shortcuts failed")
        }
    }
}
