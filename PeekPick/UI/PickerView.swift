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

    /// 顶部让给系统那一条的高度，从安全区下沿算起。
    ///
    /// **这是一个观测值，不是推导结果。** 78 是这么来的：真机上把内容一路往下挪，
    /// 挪到卡片顶边不再被那条压住、且看得出间隙为止。54 那版被压住 6pt；68 那版不压了，
    /// 但只剩一丝缝，整屏看下来就是「贴着」；加到 78 才有了肉眼能认出的间距。
    ///
    /// 所以别拿它当规格去反推。它描述的那条界面不归我们管，也没有任何 API 能读到它的
    /// 高度（`IntentSystemContext` 只有 currentMode / isVoiceOnly / locale /
    /// preciseTimestamp），样本量只有一台设备、一个 iOS 版本。换成命名常量只是让它可读，
    /// 没有让它变得可证。
    ///
    /// 所以怎么改它比它现在是多少更重要 —— 失败是单边的：
    /// - 少了，卡片被压住或贴住，必须修；
    /// - 多了，顶部多一段空白，基本看不出来。
    ///
    /// 再觉得挤就往上加、2pt 一档试，不要重新量。
    private static let systemClearance: CGFloat = 78

    /// 卡片底边离屏幕底的距离。
    ///
    /// 这个数不是为了留白，是为了**别让两个圆角打架**：屏幕自身的圆角半径约 55pt，
    /// 卡片是 24pt。卡片底边贴得越近，它的左下角就越容易落在屏幕圆角弧的外面，
    /// 被设备物理圆角切掉一块——两个半径不同的弧交叉，看起来就是「圆角对不上」。
    ///
    /// 卡片左右各内缩 10pt，要让那个角落在屏幕圆弧之内：
    /// `sqrt((55-10)² + (55-b)²) ≤ 55`，解得 `b ≥ 23.4`。取 24。
    /// 屏幕圆角半径随机型变，被切就往上加，不要为了高度往下压。
    private static let bottomInset: CGFloat = 24

    var body: some View {
        ZStack {
            // 底色交回系统：深色模式纯黑、浅色模式纯白。卡片的层次由玻璃自己给，
            // 不需要我们压一层深灰、再靠「比黑亮一档」去区分卡片和屏幕。
            Rectangle()
                .fill(.background)
                .ignoresSafeArea()

            pager
                // 顶部让位。系统在快捷指令运行时会画自己的一条（返回入口 + 停止按钮），
                // 它压在安全区下方、约 60pt 高，App 内既删不掉也关不上：`IntentSystemContext`
                // 只有 currentMode / isVoiceOnly / locale / preciseTimestamp，
                // 判不出「从哪儿发起」，因此也没法只在它出现时才让。
                // 只能一直让：数值来自真机截图量到的下沿（屏幕顶往下约 100pt，安全区顶 47pt）。
                .padding(.top, Self.systemClearance)
                // 上面让掉的，从下面找回来。卡片容器的底边不留在安全区上沿，
                // 而是一路长到屏幕底；卡片自己再内缩 24pt（见 `bottomInset`），
                // 那圈距离是给圆角用的，不是留白。
                //
                // 为什么不「整体下移」：卡片原本就顶到安全区下沿，再整体挪 54pt，
                // 底边会出屏 20pt 以上——那不是在屏幕上移动，是把卡切掉一截。
                // 容器能做的只有「变矮」，所以只能从底部把高度补回来。
                //
                // 补回来的这 43pt 对超长竖图是实打实的分辨率：那类图受高度约束，
                // 卡片矮一截，图就跟着小一圈。普通横图、4:3 竖图受宽度约束，不受影响。
                .ignoresSafeArea(edges: .bottom)
                .allowsHitTesting(store.dismissal == nil)
        }
        // 收尾动作挂在**整块**上，连底色一起淡：只淡内容而留着底色，底下那张空态就露不出来，
        // 屏幕会先空一拍再让空态自己淡入。底色和空态是同一个系统色，一起淡掉看不出区别。
        .scaleEffect(exitScale)
        .opacity(exitOpacity)
        // 触觉是这一屏唯一不用看就能确认的事：定格一下、收口一下。
        // 没有它，用户在滑到第 7 张时点两下，只能靠眼睛去数描边有没有出现。
        // 收口那一下要带条件：`dismissal` 230ms 后会被清空，不筛的话收尾态还会再震一次。
        .sensoryFeedback(.selection, trigger: confirmedIndex)
        .sensoryFeedback(.success, trigger: store.dismissal) { _, new in new != nil }
        .onAppear {
            // 冷启动时意图可能比视图先收口（极快的一次点按），那时退场已经开始。
            if store.dismissal != nil { playExit() }
        }
        .onChange(of: store.dismissal) { _, dismissal in
            guard dismissal != nil else { return }
            playExit()
        }
        // 进入「等下一批」时，刚才那一下定格已经没有意义了：卡片不再接受点选，
        // 留着描边只会让用户以为自己的选择还悬在那里。
        .onChange(of: presented.isAwaitingNextBatch) { _, awaiting in
            if awaiting { confirmedIndex = nil }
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
                        // 卡片内缩。左右各 10pt 是所有图都要付的：图片受宽度约束时，
                        // 这点内缩就是图上实打实少掉的 20pt。上 8pt 是留给玻璃边缘的；
                        // 下 24pt 是留给圆角的——少了它，卡片底角会被屏幕自己的圆角切掉。
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, Self.bottomInset)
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
        // 标签保持「候选项」，标题走 value：顶栏撤掉之后标题没有位置可站，
        // 但它对读屏仍是有用的上下文（「这些候选项是干什么用的」）。
        .accessibilityLabel("候选项")
        .accessibilityValue(layout.title ?? "")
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
                    // 等下一批的那几秒里会话没有挂起句柄，`pick` 必然返回 false。
                    // 这时卡片要是还挂着选择动作，第一次点按只会亮一圈描边、第二次点按
                    // 什么都不发生，读屏还会把它念成一个必然无效的按钮。所以这一态不接点选
                    // ——`CardView` 的 `onSelect` 本来就是为了这个 nil 态留的。
                    onSelect: presented.isAwaitingNextBatch ? nil : { handleTap(index: index) },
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

    /// 收尾动作：收缩 3% 并在 220ms 内原位淡出。
    ///
    /// 它一度是两拍——「先微微抬起，再向底边缩小滑出去」，理由是要像钱包浮窗收起。
    /// 后来发现那个方向的语义是错的：App 并没有离开，屏幕还在我们手上，用户仍要自己
    /// 上滑或点左上角回去（系统不接手）。一个向屏幕外飞走的动作在承诺「我要走了」，
    /// 而下一秒画面还在——承诺没兑现，比不做动画更容易让人以为已经切到别处。
    ///
    /// 所以既没有位移也没有抬起：只收缩、只淡出，说的是「这件事办完了」。
    /// 减弱动态效果下时长收到 0.18s，形状不变。
    private func playExit() {
        guard exitPhase == .idle else { return }
        withAnimation(.easeOut(duration: reduceMotion ? 0.18 : 0.22)) {
            exitPhase = .away
        }
    }

    /// 收尾只有两拍：停着，然后收缩淡出。没有位移。
    private enum ExitPhase {
        case idle, away
    }

    private var exitScale: CGFloat { exitPhase == .away ? 0.97 : 1 }

    private var exitOpacity: Double { exitPhase == .away ? 0 : 1 }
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
