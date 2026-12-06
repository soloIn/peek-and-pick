import SwiftUI
import PeekPickCore

/// 确认屏：让「我选的是这张」在一屏内被确认，并且只有一个主出口（R11）。
///
/// 卡片与浏览态是同一张，只是放大定格；顶部栏原样保留——标题与位置指示让用户还记得
/// 自己在第几张，而取消入口只能挂在顶栏左侧（R11 说的「独立于两者」就是它）。
struct ConfirmView: View {

    let title: String?
    let positionText: String
    let positionAccessibilityLabel: String
    let candidate: PreviewCandidate
    let position: Int
    let total: Int
    let state: ImageLoader.State
    let onReturnToShortcut: () -> Void
    let onReselect: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PickerTopBar(
                title: title,
                positionText: positionText,
                positionAccessibilityLabel: positionAccessibilityLabel,
                onCancel: onCancel
            )
            .accessibilitySortPriority(0)

            CardView(
                candidate: candidate,
                position: position,
                total: total,
                state: state,
                // 确认态上再点卡片没有任何含义：这里已经是被选中的那一步。
                // 传 nil 而不空闭包，卡片才不会带着「按不动的按钮」特征被读出来。
                onSelect: nil,
                // 这一层没有取图能力，也就没有重试可给：传 nil，卡片不画那个按钮。
                onRetry: nil
            )
            .accessibilitySortPriority(3)

            VStack(spacing: 10) {
                Button("返回快捷指令", action: onReturnToShortcut)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                    .accessibilitySortPriority(2)
                    .accessibilityHint("把这一项交回快捷指令，继续执行后面的步骤")

                Button("重选", action: onReselect)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .frame(maxWidth: .infinity)
                    .accessibilitySortPriority(1)
                    .accessibilityHint("回到卡片流，换一张")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .background(Color(.systemBackground))
    }
}
