import SwiftUI

/// 没人驱动时 App 的样子：它只解释自己为什么什么都没做。
///
/// 不含按钮、不含演示、不含调试入口（R14）——一个「试用」入口会让 App 在快捷指令之外
/// 也有一个能活下去的界面，而它本来就不该有。
struct EmptyStateView: View {

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.stack.badge.play")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.tertiary)

            Text("Peek & Pick")
                .font(.title2.weight(.semibold))

            Text("在快捷指令中调用「预览并选择」")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .combine)
    }
}
