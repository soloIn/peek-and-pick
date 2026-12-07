import SwiftUI

/// 没人驱动时 App 的样子：它只解释自己为什么什么都没做。
///
/// 没有演示、没有试玩、没有调试入口（R14）——一个「试用」入口会让 App 在快捷指令之外
/// 也有一个能活下去的界面，而它本来就不该有。
///
/// 唯一的那个按钮不是入口，是**出口**：终态收口后我们会自己跳回快捷指令，但这一步
/// 若没能成（系统拒开、用户恰好把 App 切到过后台），没有它，用户就困在一张没有内容的页上。
struct EmptyStateView: View {

    /// 终态收口后到真正跳走之间的那零点几秒。这一态不该再显示「在快捷指令中调用」——
    /// 用户刚刚就是从快捷指令来的，再教一遍只会让人以为前面那次白做了。
    var isHandingBack: Bool = false
    var onOpenShortcuts: (@MainActor () -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            if isHandingBack {
                handingBack
            } else {
                idle
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    private var handingBack: some View {
        Group {
            ProgressView()
                .controlSize(.large)
            Text("正在返回快捷指令…")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("正在返回快捷指令")
    }

    private var idle: some View {
        Group {
            Image(systemName: "rectangle.stack.badge.play")
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Text("Peek & Pick")
                .font(.title2.weight(.semibold))

            Text("在快捷指令中调用「预览并选择」")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if let onOpenShortcuts {
                Button("打开快捷指令", action: onOpenShortcuts)
                    .buttonStyle(.bordered)
                    .padding(.top, 6)
                    .accessibilityHint("离开本 App，回到快捷指令继续执行")
            }
        }
    }
}
