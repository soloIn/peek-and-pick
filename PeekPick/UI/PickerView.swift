import SwiftUI
import PeekPickCore

/// 一屏一张、横向翻页。这个 App 的全部浏览界面都在这里。
///
/// 分页用 `ScrollView` + `.scrollTargetBehavior(.paging)` 而不是 `TabView(.page)`（KTD7）：
/// 后者的页面在 100 张时不保证懒加载。代价是滚动目标、位置绑定与容器级无障碍动作都得自己补。
///
/// 版式是「一张玻璃卡片铺满可用区，名称贴在图上」。卡片四周留 10pt 是这一版的关键：
/// 竖图上下本来就会留白，那空白以前和屏幕底色同色等于消失，现在它是卡身的一部分。
/// 卡身用 Liquid Glass 而不是固定深色——底色跟系统走，浅色模式下不会出现一块突兀的黑板。
struct PickerView: View {

    let presented: SessionStore.Presented
    @ObservedObject var store: SessionStore
    @ObservedObject var images: ImageLoader

    @State private var currentPage: PickerLayout.Page?
    /// 第一次点按把它定住，同一张再点一次才生效（R11）。
    /// 之前是一张独立的全屏确认页加两个按钮——那等于把「确认」做成了一次跳转。
    @State private var confirmedIndex: Int?
    /// 停在尾部状态卡上时的一次性续加载。落定后稍等一下再走，快速划过去不该触发。
    @State private var autoMoreTask: Task<Void, Never>?
    /// 退场进行到哪一拍了。分两拍是这一下好不好看的关键，见 `playExit()`。
    @State private var exitPhase: ExitPhase = .idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    init(
        presented: SessionStore.Presented,
        store: SessionStore,
        images: ImageLoader
    ) {
        self.presented = presented
        self.store = store
        self.images = images
        // 初始页取自会话快照：从第 5 项重进同一会话时，首帧就该落在第 5 项（AE7）。
        _currentPage = State(initialValue: PickerLayout(presented: presented).initialPage)
    }

    private var layout: PickerLayout { PickerLayout(presented: presented) }

    var body: some View {
        ZStack {
            // 底色交回系统：深色模式纯黑、浅色模式纯白。卡片的层次由玻璃自己给，
            // 不需要我们压一层深灰、再靠「比黑亮一档」去区分卡片和屏幕。
            Rectangle()
                .fill(.background)
                .ignoresSafeArea()

            GeometryReader { proxy in
                VStack(spacing: 0) {
                    PickerTopBar(
                        title: layout.title,
                        positionText: layout.positionText,
                        positionAccessibilityLabel: layout.positionAccessibilityLabel,
                        onCancel: {
                            // 顶栏取消是明确动作，先记一次交互再收口——收口本身会停表。
                            store.noteInteraction()
                            store.cancelByUser()
                        }
                    )
                    pager
                }
                // 退场的三件事都挂在整块界面（含顶栏）上，因为它是一张浮窗，不是一张卡：
                // 顶栏留在原地而卡片飞走，看起来像排版散架。
                .scaleEffect(exitScale, anchor: .bottom)
                .offset(y: exitOffset(in: proxy.size.height))
                .allowsHitTesting(store.dismissal == nil)
            }
        }
        .onAppear {
            // 冷启动时意图可能比视图先收口（极快的一次点按），那时退场已经开始。
            if store.dismissal != nil { playExit() }
        }
        .onChange(of: store.dismissal) { _, dismissal in
            guard dismissal != nil else { return }
            playExit()
        }
        .onDisappear { cancelAutoMore() }
        .transaction { transaction in
            // 减弱动态效果时，选中描边的出现退化为直接切换。
            if reduceMotion { transaction.disablesAnimations = true }
        }
    }

    // MARK: 分页容器

