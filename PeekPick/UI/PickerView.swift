import SwiftUI
import PeekPickCore

/// 一屏一张、横向翻页。这个 App 的全部浏览界面都在这里。
///
/// 分页用 `ScrollView` + `.scrollTargetBehavior(.paging)` 而不是 `TabView(.page)`（KTD7）：
/// 后者的页面在 100 张时不保证懒加载。代价是滚动目标、位置绑定与容器级无障碍动作都得自己补。
struct PickerView: View {

    let presented: SessionStore.Presented
    @ObservedObject var store: SessionStore
    @ObservedObject var images: ImageLoader

    @State private var currentPage: PickerLayout.Page?
    /// 非 nil 表示正在确认屏上。
    @State private var confirmTarget: ConfirmTarget?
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
        VStack(spacing: 0) {
            PickerTopBar(
                title: layout.title,
                positionText: layout.positionText,
                positionAccessibilityLabel: layout.positionAccessibilityLabel,
                onCancel: { store.cancelByUser() }
            )
            pager
        }
        .background(Color(.systemBackground))
        .fullScreenCover(item: $confirmTarget) { target in
            ConfirmView(
                title: layout.title,
                positionText: layout.positionText,
                positionAccessibilityLabel: layout.positionAccessibilityLabel,
                candidate: presented.candidates[target.index],
                position: target.index + 1,
                total: presented.loadedCount,
                state: images.state(for: target.index),
                onReturnToShortcut: { store.pick(candidateIndex: target.index) },
                onReselect: { confirmTarget = nil },
                onCancel: { store.cancelByUser() }
            )
        }
        .transaction { transaction in
            // 减弱动态效果时，定格动画退化为直接切换。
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
                    onSelect: { confirmTarget = ConfirmTarget(index: index) },
                    onRetry: { images.retry(index: index, candidate: presented.candidates[index]) }
                )
                .onAppear {
                    // 卡片真正出现在视野里才请求：非图片候选不进预取（U6）。
                    images.load(index: index, candidate: presented.candidates[index])
                }
            }
        case .tail:
            TailCardView(kind: layout.tailKind) {
                store.requestMoreFromTail()
            }
        }
    }

    // MARK: 焦点

    private func focus(on page: PickerLayout.Page) {
        switch page {
        case .candidate(let index):
            guard presented.candidates.indices.contains(index) else { return }
            store.updateFocus(candidateIndex: index, isOnTailCard: false)
            images.load(index: index, candidate: presented.candidates[index])
            images.prefetch(around: index, candidates: presented.candidates)
        case .tail:
            // 滑到末尾只是停在按钮上：不请求、不交还前台（KTD6）。
            store.updateFocus(candidateIndex: nil, isOnTailCard: true)
        }
    }

    private func step(by delta: Int) {
        guard case .candidate(let index) = currentPage ?? layout.initialPage else { return }
        let target = index + delta
        if presented.candidates.indices.contains(target) {
            currentPage = .candidate(target)
        } else if delta > 0, target == presented.candidates.count {
            currentPage = .tail
        }
    }
}

/// `fullScreenCover(item:)` 要一个 Identifiable，下标包一层。
private struct ConfirmTarget: Identifiable {
    let index: Int
    var id: Int { index }
}

// MARK: - 顶部栏

/// 左取消、中标题、右位置指示（R9）。
///
/// 超大字号下三段塞不进 375pt，规则定死在这里：始终单行，标题尾部截断，
/// 位置指示永不截断且优先占位，取消退为仅图标但保留 44×44 触摸区（U9）。
struct PickerTopBar: View {

    let title: String?
    let positionText: String
    let positionAccessibilityLabel: String
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onCancel) {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("取消")
            .accessibilityHint("放弃本次选择，回到快捷指令")

            // 调用方没给标题就留空，不代填名称（AE13）。
            Text(title ?? "")
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)

            Text(positionText)
                .font(.subheadline.monospacedDigit())
                .lineLimit(1)
                .fixedSize()
                .layoutPriority(1)
                .foregroundStyle(.secondary)
                .accessibilityLabel(positionAccessibilityLabel)
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 44)
    }
}

// MARK: - 尾部状态卡

/// 列表末尾的状态卡。它不占序号，滑到它不发起任何请求（KTD6、KTD12）。
struct TailCardView: View {

    let kind: PickerLayout.TailKind
    let onRequestMore: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            switch kind {
            case .more:
                Button("还有更多") { onRequestMore() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityHint("把下一批候选项加载进来，然后回到快捷指令等待")

            case .exhausted:
                Text("已无更多")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.secondarySystemBackground))
    }
}
