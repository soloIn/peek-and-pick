import SwiftUI
#if DEBUG
import PeekPickCore
#endif

@main
struct PeekPickApp: App {

    @Environment(\.scenePhase) private var scenePhase

    init() {
        #if DEBUG
        seedUITestSessionIfRequested()
        #endif
    }

    #if DEBUG
    /// 只给 UI 测试用：用启动参数喂一个纯文本会话。
    ///
    /// 选择器在真机上原本没有任何自动化证据——它只有被 intent 调用才会出现，而 UI 测试
    /// 没有调用方，于是「两次点按才生效」「滑到末尾自动加载」这两条全靠人眼看。
    /// 不是给用户的功能入口（R14 禁的是「能自己点进去的试玩界面」），也只有 DEBUG 编进去。
    private func seedUITestSessionIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        // 视觉验证用：三种比例各一张，检查图片的缩放与居中、以及序号+名称在竖/横/方图上的落点。
        if arguments.contains("-uiTestSeedImages") {
            let urls = [
                "https://picsum.photos/seed/peek1/900/1200",
                "https://picsum.photos/seed/peek2/1200/900",
                "https://picsum.photos/seed/peek3/1000/1000"
            ]
            let models = CandidateBatch.build(
                rawItems: urls,
                titles: ["竖图 900×1200", "横图 1200×900", "方图 1000×1000"],
                cacheIdentities: urls
            )
            _ = SessionStore.shared.install(
                SessionStore.BatchRequest(
                    candidates: models,
                    cacheKeys: urls,
                    sessionIdentifier: "",
                    hasMore: false,
                    title: "预览与选择"
                )
            )
            return
        }
        guard arguments.contains("-uiTestSeed") else { return }
        let texts = ["第一张", "第二张", "第三张"]
        let models = CandidateBatch.build(
            rawItems: texts,
            titles: texts,
            cacheIdentities: texts
        )
        _ = SessionStore.shared.install(
            SessionStore.BatchRequest(
                candidates: models,
                cacheKeys: texts,
                sessionIdentifier: "",
                hasMore: true,
                title: "测试"
            )
        )
        guard arguments.contains("-uiTestSeedResume") else { return }
        // 假装调用方取回了下一批：这一跳以前是「视图被拆掉重建」顺手完成的，
        // 现在视图留着，得靠 `PickerView` 自己滑过去——正是最需要黑盒钉住的一处。
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            guard let key = SessionStore.shared.presented?.sessionKey else { return }
            let moreTexts = ["第四张", "第五张"]
            let more = CandidateBatch.build(
                rawItems: moreTexts,
                titles: moreTexts,
                cacheIdentities: moreTexts,
                startingOrdinal: 4
            )
            _ = SessionStore.shared.install(
                SessionStore.BatchRequest(
                    candidates: more,
                    cacheKeys: moreTexts,
                    sessionIdentifier: key,
                    hasMore: false,
                    title: "测试"
                )
            )
        }
    }
    #endif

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
