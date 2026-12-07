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

    /// 收尾。故意只留一句话和一句提示：这里不需要按钮——出口是上滑手势，
    /// 而「再给一个按钮」会让这一屏又变成一个要读的界面。
    private func settled(_ note: String) -> some View {
        Group {
            Image(systemName: "checkmark.circle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)

            Text("可上滑离开")
                .font(.footnote)
                .foregroundStyle(.tertiary)
        }
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(note)。可上滑离开本 App")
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
