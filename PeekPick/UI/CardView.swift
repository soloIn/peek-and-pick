import SwiftUI
import PeekPickCore

/// 一张卡 = 一屏减去四周 8pt（内缩在 `PickerView.pageBleed`：玻璃需要一圈站得住的边界）。
///
/// 版式是三件事叠起来的结果：
/// 1. 图片按比例缩放（aspectFit，绝不裁），在**通知下沿与圆角起点之间垂直居中**；
/// 2. 序号和名称合成一颗玻璃胶囊，**浮在图片之上**、贴卡片底部，序号在前、名称在后；
/// 3. 卡角与屏幕圆角同心，滑动时露出的就是这一圈。
///
/// **为什么信息条浮在图片上，而不是在它下面占一行。** 占一行要从图片里拿走约 65pt。
/// 竖图受宽度约束，这笔账看不出来；比 1:2 更长的图受高度约束，那是实打实少掉的一截，
/// 而长图恰恰是最需要看清的。浮起来之后这段高度全部还给了图片。代价有两个，都接受：
/// 胶囊盖住照片底部一条，以及名称又回到了照片上——但这次它坐在玻璃上，可读性由材质
/// 保证而不是由「压在纯色留白上」保证，系统自己的快捷指令底栏就是这么做的。
///
/// **为什么改成居中（以前是底对齐）。** 底对齐把左右两侧空出来的高度**全堆在上方**：
/// 一张 1.6:1 的竖图在这块屏上要空出 230pt 以上，照片整个沉在屏幕下半部分，上方是一块
/// 什么都没发生的白。居中之后上下各空一半，重心回到画面中间，也顺手让「顶部那条通知
/// 压不压得住照片」不再取决于每张图的宽高比。
///
/// 代价几乎为零：放图的盒子只少了 41pt，比 1:2.1 更短的图（3:4、4:5、9:16 都在里面）
/// 一张都不缩，只有整屏截图那一类会小 3% 左右。换来的是每张图整体上移约 100pt。
///
/// **为什么不再用固定深色卡底。** 底色交回系统（深色纯黑、浅色纯白），照片自己在任何底色上
/// 都是主角；压一层深灰只会让浅色模式下出现一块突兀的黑板。
///
/// **为什么图片仍然 aspectFit 不裁切。** 照抄 mac 的 `.fill` 在这里是错的——mac 的卡片
/// 宽度是按图片宽高比算的，它的 fill 从不裁图；搬到固定屏宽上，竖长图会被上下切掉，
/// 而用户选回去的是整张图，预览这一步就白看了。
struct CardView: View {

    /// 卡片圆角只在滑动中可见，所以这个值只影响「滑动时的样子」。
    ///
    /// **不写死半径。** 卡片与屏幕等大，任何固定的半径都会和屏幕自己的圆角错位：取 44 时
    /// 卡角落在屏幕圆角之外、被屏幕切掉，对角线上留下约 4.5pt 的底色月牙，玻璃那圈高光
    /// 也在这里被切断（这就是上一版左下角那道悬空弧线）；取 56 则反过来，卡角比屏幕弯得缓，
    /// 四个角各留一枚更小的月牙。差值随机型变（屏幕圆角约 47–55pt），没有哪个常数是对的。
    ///
    /// `ConcentricRectangle` 让卡角直接跟所在容器的圆角走，静止时两张弧完全重合，
    /// 月牙和高光断口一起消失；滑动时露出的边缘曲率与设备自身一致。
    ///
    /// 它在解析不出容器半径时会退化成直角——那个退化状态同样是干净的（四个角由屏幕自己切），
    /// 只是滑动的边缘不带弧度。没有第三种坏结果。
    private static let cardShape = ConcentricRectangle()

