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
    // 每个候选项都得带缓存标识：缺了它 `load` 会停在 `.idle`，整条状态机就测不到。
    CandidateBatch.build(rawItems: items, cacheIdentities: items.map { "key:\($0)" })
}

private let imageItems = (0..<5).map { "https://example.com/\($0).jpg" }

@MainActor
@Suite("取图加载器", .serialized)
struct ImageLoaderTests {

    /// 轮询到状态满足条件为止。取图是异步的，步进由主线程让出来推进。
    private func waitUntil(
        timeout: Duration = .seconds(10),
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

    @Test("窗口外的卡回到 idle——取消不出现在界面上，也不会留下永久骨架")
    func trimmedLoadingReturnsToIdle() async {
        let fetcher = GatedFetcher(outcome: .image(makeImage(300, 300)))
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates(imageItems)

        loader.load(index: 4, candidate: candidates[4])
        await waitUntil { loader.state(for: 4) == .loading }
        #expect(loader.state(for: 4) == .loading)

        // 焦点挪到 0，窗口收到只剩 0：4 身上那次在飞的加载要被打断并退回 idle。
        loader.trim(around: 0, ahead: 0)
        #expect(loader.state(for: 4) == .idle)

        // 放行之后那次迟到的回调无权再改状态。
        await fetcher.release()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(loader.state(for: 4) == .idle)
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

    @Test("没有缓存标识的候选不进管线，也不产生请求")
    func candidateWithoutIdentityIsSkipped() async {
        let fetcher = ScriptedFetcher([.image(makeImage(300, 300))])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        // 直接造一批不带标识的候选：正常路径由 `SessionStore` 整批拒绝，这里验的是兜底那一层。
        let candidates = CandidateBatch.build(rawItems: ["https://example.com/a.jpg"])

        loader.load(index: 0, candidate: candidates[0])
        try? await Task.sleep(for: .milliseconds(20))

        #expect(loader.state(for: 0) == .idle, "没有身份就停在 idle，不留下一个转不完的骨架")
        let count = await fetcher.requestCount
        #expect(count == 0, "没有身份也不该拿下载地址顶上去")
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
        await waitUntil { loader.state(for: 4) == .nonImage(mime: "video/mp4") }
        let urls = await fetcher.requestedURLs
        // 预取范围只有前方 3 与 4（后方不取）；1 已知非图片也不在里面。
        // 总共三次请求：进入视野那次（1），以及预取的那两张（3、4）。
        #expect(Set(urls) == Set([
            candidates[1].remoteURL!, candidates[3].remoteURL!, candidates[4].remoteURL!,
        ]))
    }

    @Test("预取只覆盖前方三张")
    func prefetchStaysNearby() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates((0..<10).map { "https://example.com/\($0).jpg" })

        loader.prefetch(around: 5, candidates: candidates)
        await waitUntil {
            [6, 7, 8].allSatisfy { loader.state(for: $0) == .image(image) }
        }
        let urls = await fetcher.requestedURLs
        #expect(Set(urls) == Set([6, 7, 8].map { candidates[$0].remoteURL! }))
        // 后方不该被取：4 早就加载过了，再请求一次只是占掉一条连接。
        #expect(loader.state(for: 4) == .idle)
    }

    @Test("切页时掐掉在飞的预取，把连接让给焦点")
    func focusCancelsInFlightPrefetch() async {
        let fetcher = GatedFetcher(outcome: .image(makeImage(200, 200)))
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates((0..<20).map { "https://example.com/\($0).jpg" })

        // 预取 1、2、3 之后它们都停在闸门后面。
        loader.prefetch(around: 0, candidates: candidates)
        await waitUntil { loader.state(for: 2) == .loading }

        // 焦点落到 1：它是 keeper，2、3 该被让出去。
        // 这一步在 `trim` 的保护范围之内（0..4），所以 2 变 idle 只能是取消预取造成的。
        loader.focus(index: 1, candidates: candidates)
        #expect(loader.state(for: 1) == .loading, "焦点这张不能被自己掐掉")
        #expect(loader.state(for: 2) == .idle, "在飞的预取让出连接")
        #expect(loader.state(for: 3) == .idle)

        await fetcher.release()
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
    /// 但保留的边界是**字节**，不是张数：90MB 装得下二十来张 1160px 的竖图，
    /// 按「9 张」硬砍会在预算还很宽裕时就把第 10 张扔掉，回滑就要重新下载。
    @Test("预算够就都留着——不再按张数硬砍")
    func trimKeepsBitmapsWithinBudget() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let loader = ImageLoader(fetcher: fetcher, thumbnails: nil)
        let candidates = makeCandidates((0..<20).map { "https://example.com/\($0).jpg" })

        for index in 0..<10 {
            loader.load(index: index, candidate: candidates[index])
            await waitUntil { loader.state(for: index) == .image(image) }
        }
        // 10 张 200×200 加起来约 1.6MB，离默认的 90MB 很远。
        loader.trim(around: 9, ahead: 0)

        let kept = (0..<10).filter { loader.state(for: $0) == .image(image) }
        #expect(kept.count == 10, "预算装得下就不该扔")
    }

    @Test("预算不够时从离焦点最远的开始淘汰")
    func trimEvictsFarthestFirst() async {
        let image = makeImage(200, 200)
        let fetcher = ScriptedFetcher([.image(image)])
        // 只给三张的预算；`ahead` 传 0，把前方的保护区让开，单看字节这条规则。
        let loader = ImageLoader(
            fetcher: fetcher,
            budget: ImageCacheBudget(costLimit: image.byteCost * 3),
            thumbnails: nil
        )
        let candidates = makeCandidates((0..<20).map { "https://example.com/\($0).jpg" })

        for index in 0..<10 {
            loader.load(index: index, candidate: candidates[index])
            await waitUntil { loader.state(for: index) == .image(image) }
        }

        loader.trim(around: 9, ahead: 0)

        let kept = (0..<10).filter { loader.state(for: $0) == .image(image) }
        #expect(kept == [7, 8, 9], "留下的必须是离焦点最近的三张")
        // 被淘汰的那张重新进入视野时要还能再取一次，而不是永远卡在旧结局上。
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

        loader.trim(around: 9, ahead: 1)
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

/// 续加载的触发点：不在「用户滑到尾部卡片」，而在「前方凑不满预取窗口」。
///
/// 这一条比它看起来重要——判定写松了会变成每停一下就发一次前台往返，
/// 写紧了就退回到「等滑到尾卡才发」，那几秒空白又回来了。
@MainActor
@Suite("预取窗口是否够用", .serialized)
struct PrefetchWindowTests {

    private func loader() -> ImageLoader {
        ImageLoader(fetcher: ScriptedFetcher([.image(makeImage(40, 40))]), thumbnails: nil)
    }

    @Test("五张、前方三张：从倒数第三张起才算短缺")
    func shortOnlyNearTail() {
        let candidates = makeCandidates(imageItems)   // 5 张，ahead 默认 3
        let loader = loader()

        // 0 与 1：前方还有 3 张以上可铺，不该提前发请求。
        #expect(!loader.isPrefetchWindowShort(at: 0, candidates: candidates))
        #expect(!loader.isPrefetchWindowShort(at: 1, candidates: candidates))
        // 2、3、4：凑不满三张了。
        #expect(loader.isPrefetchWindowShort(at: 2, candidates: candidates))
        #expect(loader.isPrefetchWindowShort(at: 3, candidates: candidates))
        #expect(loader.isPrefetchWindowShort(at: 4, candidates: candidates))
    }

    @Test("文本候选占位但不产出图，因此在窗口里等于没铺上")
    func textCandidatesCountAsMissing() {
        // 焦点 0 前方是「文本、图、图」：只看下标够了三张，能铺的只有两张。
        let candidates = makeCandidates([
            "https://example.com/0.jpg",
            "这一项是文本",
            "https://example.com/2.jpg",
            "https://example.com/3.jpg",
        ])
        let loader = loader()
        #expect(loader.isPrefetchWindowShort(at: 0, candidates: candidates))

        // 同样是四张，但前方三张都是图：够用，不该触发续加载。
        let allImages = makeCandidates((0..<4).map { "https://example.com/\($0).jpg" })
        #expect(!loader.isPrefetchWindowShort(at: 0, candidates: allImages))
    }

    @Test("空列表与越界下标不崩，也不谎报短缺")
    func degenerateInputs() {
        let loader = loader()
        #expect(!loader.isPrefetchWindowShort(at: 0, candidates: []))
        // 越界由 policy 夹回去，不该因为下标错就认为「该续加载」。
        let candidates = makeCandidates(imageItems)
        #expect(!loader.isPrefetchWindowShort(at: 99, candidates: candidates))
    }
}
