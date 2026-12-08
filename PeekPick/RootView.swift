import PeekPickCore
import SwiftUI

/// 根视图是**两层叠着**，不是二选一的分派：空态常驻在底下，选择器有会话时盖在上面。
///
/// 这个结构本身就是 R14 的实现——「快捷指令取批次失败、用户随后自己点开 App」
/// 看到的必须是空态，而不是一张活着的僵尸选择器。
struct RootView: View {

    @ObservedObject var store: SessionStore
    @StateObject private var images: ImageLoader
    /// 回到前台要把占用重扫一遍：系统可能在后台把 Caches 清掉了。
    @Environment(\.scenePhase) private var scenePhase

    /// 自己造的加载器用自动闭包延迟构造：写成默认实参 `images: ImageLoader = ImageLoader()`
    /// 会在每次 `RootView` 重新初始化时先造一整套（缓存、URLSession、缩略图生成器）再丢掉，
    /// 而 `StateObject` 只在首次出现时采用它。
    ///
    /// 磁盘层在这里装配：它是跨会话的那一层，所以既交给取图管线，也留给空态读占用与清理。
    /// 构造本身不碰磁盘——目录的枚举推迟到第一次用到时（`DiskImageCache.loadIfNeeded`）。
    init(store: SessionStore = .shared) {
        self.store = store
        _images = StateObject(wrappedValue: ImageLoader(disk: DiskImageCache()))
    }

    /// 测试注入用：显式给一个加载器。
    init(store: SessionStore = .shared, images: ImageLoader) {
        self.store = store
        _images = StateObject(wrappedValue: images)
    }

    /// 清理动作。**只在屏幕上真的没有会话时给出**：退场那 230ms 里 `presented` 仍然有效
    /// （视图还在飞），这时按钮留着不跳布局，但点不动（KTD7）。
    private var clearCacheAction: (@MainActor () -> Void)? {
        guard store.presented == nil else { return nil }
        let images = self.images
        return { Task { await images.clearDiskCache() } }
    }

    var body: some View {
        // 空态是**底片**，不是「没有选择器时才有」的替代品。
        //
        // 收尾的 230ms 里 `presented` 仍然挂着（视图还在淡出），如果空态只在它变 nil 之后才
        // 存在，那么卡片淡到全黑、空态再从黑里淡进来——录屏逐帧量下来中间有 6 帧纯黑。
        // 铺在底下之后，卡片的淡出就是空态的显现，一次交叉完成。
        //
        // 所以「空态该不该在」不等于「有没有选择器」：收尾期（`settledNote` 有值）虽然
        // 选择器还在，底片也必须已经铺好。它同时是 `.animation` 的触发值——让动画跟着
        // 真正会变的那个量走。上一版拿 `presented == nil` 顶替：收尾开始时它不变化，
        // 插入是硬切；等它变化时结构早已变完，那次动画什么也没包住。
        let showsIdle = store.presented == nil || store.settledNote != nil
        return ZStack {
            if showsIdle {
                EmptyStateView(
                    settledNote: store.settledNote,
                    onOpenShortcuts: ShortcutsApp.open,
                    cacheUsage: images.diskUsage,
                    isClearingCache: images.isClearingCache,
                    onClearCache: clearCacheAction
                )
                .transition(.opacity)
                // 收尾期选择器还在，它才是当前该被读的那一层；底片只负责画面。
                // 不加这条的话两层同时在无障碍树里，读屏会先念一句「已交回」，
                // 然后才轮到卡片。
                .accessibilityHidden(store.presented != nil)
            }

            if case .picker(let presented) = RootMode(presented: store.presented) {
                PickerView(presented: presented, store: store, images: images)
                    // 每个会话一套 @State：切换会话时 `currentPage` / `confirmedIndex`
                    // 不该从上一批带过来——带上来的下标在新批次里指向的是另一张卡。
                    .id(presented.sessionKey)
            }
        }
        .animation(.easeIn(duration: 0.18), value: showsIdle)
        .onAppear {
            // 冷启动直接打开 App 就是空态：这一段先把占用读出来。
            Task { [images] in await images.refreshDiskUsage() }
        }
        .onChange(of: store.presented == nil) { _, isEmpty in
            // 一轮收口、屏幕回到空态：重新枚举一次目录，别让数字停在上一轮。
            guard isEmpty else { return }
            Task { [images] in await images.refreshDiskUsage() }
        }
        .onChange(of: scenePhase) { _, phase in
            // 从后台回来：系统可能已经把 Caches 清掉了，占用要跟目录对齐。
            guard phase == .active else { return }
            Task { [images] in await images.refreshDiskUsage() }
        }
        .onChange(of: store.sessionGeneration) { _, _ in
            // 只在「真的换了一轮」时丢位图。监听 sessionKey 会把续加载也算成换轮
            // （它会经过 A -> nil -> A），于是用户滑到末尾自动加载回来时整屏重下。
            images.reset()
        }
    }
}