    /// 内容区的上边：系统那条进度通知的下沿。
    ///
    /// **观测值，不是推导结果。** 真机上量到的位置是屏幕顶往下约 96pt（快捷指令运行时
    /// 那条白底的「停止」胶囊）。它不归我们管，也没有任何 API 能读到它的高度：
    /// `IntentSystemContext` 只有 currentMode / isVoiceOnly / locale / preciseTimestamp。
    /// 所以这个数换机型、换 iOS 版本都要重看，写法上按「2pt 一档、少了会被压住」调。
    ///
    /// 96 是屏幕坐标，卡片自己离屏幕顶 8pt（`PickerView.pageBleed`），所以这里减掉。
    ///
    /// 值得说明的是：改成垂直居中之后，这个数**错一半代价**——偏 20pt 只让内容整体偏 10pt。
    /// 以前它是整块下移的距离，错 20pt 就是实打实压住 20pt 的照片。
    private static let contentTopEdge: CGFloat = 88

    /// 内容区的下边：屏幕圆角的起点（设备圆角半径约 55pt，同样减掉卡片那 8pt）。
    ///
    /// 它只参与「中线在哪」的计算，不是一条硬边界——见 `contentTopInset`。
    private static let contentBottomEdge: CGFloat = 47

    /// 让内容居中用的上内边距。
    ///
    /// 在 `[contentTopEdge, 卡片高 − contentBottomEdge]` 之间居中，与「把盒子整体下移
    /// `contentTopEdge − contentBottomEdge`」是同一件事：两个区间的中点相同。
    ///
    /// 差别只在**最大高度**。真的上下都留白的话，盒子只有 701 高，比 1:2.1 更长的图
    /// 会被压小——而且是既缩高又缩窄，两侧各空出一条白边，比让它压进圆角难看得多。
    /// 下边那条留白本来只是为了不把照片塞进屏幕圆角，而一张铺满宽度的照片压在圆角上
    /// 是正常的（系统相册里就是这样）。所以只让上边。
    private static let contentTopInset: CGFloat = contentTopEdge - contentBottomEdge

    /// 浮层胶囊底边离卡片底边的余量，加在安全区之上。
    private static let captionGap: CGFloat = 8
    /// 胶囊自身的高度（footnote 一行 + 上下各 9 的内边距）。
    ///
    /// 只有一个用处：让文本卡的正文躲开它。图片卡不需要这个数——图片本来就该铺到胶囊底下。
    private static let captionHeight: CGFloat = 34

    let candidate: PreviewCandidate
    /// 1-based，全会话序号。
    let position: Int
    let total: Int
    let state: ImageLoader.State
    /// 第一次点按之后、第二次点按之前的那一态。它的全部表现就是一圈主题色描边。
    let isConfirmed: Bool
    /// 底部信息条要给 Home 指示条让出的距离，由容器把真实安全区传进来。
    ///
    /// 卡片是铺满屏幕的，安全区在它这儿不存在了——但文字不能压到指示条上，
    /// 所以这一份 inset 必须原样交回到信息条手上。
    let bottomInset: CGFloat
    /// 传 `nil` 表示这张卡不接受点选。浏览里永远是有的；保留可选是为了让「按不动的卡」
    /// 不至于被读屏读成一个必然无效的按钮。
    let onSelect: (() -> Void)?
    /// 传 `nil` 表示这一层不给重试入口。
    let onRetry: (() -> Void)?

    var body: some View {
        interactive(plate)
    }

