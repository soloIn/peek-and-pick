import SwiftUI

/// 根视图的分派只有两个分支：有挂起中的会话就渲染选择器，否则渲染空态。
///
/// 这个判断本身就是 R14 的实现——「快捷指令取批次失败、用户随后自己点开 App」
/// 看到的必须是空态，而不是一张活着的僵尸选择器。
struct RootView: View {

    @ObservedObject var store: SessionStore
    @StateObject private var images: ImageLoader

    init(store: SessionStore = .shared, images: ImageLoader = ImageLoader()) {
        self.store = store
        _images = StateObject(wrappedValue: images)
    }

    var body: some View {
        Group {
            switch RootMode(presented: store.presented) {
            case .empty:
                EmptyStateView()
            case .picker(let presented):
                PickerView(presented: presented, store: store, images: images)
            }
        }
        .onChange(of: store.presented?.sessionKey) { _, key in
            // 会话收口之后卡片流就消失了：缓存与在飞任务一并作废，
            // 免得下一轮的卡片先闪一下上一轮的状态。
            if key == nil { images.reset() }
        }
    }
}
