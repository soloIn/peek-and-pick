import SwiftUI
import PeekPickCore

/// 一张卡 = 一整屏，但是**一张真的卡片**：圆角、玻璃卡身、贴着图的名字。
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
        // 常态不另画边：玻璃自带的那一圈边缘就是卡片的轮廓，再叠一条只会让它变成
        // 「一个带描边的框」。浅色下玻璃边界偏弱是材质本身的性质，不该用一条假边去补。
        .overlay {
            // 选中是唯一需要说明的状态，说明方式只有一圈描边——没有文案，没有徽标。
            // 用 opacity 而不是 if：条件插入会让描边在动画里跳一下位置。
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(Color.accentColor, lineWidth: 2.5)
                .opacity(isConfirmed ? 1 : 0)
                .allowsHitTesting(false)
        }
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

    // MARK: 贴卡的那件东西

    /// 文件名压在图片下沿，不占布局。只有图片状态才有意义——文本卡的正文本身就是内容，
    /// 再叠一个名称属于重复信息；失败卡自己已经把名称说清楚了。
    ///
    /// 序号**不**贴在卡上：顶栏右上已经有「3 / 12」，同一件事说两遍会让卡片多一个
    /// 需要解释的元素。卡片靠位置本身表达「这是第几张」——它就在那一屏上。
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
                    // overlay 贴在图片自己的边界上，不是卡片边界——名称跟着图走，
                    // 竖图上下有留白时它也不会飘到留白里。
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
                    // 上边距和左右同一个值：以前这里是 56，为的是让开左上角的序号徽标；
                    // 徽标去掉之后，正文可以从卡片内侧的常规留白开始。
                    .padding(.top, 24)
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