    private var plate: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 裁切与卡身共用同一个形状：卡角跟屏幕圆角走（见 `cardShape`）。
            .clipShape(Self.cardShape)
            // 玻璃跟着卡走。它在两处显形：卡片四周那圈 8pt 的边缘，以及深色模式下
            // 竖图留白处比纯黑略亮的一层——那圈 8pt 内缩本来就是给它让的。
            .glassEffect(.regular, in: Self.cardShape)
            // 信息条浮在内容之上，不参与布局：图片因此拿到整张卡的高度。
            .overlay(alignment: .bottomLeading) { caption }
            // 选中是唯一需要说明的状态，说明方式只有一圈描边——没有文案，没有徽标。
            // 用 opacity 而不是 if：条件插入会让描边在动画里跳一下位置。
            .overlay {
                Self.cardShape
                    .stroke(Color.accentColor, lineWidth: 2.5)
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

    // MARK: 浮层信息条

    /// 序号在前、名称在后，一颗浮在内容之上的玻璃胶囊。
    ///
    /// 它一度是压在一整条留白上的信息行（占掉约 65pt）。改成浮层换来两件事：
    /// 高度还给图片；可读性从「压在一块纯色留白上」换成「压在自己的一块玻璃上」——
    /// 胶囊会把底下的照片虚化，浅色照片上白字读不清那个老问题（「海边草坡」那类）
    /// 由材质解决，不再看任何一张图的脸色。
    ///
    /// 左对齐而不是居中：数字是「我在第几张」的唯一线索，它的横坐标必须固定。
    /// 居中的胶囊宽度随名称长短变，数字会跟着左右跑。同理数字用等宽数位——
    /// 10 与 11 的位宽一致，滑过九宫格边界时它不会抖一下。
    private var caption: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text("\(position)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(isConfirmed ? Color.accentColor : Color.secondary)
            if let title = displayedTitle {
                Text("·")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
                Text(title)
                    .font(.footnote)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        // 材质是这张卡唯一为可读性付的钱：文字永远落在玻璃上，不落在照片的任意一种颜色上。
        .glassEffect(.regular, in: .capsule)
        .padding(.leading, 20)
        // 浮层要离卡片底边留一口气，并且让开 Home 指示条。
        .padding(.bottom, captionBottomPadding)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// 胶囊底边离卡片底边的距离：安全区（Home 指示条）之上再浮起来一点。
    ///
    /// 没有指示条的机型（inset 为 0）也留一点，否则胶囊贴到屏幕边上。
    private var captionBottomPadding: CGFloat {
        max(bottomInset, 12) + Self.captionGap
    }

    /// 名称在这条信息里的去留。
    ///
    /// 文本卡片的正文本身就是内容：调用方把同一句话又当名称传一遍时（很容易发生），
    /// 底下再重复一次属于噪音。出现与正文不一致的名称时才显示——那时它是**标签**，
    /// 是调用方补充的、正文里没有的信息。
    private var displayedTitle: String? {
        guard let title = candidate.title else { return nil }
        guard candidate.isText else { return title }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBody = candidate.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedTitle == trimmedBody ? nil : title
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
                    // 居中：默认对齐就是 center，这里不再写 alignment。
                    //
                    // padding 加在 frame **外面**：它缩的是「可以用来放图的盒子」，
                    // 于是图片在盒子里居中，盒子就是从上边到下边那一段。
                    // 加在里面（先 padding 再 frame）等于什么都没做——frame 已经是无限大。
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, Self.contentTopInset)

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
                    // 和图片同一条基线：正文底对齐到内容区的下沿。
                    // 短文本因此读起来像这张卡的主体，而不是漂在屏幕中间的一段话。
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.horizontal, 24)
                    .padding(.top, Self.contentTopInset)
                    // 文本卡是唯一需要给浮层让位的：信息条不占布局了，正文若一路铺到卡片底，
                    // 最后两行就会被胶囊压住。让的正是「胶囊 + 它底下的安全区 + 一口气」。
                    .padding(.bottom, captionBottomPadding + Self.captionHeight + 16)
                    // 底对齐的代价是**溢出发生在上方**：超长文本的头部会被切掉。
                    // 一道顶部的淡出是唯一能让「上面还有」看得出来、又不引入滚动的处理。
                    // 文本没溢出时这块区域是空的，淡出看不见。
                    .mask(
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black, location: 0.08),
                                .init(color: .black, location: 1)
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
