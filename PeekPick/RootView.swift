import SwiftUI

/// 根视图的分派只有两个分支：有该管的会话就渲染选择器，否则渲染空态。
///
/// 这个判断本身就是 R14 的实现——「快捷指令取批次失败、用户随后自己点开 App」
/// 看到的必须是空态，而不是一张活着的僵尸选择器。
struct RootView: View {

    @ObservedObject var store: SessionStore
    @StateObject private var images: ImageLoader

    /// 自己造的加载器用自动闭包延迟构造：写成默认实参 `images: ImageLoader = ImageLoader()`
    /// 会在每次 `RootView` 重新初始化时先造一整套（缓存、URLSession、缩略图生成器）再丢掉，
    /// 而 `StateObject` 只在首次出现时采用它。
    init(store: SessionStore = .shared) {
        self.store = store
        _images = StateObject(wrappedValue: ImageLoader())
    }

    /// 测试注入用：显式给一个加载器。
    init(store: SessionStore = .shared, images: ImageLoader) {
        self.store = store
        _images = StateObject(wrappedValue: images)
    }

    var body: some View {
        Group {
            switch RootMode(presented: store.presented) {
            case .empty:
                EmptyStateView(
                    settledNote: store.settledNote,
                    onOpenShortcuts: ShortcutsApp.open
                )
                // 空态是「卡片飞走之后」露出来的那一层，所以它只能是淡入——
                // 从一张正在退场的卡直接硬切到一屏字，动画就白做了。
                .transition(.opacity)
            case .picker(let presented):
                PickerView(presented: presented, store: store, images: images)
                    // 每个会话一套 @State：切换会话时 `currentPage` / `confirmedIndex`
                    // 不该从上一批带过来——带上来的下标在新批次里指向的是另一张卡。
                    .id(presented.sessionKey)
            }
        }
        .animation(.easeIn(duration: 0.22), value: store.presented == nil)
        .onChange(of: store.sessionGeneration) { _, _ in
            // 只在「真的换了一轮」时丢位图。监听 sessionKey 会把续加载也算成换轮
            // （它会经过 A -> nil -> A），于是用户滑到末尾自动加载回来时整屏重下。
            images.reset()
        }
    }
}
