import SwiftUI

/// 没人驱动时 App 的样子：它只解释自己为什么什么都没做。
///
/// 没有演示、没有试玩、没有调试入口（R14）——一个「试用」入口会让 App 在快捷指令之外
/// 也有一个能活下去的界面，而它本来就不该有。
///
/// 两种空白要分开说：
/// - `settledNote` 有值 = 上一轮刚办完，卡片刚飞走。这时说的是「办完了」，而不是
///   「怎么用」——用户两秒前才用过，再教一遍像是在否认他刚才那次操作。
/// - 否则 = 用户自己点开了 App。这时说「怎么用」，并给一个去快捷指令的出口。
struct EmptyStateView: View {

    /// 上一轮怎么结束的。由会话表给出，退场动画结束后仍留着，直到下一轮开始。
    var settledNote: String?
    var onOpenShortcuts: (@MainActor () -> Void)?

    var body: some View {
        VStack(spacing: 14) {
            if let settledNote {
                settled(settledNote)
            } else {
                idle
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
    }

    /// 收尾。上一版这里故意不放按钮，理由是「出口是上滑手势，多一个按钮就多一段要读的东西」。
    /// 那个理由只对了一半：手势是用户天生会做，但**这一屏不一定是他自己进来的**——
    /// 他多半是从快捷指令被拉进来的，选完想知道「接下来去哪儿」，屏幕给他的却只有一个勾。
    /// 系统确实在状态栏留了「◀ 快捷指令」，但那是全屏最不显眼的一个角。
    /// 所以补一个显式出口：它不是「返回」（我们不知道调用方是谁），而是「去快捷指令」，
    /// 从 Spotlight 进来的人点它也不算被送错地方——那就是他要去的地方。
    private func settled(_ note: String) -> some View {
        Group {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)

            if let onOpenShortcuts {
                Button("打开快捷指令", action: onOpenShortcuts)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 6)
                    .accessibilityHint("去看这次选择的结果，继续跑工作流")
            }

            Text("或上滑离开")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .multilineTextAlignment(.center)
        // 不做 `.combine`：那会把按钮并进一个读屏元素里，收尾态唯一的出口就点不到了。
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
                    .accessibilityHint("离开本 App，去快捷指令里继续")
            }
        }
    }
}