    private var pager: some View {
        // 先取出来：几何变化的换算闭包是 `@Sendable`，抓不了主 actor 上的环境值。
        let scale = displayScale
        return ScrollView(.horizontal) {
            LazyHStack(spacing: 0) {
                ForEach(layout.pages, id: \.self) { page in
                    pageView(page)
                        // 卡片内缩。竖图的图片宽度会少 20pt，但它的高度本来就不受屏高限制，
                        // 所以看得见的图并没有变小——消失的只是那圈「什么都没有」。
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .containerRelativeFrame(.horizontal)
                        .containerRelativeFrame(.vertical)
                        .id(page)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $currentPage)
        .scrollIndicators(.hidden)
        // 目标像素由这里的真实宽度算出来，核心永远不读屏幕尺寸（U5）。
        .onGeometryChange(for: Int.self) { proxy in
            ImageLoader.targetPixel(pointWidth: proxy.size.width, scale: scale)
        } action: { pixels in
            images.targetPixel = pixels
        }
        .onAppear { focus(on: layout.initialPage) }
        .onChange(of: currentPage) { _, page in
            if let page { focus(on: page) }
        }
        // 新一批到了就滑到它的第一张。这一跳以前是「视图被拆掉再重建」顺手完成的——
        // 那时每一轮续加载都要先闪一下空态。现在视图留着，这一步得自己走。
        .onChange(of: presented.loadedCount) { oldValue, newValue in
            guard newValue > oldValue else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                currentPage = layout.initialPage
            }
        }
        // 容器级的「上一张 / 下一张」：KTD7 放弃 `TabView` 之后必须自补的三件之一。
        // 缺了它，读屏用户在 100 张里只能一张张拉焦点过去。
        .accessibilityElement(children: .contain)
        .accessibilityLabel("候选项")
        .accessibilityAction(named: Text("下一张")) { step(by: 1) }
        .accessibilityAction(named: Text("上一张")) { step(by: -1) }
    }

    @ViewBuilder
    private func pageView(_ page: PickerLayout.Page) -> some View {
        switch page {
        case .candidate(let index):
            if presented.candidates.indices.contains(index) {
                CardView(
                    candidate: presented.candidates[index],
                    position: index + 1,
                    total: presented.loadedCount,
                    state: images.state(for: index),
                    isConfirmed: confirmedIndex == index,
                    onSelect: { handleTap(index: index) },
                    onRetry: { images.retry(index: index, candidate: presented.candidates[index]) }
                )
                .onAppear {
                    // 卡片真正出现在视野里才请求：非图片候选不进预取（U6）。
                    images.load(index: index, candidate: presented.candidates[index])
                }
                .onDisappear {
                    // 划走的卡不再等这一张。少了这一下，`cancel(index:)` 在生产里没有调用方，
                    // 每张出现过的卡都会把下载跑到完，可见的那张排在已放弃的传输后面。
                    images.cancel(index: index)
                }
            }
        case .tail:
            TailCardView(kind: layout.tailKind)
        }
    }

    // MARK: 点选

    /// 第一次点按只定格，同一张再点一次才把结果交回去。
    ///
    /// 连点两次天然只算一次：第一次 `pick` 就把挂起句柄恢复掉，第二次找不到可恢复的句柄。
    private func handleTap(index: Int) {
        if confirmedIndex == index {
            store.pick(candidateIndex: index)
            return
        }
        store.noteInteraction()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
            confirmedIndex = index
        }
    }

    // MARK: 焦点

    private func focus(on page: PickerLayout.Page) {
        switch page {
        case .candidate(let index):
            guard presented.candidates.indices.contains(index) else { return }
            // 滑到别的卡就等于放弃刚才那次的确认。
            if confirmedIndex != index { confirmedIndex = nil }
            cancelAutoMore()
            store.updateFocus(candidateIndex: index, isOnTailCard: false)
            images.load(index: index, candidate: presented.candidates[index])
            images.prefetch(around: index, candidates: presented.candidates)
            // 位图只留焦点附近这几张：`states` 否则会一路攒到会话结束，
            // 让缓存预算形同虚设（见 `ImageLoader.trim`）。
            images.trim(around: index)
        case .tail:
            confirmedIndex = nil
            store.updateFocus(candidateIndex: nil, isOnTailCard: true)
            images.trim(around: presented.candidates.count - 1)
            scheduleAutoMore()
        }
    }

