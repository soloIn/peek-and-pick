import Foundation

/// 根视图该渲染什么。
///
/// R14 的全部内容就是这一个判断：**只有存在挂起会话时才有选择器**。
/// 它脱离 SwiftUI 单独存在，是为了能被断言——「会话收口后屏幕回到空态」这条
/// 一旦破了，用户会看到一张活着的僵尸选择器，而在界面上很难一眼看出来。
enum RootMode: Equatable {
    case empty
    case picker(SessionStore.Presented)

    init(presented: SessionStore.Presented?) {
        if let presented {
            self = .picker(presented)
        } else {
            self = .empty
        }
    }

    /// 会话换了一轮，上一轮的位图就必须丢掉；同一会话续加载则继续复用（AE7）。
    ///
    /// 判据是「变了」而不是「变 nil」：被新调用抢占时 `present(nil)` 与 `present(new)`
    /// 在同一次同步更新里合并成 A -> B，中间那个 nil 根本不会被观察到。
    /// 单独放在这里是为了能被断言——写错成 `newKey == nil` 时界面上完全看不出来，
    /// 只有用户会发现新批次第 N 张显示的是上一批的图。
    static func shouldResetImages(from oldKey: String?, to newKey: String?) -> Bool {
        oldKey != newKey
    }
}
