import Foundation
import Testing

import PeekPickCore

@testable import PeekPick

/// 只给这个文件用的取图桩：不碰网络。
private actor SilentFetcher: ImageFetching {
    private(set) var requestCount = 0
    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        requestCount += 1
        return .failed(.notFound)
    }
}

@MainActor
@Suite("空态与根视图")
struct RootStateTests {

    private func request(count: Int, hasMore: Bool = false) -> SessionStore.BatchRequest {
        // 标识与候选项一一对应：缺了它加载器会停在 idle，测出来的「请求数」全是零。
        let items = (0..<count).map { "https://example.com/\($0 + 1).jpg" }
        return SessionStore.BatchRequest(
            candidates: CandidateBatch.build(
                rawItems: items,
                cacheIdentities: items.map { "key:\($0)" }
            ),
            cacheKeys: items.map { "key:\($0)" },
            sessionIdentifier: "",
            hasMore: hasMore,
            title: nil
        )
    }

    /// 轮询到条件成立为止：取图是异步的，主线程让出来才能推进。
    private func waitUntil(timeout: Duration = .seconds(2), _ condition: @Sendable () async -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("冷启动没有会话 → 空态，不出现选择器（R14）")
    func coldStartIsEmpty() {
        let store = SessionStore()
        #expect(RootMode(presented: store.presented) == .empty)
    }

    @Test("会话进表 → 选择器；收口 → 立刻回到空态")
    func dispatchFollowsSession() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("安装应当呈现")
            return
        }
        guard case .picker(let presented) = RootMode(presented: store.presented) else {
            Issue.record("有会话时应当是选择器")
            return
        }
        #expect(presented.candidates.count == 3)

        _ = store.settleAsCancelled(token: token, reason: .userCancelled)
        #expect(RootMode(presented: store.presented) == .empty)
    }

    /// 续加载的空档原来会把屏幕收成空态：每一轮都要先白一下、再画回来。
    /// 现在屏幕留着（尾部那张卡在转圈），所以 R14 的那条判断改由「退到后台就丢会话」承担
    /// ——见 `SessionStoreTests.backgroundWhileAwaitingDropsSession`。
    @Test("返回「需要下一批」→ 屏幕留着尾部转圈，而不是空态")
    func needsMoreKeepsPickerOnScreen() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3, hasMore: true)) else {
            Issue.record("安装应当呈现")
            return
        }
        _ = store.settleAsNeedsMore(token: token)

        guard case .picker(let presented) = RootMode(presented: store.presented) else {
            Issue.record("等下一批时应当是选择器，而不是空态")
            return
        }
        #expect(presented.isAwaitingNextBatch)
        // 候选一张不少：用户还能往回滑，只是暂时选不了。
        #expect(presented.candidates.count == 3)
    }

    /// 这条测的是 `ImageLoader.reset()` 本身，不是「会话收口」这条接线——
    /// 名字原来写成「会话收口后」，读起来像覆盖了抢占路径，其实一路都没碰 SessionStore。
    @Test("重置加载器：状态与在飞任务都不留到下一轮")
    func loaderResetsOnSettlement() async {
        let fetcher = SilentFetcher()
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = CandidateBatch.build(
            rawItems: ["https://example.com/1.jpg"],
            cacheIdentities: ["key:1"]
        )

        loader.load(index: 0, candidate: candidates[0])
        loader.reset()
        #expect(loader.states.isEmpty)
        #expect(loader.knownNonImageIndices.isEmpty)

        // 重置之后还能重新开始：这套状态不是一次性的。
        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { await fetcher.requestCount >= 1 }
        let requests = await fetcher.requestCount
        #expect(requests >= 1)
    }

    // MARK: 会话切换时要不要丢位图

    /// 视图靠 `sessionGeneration` 决定丢不丢位图，所以这两条钉的是同一个问题的两面：
    /// 写宽了（续加载也算换轮）用户每滑到末尾一次就重下一屏；写窄了（换轮不自增）
    /// 新批次第 N 张会显示上一批的图——两种都只在真机上才看得出来。
    @Test("每次全新调用都换一轮：位图与字节缓存必须作废（R13）")
    func freshInstallAdvancesGeneration() {
        let store = SessionStore()
        #expect(store.sessionGeneration == 0)
        _ = store.install(request(count: 3))
        #expect(store.sessionGeneration == 1, "首次上台就是一轮新的")
        _ = store.install(request(count: 3))
        #expect(store.sessionGeneration == 2, "再来一次全新调用必须换轮，否则会显示上一批的图")
    }

    @Test("同一会话续加载不换轮：位图与缓存继续复用（AE7、R13）")
    func resumeKeepsGeneration() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("安装应当呈现")
            return
        }
        guard let key = store.presented?.sessionKey else {
            Issue.record("呈现中应当有会话标识")
            return
        }
        _ = store.settleAsNeedsMore(token: token)

        var resumed = request(count: 2)
        resumed.sessionIdentifier = key
        guard case .presenting = store.install(resumed) else {
            Issue.record("续加载应当继续呈现")
            return
        }
        #expect(store.sessionGeneration == 1, "续加载是同一轮，换轮会让回来时整屏重下")
    }
}
