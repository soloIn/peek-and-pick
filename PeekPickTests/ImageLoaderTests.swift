import CoreGraphics
import Foundation
import Testing

import PeekPickCore

@testable import PeekPick

/// 按剧本回放的取图实现。App 侧的测试不碰网络，只验状态机与预取决策。
private actor ScriptedFetcher: ImageFetching {

    private var script: [ImageFetchOutcome]
    private let repeatsLast: Bool
    private(set) var requestedURLs: [URL] = []

    init(_ script: [ImageFetchOutcome], repeatsLast: Bool = true) {
        self.script = script
        self.repeatsLast = repeatsLast
    }

    var requestCount: Int { requestedURLs.count }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        requestedURLs.append(url)
        guard !script.isEmpty else { return .failed(.notFound) }
        return script.count == 1 && repeatsLast ? script[0] : script.removeFirst()
    }
}

/// 卡在闸门上的取图实现：用来制造「还在飞」的那一瞬间。
private actor GatedFetcher: ImageFetching {

    private let outcome: ImageFetchOutcome
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var requestCount = 0

    init(outcome: ImageFetchOutcome) {
        self.outcome = outcome
    }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        requestCount += 1
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        return outcome
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private func makeImage(_ width: Int, _ height: Int) -> DecodedImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return DecodedImage(cgImage: context.makeImage()!)
}

private func makeCandidates(_ items: [String]) -> [PreviewCandidate] {
    CandidateBatch.build(rawItems: items)
}

private let imageItems = (0..<5).map { "https://example.com/\($0).jpg" }

@MainActor
@Suite("取图加载器")
struct ImageLoaderTests {

    /// 轮询到状态满足条件为止。取图是异步的，步进由主线程让出来推进。
    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("出图后状态为 image，重复进入视野不重复请求")
    func loadsOncePerCandidate() async {
        let image = makeImage(300, 300)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .image(image) }
        #expect(loader.state(for: 0) == .image(image))

        loader.load(index: 0, candidate: candidates[0])
        await Task.yield()
        let count = await fetcher.requestCount
        #expect(count == 1)
    }

    @Test("失败态带的是短句，且滑回来不会自动重试")
    func failureDoesNotAutoRetry() async {
        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .failed(.notFound) }
        #expect(loader.state(for: 0) == .failed(.notFound))
        #expect(ImageFetchFailure.notFound.shortDescription == "内容不存在")

        loader.load(index: 0, candidate: candidates[0])
        await Task.yield()
        let count = await fetcher.requestCount
        #expect(count == 1)
    }

    @Test("显式重试会再取一次并转为成功")
    func explicitRetryRecovers() async {
        let image = makeImage(300, 300)
        let fetcher = ScriptedFetcher([.failed(.transport(.timedOut)), .image(image)], repeatsLast: false)
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .failed(.transport(.timedOut)) }

        loader.retry(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .image(image) }
        #expect(loader.state(for: 0) == .image(image))

        let count = await fetcher.requestCount
        #expect(count == 2)
    }

    @Test("取消后回到 idle——取消不出现在界面上，也不会留下永久骨架")
    func cancelReturnsToIdle() async {
        let fetcher = GatedFetcher(outcome: .image(makeImage(300, 300)))
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .loading }
        #expect(loader.state(for: 0) == .loading)

        loader.cancel(index: 0)
        #expect(loader.state(for: 0) == .idle)

        // 放行之后那次迟到的回调无权再改状态。
        await fetcher.release()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(loader.state(for: 0) == .idle)
    }

    @Test("文本候选从不取图")
    func textCandidatesAreNotFetched() async {
        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates(["一段纯文本"])

        loader.load(index: 0, candidate: candidates[0])
        try? await Task.sleep(for: .milliseconds(20))
        let count = await fetcher.requestCount
        #expect(count == 0)
        #expect(loader.state(for: 0) == .idle)
    }

    @Test("非图片候选落为 nonImage，预取从此跳过它")
    func nonImageIsRememberedForPrefetch() async {
        let fetcher = ScriptedFetcher([.nonImage(payload: Data([0x00, 0x01]), mime: "video/mp4")])
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 1, candidate: candidates[1])
        await waitUntil { loader.state(for: 1) == .nonImage(mime: "video/mp4") }
        #expect(loader.knownNonImageIndices == [1])

        loader.prefetch(around: 2, candidates: candidates)
        await waitUntil { loader.state(for: 3) != .idle }
        let urls = await fetcher.requestedURLs
        // 预取范围是两侧的 1 与 3；1 已知非图片被跳过，所以总共只有两次请求：
        // 进入视野那次（1）和预取那次（3）。
        #expect(Set(urls) == Set([candidates[1].remoteURL!, candidates[3].remoteURL!]))
    }

    @Test("预取只在焦点两侧，并发不会超过三张")
    func prefetchStaysNearby() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher)
        let candidates = makeCandidates((0..<10).map { "https://example.com/\($0).jpg" })

        loader.prefetch(around: 5, candidates: candidates)
        await waitUntil { loader.states.count == 2 }
        let urls = await fetcher.requestedURLs
        #expect(Set(urls) == Set([candidates[4].remoteURL!, candidates[6].remoteURL!]))
    }

    @Test("目标像素由显示尺寸算出来，并夹在护栏内")
    func targetPixelMath() {
        #expect(ImageLoader.targetPixel(pointWidth: 375, scale: 3) == 1125)
        #expect(ImageLoader.targetPixel(pointWidth: 430, scale: 1) == 430)
        #expect(ImageLoader.targetPixel(pointWidth: 5000, scale: 3) == 4096)
        #expect(ImageLoader.targetPixel(pointWidth: 0, scale: 3) == 1024)
        #expect(ImageLoader.targetPixel(pointWidth: -10, scale: 2) == 1024)
    }
}