    /// 滑到尾部就自动续加载，不再需要按一下按钮。
    ///
    /// 延迟是必要的：分页落定与「用户真的想往下走」不是一回事，快速划过末尾
    /// 不该换回一次前台往返（那是整个流程里最贵的一步）。
    ///
    /// 「已经在等下一批」时不再排：那一态没有挂起句柄，再请求一次只会立刻返回 false，
    /// 而重复排队的真正后果是——用户滑回尾部会看到计时器一轮轮重来，列表却纹丝不动。
    private func scheduleAutoMore() {
        guard layout.tailKind == .more, !presented.isAwaitingNextBatch else { return }
        cancelAutoMore()
        autoMoreTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            store.requestMoreFromTail()
        }
    }

    private func cancelAutoMore() {
        autoMoreTask?.cancel()
        autoMoreTask = nil
    }

    private func step(by delta: Int) {
        guard let next = layout.page(steppingFrom: currentPage, by: delta) else { return }
        currentPage = next
    }

    // MARK: 退场

    /// 退场的两拍：**先微微抬起，再落下去**。
    ///
    /// 只做「往下滑走」会像被抽走；抬起那 90ms 让它先变成「被拿起来的东西」，
    /// 然后才离开——钱包那个浮窗收起时是同一套语法。缩放锚点放在底部，
    /// 所以它是「向着底边缩回去」，而不是整体变小。
    ///
    /// 这里不淡出：卡片是要滑出屏幕的，用透明度掩盖位移会让它看起来像在溶解。
    /// 只有在减弱动态效果下才退化为一次短淡出——那种设置下位移本身就不该发生。
    private func playExit() {
        guard exitPhase == .idle else { return }
        if reduceMotion {
            withAnimation(.easeOut(duration: 0.18)) { exitPhase = .away }
            return
        }
        withAnimation(.easeOut(duration: 0.10)) { exitPhase = .lift }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            withAnimation(.spring(response: 0.40, dampingFraction: 0.92)) {
                exitPhase = .away
            }
        }
    }

    private enum ExitPhase {
        case idle, lift, away
    }

    private var exitScale: CGFloat {
        switch exitPhase {
        case .idle: 1
        case .lift: 1.012
        case .away: 0.94
        }
    }

    private func exitOffset(in height: CGFloat) -> CGFloat {
        switch exitPhase {
        case .idle: 0
        case .lift: -10
        // 多给 6%：缩放之后整块比屏幕略矮，按 100% 位移会在底边留一道缝。
        case .away: height * 1.06
        }
    }
}

// MARK: - 顶部栏

/// 左取消、中标题、右位置指示（R9）。
///
/// 三段都是玻璃：和卡片同一套材质，界面里不再有两种「浮起来」的语法。
/// 颜色一律 `.primary`——卡片是玻璃、底色跟系统走，写死白字在浅色模式下会消失。
///
/// 超大字号下三段塞不进 375pt，规则定死在这里：始终单行，标题尾部截断，
/// 位置指示永不截断且优先占位，取消退为仅图标但保留 44×44 触摸区（U9）。
struct PickerTopBar: View {

    let title: String?
    let positionText: String
    let positionAccessibilityLabel: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 34, height: 34)
                    .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .accessibilityLabel("取消")
            .accessibilityHint("放弃本次选择，回到快捷指令")

            // 调用方没给标题就留空，不代填名称（AE13）。
            Text(title ?? "")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)

            Text(positionText)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glassEffect(.regular, in: .capsule)
                .layoutPriority(1)
                .accessibilityLabel(positionAccessibilityLabel)
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
    }
}

// MARK: - 尾部状态卡

/// 列表末尾的状态卡。它不占序号，也不是一个按钮：滑到它就自动续加载（R10a）。
///
/// 跟候选卡同样的玻璃卡身，所以滑到它时画面不换「材质」——只是内容从图变成了一句话。
struct TailCardView: View {

    let kind: PickerLayout.TailKind

    var body: some View {
        VStack(spacing: 14) {
            switch kind {
            case .more:
                ProgressView()
                    .controlSize(.large)
                    .tint(.secondary)
                Text("正在加载下一批…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .exhausted:
                Text("已无更多")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind == .more ? "正在加载下一批" : "已无更多")
    }
}
