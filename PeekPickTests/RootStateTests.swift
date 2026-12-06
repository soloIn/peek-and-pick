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

    private func request(count: Int) -> SessionStore.BatchRequest {
        SessionStore.BatchRequest(
            candidates: CandidateBatch.build(rawItems: (0..<count).map { "https://example.com/\($0 + 1).jpg" }),
            sessionIdentifier: "",
            hasMore: false,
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

    @Test("返回「需要下一批」之后自己点开 App → 空态，不是僵尸选择器（R14）")
    func needsMoreLeavesEmptyScreen() {
        let store = SessionStore()
        guard case .presenting(let token) = store.install(request(count: 3)) else {
            Issue.record("安装应当呈现")
            return
        }
        _ = store.settleAsNeedsMore(token: token)
        // 会话本身留着（下一轮还要续），但屏幕上不该有任何存活的选择器。
        #expect(RootMode(presented: store.presented) == .empty)
    }

    /// 这条测的是 `ImageLoader.reset()` 本身，不是「会话收口」这条接线——
    /// 名字原来写成「会话收口后」，读起来像覆盖了抢占路径，其实一路都没碰 SessionStore。
    @Test("重置加载器：状态与在飞任务都不留到下一轮")
    func loaderResetsOnSettlement() async {
        let fetcher = SilentFetcher()
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = CandidateBatch.build(rawItems: ["https://example.com/1.jpg"])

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

    /// 判据写成 `newKey == nil` 也能过编译、界面上一眼看不出差别，
    /// 只有用户会发现新批次第 N 张显示的是上一批的图。这四条钉住它。
    @Test("换了一轮会话 → 丢位图；同一会话续加载 → 继续用（AE7）")
    func resetPredicateFollowsSessionChange() {
        #expect(RootMode.shouldResetImages(from: "A", to: "B"), "抢占后必须丢，哪怕长度够")
        #expect(RootMode.shouldResetImages(from: "A", to: nil), "收口后回到空态，位图没有留的理由")
        #expect(RootMode.shouldResetImages(from: nil, to: "A"), "首次上台从头开始")
        #expect(!RootMode.shouldResetImages(from: "A", to: "A"), "续加载是同一轮，缓存要复用")
    }
}
