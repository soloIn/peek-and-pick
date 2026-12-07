import SwiftUI
import PeekPickCore

/// 一张卡 = 一整屏，但是**一张真的卡片**：圆角、玻璃卡身、贴卡的序号徽标。
///
/// 之前这里是一条 `Color.black` 铺满，图片 aspectFit 居中——结果竖图上下各留一百多 pt
/// 的纯黑，那空白和屏幕底色同一个值，在视觉上等于「什么都没有」。现在同样的空白属于
/// 卡片的玻璃卡身，是留白而不是缺口。
///
/// 为什么不用固定深色卡底：玻璃要跟着系统深浅走，浅色模式下给一张深灰卡会让整屏像贴纸。
/// 玻璃自己会随环境取样，卡身因此没有「颜色」这个属性。
///
/// 图片仍然 aspectFit，不裁切。照抄 mac 的 `.fill` 在这里是错的——mac 的卡片宽度是按
/// 图片宽高比算的，它的 fill 从不裁图；搬到固定屏宽上，竖长图会被上下切掉，而用户选
/// 回去的是整张图，预览这一步就白看了。
struct CardView: View {

    private static let cornerRadius: CGFloat = 24

    let candidate: PreviewCandidate
    /// 1-based，全会话序号。
    let position: Int
    let total: Int
    let state: ImageLoader.State
    /// 第一次点按之后、第二次点按之前的那一态。它的全部表现就是一圈主题色描边。
    let isConfirmed: Bool
    /// 传 `nil` 表示这张卡不接受点选。浏览里永远是有的；保留可选是为了让「按不动的卡」
    /// 不至于被读屏读成一个必然无效的按钮。
    let onSelect: (() -> Void)?
    /// 传 `nil` 表示这一层不给重试入口。
    let onRetry: (() -> Void)?

    var body: some View {
        interactive(plate)
    }

    private var plate: some View {
        ZStack {
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipShape(.rect(cornerRadius: Self.cornerRadius, style: .continuous))
        .glassEffect(.regular, in: .rect(cornerRadius: Self.cornerRadius, style: .continuous))
        .overlay {
            // 常态有一条 0.5pt 的边：玻璃在纯白背景上几乎没有轮廓，浅色模式下整张卡会
            // 溶进屏幕里，只剩图片浮着。这条线把卡片的边界重新画出来，深色下则几乎看不见。
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .overlay {
            // 选中是唯一需要说明的状态，说明方式只有一圈描边和变色的序号。
            // 用 opacity 而不是 if：条件插入会让描边在动画里跳一下位置。
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 2.5)
                .opacity(isConfirmed ? 1 : 0)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            // 图片就位后徽标交给图片自己（见 `content`）：图片 aspectFit 之后上下可能
            // 留出一百多 pt，徽标留在卡片角上会孤零零飘在留白里，和 mac 那种「压在图上」
            // 的位置对不上。没有图片时（加载中、失败、文本卡）才贴卡片角。
            if !hasImage {
                indexBadge.padding(10)
            }
        }
    }

    /// 图片已经就位。只有这一种形态把徽标交给图片自己摆。
    private var hasImage: Bool {
        guard !candidate.isText else { return false }
        if case .image = state { return true }
        return false
    }

    /// 点选与它的读屏等价物只在真的有动作时才挂上去。
    /// 「按不动的按钮」比「读成一张卡」更糟：前者会让读屏给出一个必然无效的转子动作。
    @ViewBuilder
    private func interactive<Content: View>(_ content: Content) -> some View {
        if let onSelect {
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: onSelect)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onSelect() }
                .accessibilityAction(named: Text(isConfirmed ? "确认这一张" : "选择")) { onSelect() }
                .accessibilityActions { retryAction }
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityActions { retryAction }
        }
    }

    private var accessibilityLabel: String {
        let base = candidate.accessibilityLabel(position: position, total: total)
        return isConfirmed ? "\(base)，已选中，再点一次确认" : base
    }

    @ViewBuilder
    private var retryAction: some View {
        if case .failed = state, let onRetry {
            Button("重试") { onRetry() }
        }
    }

    // MARK: 贴卡的两件东西

    /// 序号回到卡片左上角，和 mac 同一个位置、同一个理由：它是这张卡的身份，
    /// 不是「页面在第几屏」。放在顶栏右上时，用户没法从卡片本身认出这是第几张。
    private var indexBadge: some View {
        Text("\(position)")
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(isConfirmed ? Color.white : Color.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .glassEffect(
                isConfirmed ? .regular.tint(Color.accentColor) : .regular,
                in: .capsule
            )
            .accessibilityHidden(true)
    }

    /// 文件名压在图片下沿，不占布局。只有图片状态才有意义——文本卡的正文本身就是内容，
    /// 再叠一个名称属于重复信息；失败卡自己已经把名称说清楚了。
    private func nameCaption(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 16)
            .padding(.bottom, 8)
            .background(
                LinearGradient(
                    colors: [.black.opacity(0), .black.opacity(0.62)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    // MARK: 内容

    @ViewBuilder
    private var content: some View {
        if candidate.isText {
            textCard
        } else {
            switch state {
            case .image(let image):
                Image(decorative: image.cgImage, scale: 1, orientation: .up)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay(alignment: .topLeading) {
                        indexBadge.padding(8)
                    }
                    // overlay 贴在图片自己的边界上，不是卡片边界——所以名称和序号都跟着图走，
                    // 竖图上下有留白时它们也不会飘到留白里。
                    .overlay(alignment: .bottom) {
                        if let title = candidate.title {
                            nameCaption(title)
                        }
                    }

            case .idle, .loading:
                loadingPlate

            case .nonImage(let mime):
                // 缩略图还没到、或者根本出不来：先把自己的身份说清楚，不留空白。
                placeholder(systemImage: "doc", detail: mime)

            case .failed(let failure):
                failureCard(failure)
            }
        }
    }

    private var loadingPlate: some View {
        ProgressView()
            .controlSize(.large)
            .tint(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
    }

    private var textCard: some View {
        let trimmed = candidate.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return Group {
            if trimmed.isEmpty {
                // 空文本给一个明确的占位词，而不是一张什么都没有的卡（AE2）。
                placeholder(systemImage: "text.alignleft", detail: "空白文本")
            } else {
                Text(candidate.rawValue)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 24)
                    // 56 = 序号徽标那一条的高度。以前顶栏浮在上面占到 103，所以要 120；
                    // 现在卡是自己的容器，只需要让开徽标。
                    .padding(.top, 56)
                    // 按行截断：底边渐隐是唯一能让「还有下文」看得出来、又不引入滚动的处理。
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .black, location: 0),
                                .init(color: .black, location: 0.88),
                                .init(color: .clear, location: 1)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
            }
        }
    }

    private func placeholder(systemImage: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
            Text(detail)
                .font(.footnote.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    private func failureCard(_ failure: ImageFetchFailure) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
            Text(failure.shortDescription)
                .font(.callout)
                .multilineTextAlignment(.center)
            // 失败卡仍然可以被选中——调用方可能在别处能处理它（AE5）。
            if let onRetry {
                Button("重试", action: onRetry)
                    .buttonStyle(.bordered)
                    // 读屏走卡片上的具名动作，不在这里重复一个可聚焦元素。
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
