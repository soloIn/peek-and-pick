import SwiftUI
import PeekPickCore

/// 一屏一张、横向翻页。这个 App 的全部浏览界面都在这里。
///
/// 分页用 `ScrollView` + `.scrollTargetBehavior(.paging)` 而不是 `TabView(.page)`（KTD7）：
/// 后者的页面在 100 张时不保证懒加载。代价是滚动目标、位置绑定与容器级无障碍动作都得自己补。
///
/// 版式是「一页一屏，卡在页内让出 8pt」。卡片自己是玻璃做的，玻璃和屏幕底色必有差别，
/// 所以卡片必须有一圈能站住的边界（见 `pageBleed`）；图片拿到的是屏幕宽度减 16pt。
/// 页与页之间因此天然隔着 16pt，滑动时看到的就是这条缝。
///
/// 那圈 8pt 内缩放在**页内**而不是页与页之间：页仍然是整整一屏，吸附步长不变，
/// `paging` 就能继续按容器宽度吸附。若改成页间间距，第 n 页的实际位置是 `n × (宽 + 缝)`，
/// 与吸附步长差着 `n × 缝` 一路累积，滑到第五张就明显停不准——那时才必须换 `viewAligned`。
///
/// 卡片是玻璃做的，而且四周让出 8pt：玻璃必须有能站住的边界（见 `pageBleed`）。
/// 页与页之间因此天然隔着 16pt，那条缝只在滑动中出现——它和滑动中露出的圆角，
/// 就是「这是一张卡」的全部证据。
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
    /// 上一次焦点落在哪张候选上。只看「前方够不够铺」会在首帧就误判成要往下翻，
    /// 所以提前续加载还要一个方向证据：焦点在向后走。
    @State private var lastFocusIndex: Int?
    /// 退场进行到哪一拍了。分两拍是这一下好不好看的关键，见 `playExit()`。
    @State private var exitPhase: ExitPhase = .idle
    /// 屏幕下沿的安全区高度，交给卡片里的信息条去躲 Home 指示条。
    ///
    /// 默认 34 是「第一帧先别跳」的兜底：几何回调要等第一次布局才有值，
    /// 而信息条在没有值的头一帧会贴到屏幕底边。
    @State private var bottomInset: CGFloat = 34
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

    /// 卡片离屏幕四边各让出的距离。
    ///
    /// 这不是留白，是**玻璃能站住的前提**。玻璃的材质和屏幕底色必然有差别，所以卡片铺满屏幕时
    /// 它自己的轮廓一定会显出来——那条轮廓离屏幕边只有 1~3pt，既不像全屏也不像边框，
    /// 是三种做法里最难看的。给它 8pt 之后，轮廓变成一圈均匀的边，卡片才是个物体。
    ///
    /// 8 的取法：再小轮廓就贴到屏幕边、回到「一条白边」的观感；再大就开始吃图——每 2pt
    /// 都是受宽度约束的竖图实打实少掉的。这一圈也是页与页之间那条缝的全部来源：
    /// 页内缩 8，相邻两张卡之间因此隔着 16pt，不需要再给 `LazyHStack` 加间距。
    private static let pageBleed: CGFloat = 8

    var body: some View {
        ZStack {
            // 底色交回系统：深色模式纯黑、浅色模式纯白，不压深灰去「区分卡片和屏幕」。
            //
            // 卡片铺满之后，这层底色就是竖图留白本身的样子，也是页与页之间那条缝的样子。
            Rectangle()
                .fill(.background)
                .ignoresSafeArea()

            pager
                // 容器铺满整屏。顶部那条进度通知（返回入口 + 停止按钮）**不在这里让位**，
                // 让位挪到了卡片内部：内容在「通知下沿」与「屏幕圆角起点」之间居中，
                // 见 `CardView.contentTopInset` / `contentBottomInset`。
                //
                // 这一层以前整块往下让 78pt，那笔高度是从每一张图上扣的。现在它只影响
                // 卡片内部的构图，不影响卡片的大小；受高度约束的长图因此拿回了那 78pt。
                .ignoresSafeArea()
                .allowsHitTesting(store.dismissal == nil)
        }
        // 卡片铺满屏幕之后，安全区在卡片内部不存在了，只能在这一层读出来、再交给卡片。
        //
        // 挂在 ZStack 上而不是 pager 上：pager 已经 `.ignoresSafeArea()`，它的 `safeAreaInsets`
        // 是 0——量出来永远是 0 的回调比没有回调更危险。
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.safeAreaInsets.bottom
        } action: { inset in
            bottomInset = inset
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
                    // 一页 = 一屏；8pt 的内缩在页内，所以吸附步长仍然正好是一屏，
                    // 不需要给 `LazyHStack` 加间距，也就不需要 `viewAligned`
                    // （`paging` 按容器宽度吸附，缝宽为 0 时它和页边严格对齐）。
                    pageView(page)
                        .padding(.horizontal, Self.pageBleed)
                        .padding(.vertical, Self.pageBleed)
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
        //
        // 但提前续加载成功时 `focusedIndex` 没被动过（用户不在尾卡上），初始页仍是原来那张，
        // `currentPage` 不变 → `focus` 不会触发 → 新到的几张没人取。所以那一支要在这里补预取：
        // 用户还看着原卡，右边那几张已经开始下了。
        .onChange(of: presented.loadedCount) { oldValue, newValue in
            guard newValue > oldValue else { return }
            let target = layout.initialPage
            if target == currentPage {
                if case .candidate(let index) = target {
                    images.prefetch(around: index, candidates: presented.candidates)
                }
                return
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
                currentPage = target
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
                    // 卡片自己已经离屏幕底 8pt 了，这 8pt 不能再算进信息条的让位里。
                    bottomInset: max(bottomInset - Self.pageBleed, 0),
                    // 等下一批的那几秒里会话没有挂起句柄，`pick` 必然返回 false。
                    // 这时卡片要是还挂着选择动作，第一次点按只会亮一圈描边、第二次点按
                    // 什么都不发生，读屏还会把它念成一个必然无效的按钮。所以这一态不接点选
                    // ——`CardView` 的 `onSelect` 本来就是为了这个 nil 态留的。
                    onSelect: presented.isAwaitingNextBatch ? nil : { handleTap(index: index) },
                    onRetry: { images.retry(index: index, candidate: presented.candidates[index]) }
                )
                .onAppear {
                    // 卡片真正出现在视野里才请求：非图片候选不进预取（U6）。
                    // 与 `focus(on:)` 不冲突——`load` 只认 `idle`，重复调用是空操作。
                    images.load(index: index, candidate: presented.candidates[index])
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
        // 他在点，就不是想继续往下走：排着的续加载要撤掉，否则几百毫秒后
        // 一次前台往返会在他手底下把会话改成「等下一批」，那张卡随即变成点不动。
        cancelAutoMore()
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
            // 续加载要「用户正在往后走」，不能只看「前方够不够铺」。三张一批的批次在首帧
            // 就凑不满预取窗口，光看短缺会把刚进屏当成要往下翻，450ms 后就把卡片锁成不可点。
            let movedForward = lastFocusIndex.map { index > $0 } ?? false
            lastFocusIndex = index
            store.updateFocus(candidateIndex: index, isOnTailCard: false)
            // 取、预取、修剪是一个动作，交给加载器一次做完：顺序（先预取后修剪）和窗口
            // 只该有一处定义，散在视图里就会出现「刚预取好又被视图的生命周期取消掉」。
            images.focus(index: index, candidates: presented.candidates)
            // 续加载的触发点是「往后走、而前方已经凑不满预取窗口」，不是「用户滑到了尾部那张
            // 卡片」。后者要再多滑好几张，而调用方那次往返（前台交接 + 取数据）正是这几张的时间。
            if movedForward,
               layout.tailKind == .more,
               images.isPrefetchWindowShort(at: index, candidates: presented.candidates) {
                scheduleAutoMore()
            }
        case .tail:
            confirmedIndex = nil
            lastFocusIndex = nil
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
    /// 触发点有两个，同一个静默窗口：**站在尾部卡片上**，或**停在「前方铺不满预取窗口」
    /// 的位置**。后者提前好几张就把请求发出去，等用户真的滑到尾卡时新批次已经在了。
    ///
    /// 「已经在等下一批」时不再排：那一态没有挂起句柄，再请求一次只会立刻返回 false，
    /// 而重复排队的真正后果是——用户滑回尾部会看到计时器一轮轮重来，列表却纹丝不动。
    private func scheduleAutoMore() {
        guard layout.tailKind == .more, !presented.isAwaitingNextBatch else { return }
        cancelAutoMore()
        autoMoreTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            // 这 450ms 里用户可能又滑回前面去了：窗口一旦不再短缺就别发，
            // 否则就是把一次前台往返花在他已经离开的位置上。
            if let page = currentPage, case .candidate(let index) = page {
                guard images.isPrefetchWindowShort(at: index, candidates: presented.candidates) else {
                    return
                }
            }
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
/// 跟候选卡一样的玻璃卡身（同一个 concentric 形状）：滑到它时画面不该换「材质」，
/// 只是内容从一张图变成了一句话。少这一层，尾部会突然出现一块不属于任何一张卡的空地。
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
        .glassEffect(.regular, in: CardShape.shared)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind == .more ? "正在加载下一批" : "已无更多")
    }
}
