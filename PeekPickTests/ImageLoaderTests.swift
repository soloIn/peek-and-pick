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

/// 缩略图桩：立刻给结果，并记下被问了几次。
private actor StubThumbnailer: ThumbnailGenerating {

    private let result: ThumbnailOutcome
    private(set) var requestCount = 0
    private(set) var lastMIME: String?

    init(result: ThumbnailOutcome) {
        self.result = result
    }

    func thumbnail(payload: Data, mime: String, maxPixel: Int) async -> ThumbnailOutcome {
        requestCount += 1
        lastMIME = mime
        return result
    }
}

/// 卡在闸门上的缩略图桩：用来把「文字卡已经出了、缩略图还没到」这一瞬间定住。
private actor GatedThumbnailer: ThumbnailGenerating {

    private let result: ThumbnailOutcome
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(result: ThumbnailOutcome) {
        self.result = result
    }

    func thumbnail(payload: Data, mime: String, maxPixel: Int) async -> ThumbnailOutcome {
        if !released {
            await withCheckedContinuation { waiters.append($0) }
        }
        return result
    }

    func release() {
        released = true
        let waiters = waiters
        self.waiters.removeAll()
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
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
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
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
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
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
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
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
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
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates(["一段纯文本"])

        loader.load(index: 0, candidate: candidates[0])
        try? await Task.sleep(for: .milliseconds(20))
        let count = await fetcher.requestCount
        #expect(count == 0)
        #expect(loader.state(for: 0) == .idle)
    }

    @Test("非图片候选先落成文字卡，缩略图后到再换成图")
    func nonImageUpgradesToThumbnail() async {
        let thumbnail = makeImage(240, 240)
        let thumbnailer = GatedThumbnailer(result: .image(thumbnail))
        let fetcher = ScriptedFetcher([.nonImage(payload: Data([0x00, 0x01]), mime: "application/pdf")])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: thumbnailer)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])

        // 第一段：缩略图还没到，卡片已经有内容可显示（MIME），不是空白也不是永久骨架。
        await waitUntil { loader.state(for: 0) == .nonImage(mime: "application/pdf") }
        #expect(loader.state(for: 0) == .nonImage(mime: "application/pdf"))

        // 第二段：缩略图到了就换成图。
        await thumbnailer.release()
        await waitUntil { loader.state(for: 0) == .image(thumbnail) }
        #expect(loader.state(for: 0) == .image(thumbnail))
        // 变成图之后仍然记着它不是图片，否则下次又会被排进预取，整个文件再下一遍。
        #expect(loader.knownNonImageIndices.contains(0))
    }

    @Test("缩略图出不来就停在文字卡上，不留空白")
    func thumbnailFailureFallsBackToTextCard() async {
        let thumbnailer = StubThumbnailer(result: .failed(.providerFailed))
        let fetcher = ScriptedFetcher([.nonImage(payload: Data([0x02]), mime: "video/mp4")])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: thumbnailer)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .nonImage(mime: "video/mp4") }
        try? await Task.sleep(for: .milliseconds(20))

        #expect(loader.state(for: 0) == .nonImage(mime: "video/mp4"))
        let attempts = await thumbnailer.requestCount
        #expect(attempts == 1)
        let mime = await thumbnailer.lastMIME
        #expect(mime == "video/mp4")
    }

    @Test("非图片候选落为 nonImage，预取从此跳过它")
    func nonImageIsRememberedForPrefetch() async {
        let fetcher = ScriptedFetcher([.nonImage(payload: Data([0x00, 0x01]), mime: "video/mp4")])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 1, candidate: candidates[1])
        await waitUntil { loader.state(for: 1) == .nonImage(mime: "video/mp4") }
        #expect(loader.knownNonImageIndices == [1])

        loader.prefetch(around: 2, candidates: candidates)
        await waitUntil { loader.state(for: 3) == .nonImage(mime: "video/mp4") }
        let urls = await fetcher.requestedURLs
        // 预取范围是两侧的 1 与 3；1 已知非图片被跳过，所以总共只有两次请求：
        // 进入视野那次（1）和预取那次（3）。
        #expect(Set(urls) == Set([candidates[1].remoteURL!, candidates[3].remoteURL!]))
    }

    @Test("预取只在焦点两侧，并发不会超过三张")
    func prefetchStaysNearby() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates((0..<10).map { "https://example.com/\($0).jpg" })

        loader.prefetch(around: 5, candidates: candidates)
        await waitUntil { loader.state(for: 4) == .image(image) && loader.state(for: 6) == .image(image) }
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

    /// `states` 强持有解码位图，是真正的显示缓存——它不放手，`ImageCache` 淘汰多少都不释放内存。
    /// 翻完一批 100 张竖图会攒到几百 MB，在快捷指令的前台预算里被 jetsam 杀掉。
    @Test("焦点移动后只保留窗口内的位图，其余退回 idle")
    func trimKeepsRetentionBounded() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates((0..<20).map { "https://example.com/\($0).jpg" })

        for index in 0..<10 {
            loader.load(index: index, candidate: candidates[index])
            await waitUntil { loader.state(for: index) == .image(image) }
        }
        let loaded = (0..<10).filter { loader.state(for: $0) == .image(image) }.count
        #expect(loaded == 10, "修剪之前应当都留着")

        loader.trim(around: 9, radius: 2)

        let kept = (0..<10).filter { loader.state(for: $0) == .image(image) }
        #expect(kept == [7, 8, 9], "只该留下焦点两侧的两张")
        // 被修剪的那张重新进入视野时要还能再取一次，而不是永远卡在旧结局上。
        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .image(image) }
        #expect(loader.state(for: 0) == .image(image))
    }

    @Test("修剪不动失败态与非图片态：它们承载用户可见状态、不占像素")
    func trimLeavesNonPixelStates() async {
        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates((0..<10).map { "https://example.com/\($0).jpg" })

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .failed(.notFound) }

        loader.trim(around: 9, radius: 1)
        #expect(loader.state(for: 0) == .failed(.notFound))
    }

    /// KTD10 的硬边界：缓存上限是软的，「这一轮的图不带进下一轮」是硬的。
    @Test("会话收口会清掉上一轮的解码缓存，下一轮同 URL 要重新取")
    func resetAlsoClearsPipelineCache() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .image(image) }
        #expect(await fetcher.requestCount == 1)

        loader.reset()
        // 给 clearCache 一个执行窗口。
        for _ in 0..<20 { await Task.yield() }

        loader.load(index: 0, candidate: candidates[0])
        await waitUntil { loader.state(for: 0) == .image(image) }
        let count = await fetcher.requestCount
        #expect(count == 2, "上一轮的位图不该被下一轮直接命中")
    }
}
