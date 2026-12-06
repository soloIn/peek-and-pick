import SwiftUI

@main
struct PeekPickApp: App {

    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .onChange(of: scenePhase) { _, phase in
            // 转入后台即收口（R2a）：挂起的进程里定时器不再推进，等它没有意义，
            // 而快捷指令那一侧会一直转圈。
            if phase == .background {
                SessionStore.shared.applicationDidEnterBackground()
            }
        }
    }
}
