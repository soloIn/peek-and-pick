import SwiftUI

@main
struct PeekPickApp: App {

    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
        }
        .onChange(of: scenePhase) { _, phase in
            // 三态各归各的语义：`active` 才是「前台无交互」计时的起点（KTD11），
            // `inactive` 只停表（此时可能是系统确认弹窗、来电、控制中心），
            // `background` 才收口——挂起的进程里定时器不再推进，等它没有意义，
            // 而快捷指令那一侧会一直转圈。
            switch phase {
            case .active:
                SessionStore.shared.applicationDidBecomeActive()
            case .inactive:
                SessionStore.shared.applicationWillResignActive()
            case .background:
                SessionStore.shared.applicationDidEnterBackground()
            @unknown default:
                SessionStore.shared.applicationWillResignActive()
            }
        }
    }
}
