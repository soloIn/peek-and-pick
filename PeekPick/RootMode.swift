import Foundation

/// 根视图里**选择器那一层**该渲染什么（底片那一层不看它，见 `RootView`）。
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
}
