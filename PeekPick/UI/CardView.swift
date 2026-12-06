import SwiftUI
import PeekPickCore

/// 一张卡。按内容分派：文本、图片、非图片（缩略图或退化）、失败。
///
/// 图片一律 aspectFit 居中、不裁切。不能照抄 mac 的 `.fill`——mac 的卡片宽度是按图片
/// 宽高比算出来的，它的 fill 从不裁图；搬到固定屏宽的卡框上，竖长壁纸会被上下裁掉，
/// 而用户选回去的是整张图，预览这一步就白看了。
struct CardView: View {

    let candidate: PreviewCandidate
    /// 1-based，全会话序号。
    let position: Int
    let total: Int
    let state: ImageLoader.State
    /// 传 `nil` 表示这张卡不接受点选——确认屏就是这种：它已经是被选中的那一步。
    /// 之前传的是空闭包，于是卡片仍带着「按钮」特征和具名「选择」动作，双击毫无反应。
    let onSelect: (() -> Void)?
    /// 传 `nil` 表示这一层不给重试入口——确认屏就不给，那里再点重试没有意义。
    /// 之前传的是空闭包，于是失败卡上画出了一个按了什么都不发生的按钮。
    let onRetry: (() -> Void)?

    var body: some View {
        interactive(card)
    }

    private var card: some View {
        VStack(spacing: 12) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // 名称为空时不显示标签，也不回退成 URL 尾段（R5）。
            if let title = candidate.title {
                Text(title)
                    .font(.subheadline)
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }
        }
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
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
                .accessibilityLabel(candidate.accessibilityLabel(position: position, total: total))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { onSelect() }
                .accessibilityAction(named: Text("选择")) { onSelect() }
                .accessibilityActions { retryAction }
        } else {
            content
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(candidate.accessibilityLabel(position: position, total: total))
                .accessibilityActions { retryAction }
        }
    }

    @ViewBuilder
    private var retryAction: some View {
        if case .failed = state, let onRetry {
            Button("重试") { onRetry() }
        }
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
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 8)

            case .idle, .loading:
                skeleton

            case .nonImage(let mime):
                // 缩略图还没到、或者根本出不来：先把自己的身份说清楚，不留空白。
                placeholder(systemImage: "doc", detail: mime)

            case .failed(let failure):
                failureCard(failure)
            }
        }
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
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 24)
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

    private var skeleton: some View {
        ZStack {
            Color(.tertiarySystemBackground)
            ProgressView()
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 8)
        .accessibilityHidden(true)
    }

    private func placeholder(systemImage: String, detail: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
            Text(detail)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityHidden(true)
    }

    private func failureCard(_ failure: ImageFetchFailure) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            Text(failure.shortDescription)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            // 失败卡仍然可以被选中——调用方可能在别处能处理它（AE5）。
            // 只有真正能重试的那一层才画这个按钮。
            if let onRetry {
                Button("重试", action: onRetry)
                    .buttonStyle(.bordered)
                    // 读屏走卡片上的具名动作，不在这里重复一个可聚焦元素。
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
