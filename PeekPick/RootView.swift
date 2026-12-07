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
        // 空态是**底片**，不是「没有选择器时才有」的替代品。
        //
        // 收尾的半秒里 `presented` 仍然挂着（视图还在淡出），如果空态只在它变 nil 之后才存在，
        // 那么卡片淡到全黑、空态再从黑里淡进来——录屏逐帧量下来那段空档差不多 0.3 秒。
        // 铺在底下之后，卡片的淡出就是空态的显现，一次交叉完成，不需要再用 `presented` 去调度。
        ZStack {
            if store.presented == nil || store.settledNote != nil {
                EmptyStateView(
                    settledNote: store.settledNote,
                    onOpenShortcuts: ShortcutsApp.open
                )
                .transition(.opacity)
            }

            if case .picker(let presented) = RootMode(presented: store.presented) {
                PickerView(presented: presented, store: store, images: images)
                    // 每个会话一套 @State：切换会话时 `currentPage` / `confirmedIndex`
                    // 不该从上一批带过来——带上来的下标在新批次里指向的是另一张卡。
                    .id(presented.sessionKey)
            }
        }
        .animation(.easeIn(duration: 0.18), value: store.presented == nil)
        .onChange(of: store.sessionGeneration) { _, _ in
            // 只在「真的换了一轮」时丢位图。监听 sessionKey 会把续加载也算成换轮
            // （它会经过 A -> nil -> A），于是用户滑到末尾自动加载回来时整屏重下。
            images.reset()
        }
    }
}
