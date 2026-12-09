import CoreGraphics
import Foundation
import ImageIO
import Testing

@testable import PeekPickCore

// MARK: - 测试替身

/// 按剧本回放的取图实现。剧本用尽后就重复最后一条，模拟「一直失败」或「一直是这张图」。
actor ScriptedFetcher: ImageFetching {

    private var script: [ImageFetchOutcome]
    private let repeatsLast: Bool
    private(set) var requestedURLs: [URL] = []
    private(set) var requestedPixels: [Int] = []

    init(_ script: [ImageFetchOutcome], repeatsLast: Bool = true) {
        self.script = script
        self.repeatsLast = repeatsLast
    }

    var requestCount: Int { requestedURLs.count }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        requestedURLs.append(url)
        requestedPixels.append(targetPixel)
        guard !script.isEmpty else { return .failed(.notFound) }
        let outcome = script.count == 1 && repeatsLast ? script[0] : script.removeFirst()
        return outcome
    }
}

/// 让测试精确控制「请求已经开始」与「请求可以结束了」两个时刻，不用时间窗去赌。
actor FetchGate {

    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var hasStarted = false
    private var isReleased = false

    func markStarted() {
        hasStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilStarted() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func waitForRelease() async {
        guard !isReleased else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func release() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

/// 卡在闸门上的取图实现，用来验收「先写缓存、再看取消」这条顺序。
actor GatedFetcher: ImageFetching {

    private let gate: FetchGate
    private let outcome: ImageFetchOutcome

    init(gate: FetchGate, outcome: ImageFetchOutcome) {
        self.gate = gate
        self.outcome = outcome
    }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        await gate.markStarted()
        await gate.waitForRelease()
        return outcome
    }
}

/// 只记录、不真睡的时钟：退避一秒都不必等，但也不改写被测代码的时间语义。
actor RecordingClock: BackoffClock {

    private(set) var slept: [Duration] = []

    func sleep(for duration: Duration) async {
        slept.append(duration)
    }

    var recordedDelays: [Duration] { slept }
}

/// 记录「这次取图有没有被取消」。
actor CancellationSpy {

    private var cancelled = false

    var wasCancelled: Bool { cancelled }

    func markCancelled() {
        cancelled = true
    }
}

/// 会响应取消的取图实现：取消时立即结束，并让外面知道它被掐了。
actor CancellableFetcher: ImageFetching {

    private let gate: FetchGate
    private let spy: CancellationSpy
    private let outcome: ImageFetchOutcome

    init(gate: FetchGate, spy: CancellationSpy, outcome: ImageFetchOutcome) {
        self.gate = gate
        self.spy = spy
        self.outcome = outcome
    }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        await gate.markStarted()
        return await withTaskCancellationHandler {
            await gate.waitForRelease()
            return outcome
        } onCancel: {
            // 真的传输被掐断时就是这样：系统回调失败，请求就此结束。
            Task {
                await spy.markCancelled()
                await gate.release()
            }
        }
    }
}

/// 有界轮询：只用在「必须等另一个任务推进到某一步」的地方，不用来等时间。
func eventually(timeout: Duration = .seconds(2), _ condition: @escaping () async -> Bool) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return await condition()
}

private let sampleURL = URL(string: "https://example.com/a.jpg")!

private func makePipeline(
    fetcher: any ImageFetching,
    clock: any BackoffClock = RecordingClock(),
    costLimit: Int = 64 * 1024 * 1024,
    disk: DiskImageCache? = nil
) -> (ImagePipeline, ImageCache) {
    let cache = ImageCache(costLimit: costLimit, countLimit: 8)
    let pipeline = ImagePipeline(fetcher: fetcher, cache: cache, clock: clock, disk: disk)
    return (pipeline, cache)
}

/// 每次给一个自己的临时目录，测试之间不共享条目（也就不用互相清理）。
private func makeDiskCache(budget: Int = DiskCacheBudget.standardBytes) -> (DiskImageCache, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("peekpick-pipeline-disk", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    return (DiskImageCache(directory: root, budget: budget), root)
}

// MARK: - 造图

private func makeCGImage(width: Int, height: Int) -> CGImage {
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
    return context.makeImage()!
}

private func makeDecodedImage(width: Int, height: Int) -> DecodedImage {
    DecodedImage(cgImage: makeCGImage(width: width, height: height))
}

private func makePNGData(width: Int, height: Int) -> Data {
    let image = makeCGImage(width: width, height: height)
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(
        data as CFMutableData,
        "public.png" as CFString,
        1,
        nil
    )!
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

// MARK: - 降采样

@Suite("降采样")
struct ImageDownsamplerTests {

    @Test("长边缩到目标像素，比例不变")
    func longEdgeFitsTarget() {
        let data = makePNGData(width: 1200, height: 900)
        let decoded = ImageDownsampler.downsample(data: data, maxPixel: 600)
        let image = try! #require(decoded)
        #expect(max(image.pixelWidth, image.pixelHeight) == 600)
        // 4:3 保持：600 × 450，允许 ±1 的取整误差。
        #expect(abs(image.pixelHeight - 450) <= 1)
    }

    @Test("已经比目标小的图不放大")
    func neverUpscales() {
        let data = makePNGData(width: 300, height: 200)
        let image = ImageDownsampler.downsample(data: data, maxPixel: 600)
        #expect(image?.pixelWidth == 300)
        #expect(image?.pixelHeight == 200)
    }

    @Test("目标像素由调用方传入：375 与 1024 得到不同结果")
    func targetPixelComesFromCaller() {
        let data = makePNGData(width: 1200, height: 900)
        let small = ImageDownsampler.downsample(data: data, maxPixel: 375)
        let large = ImageDownsampler.downsample(data: data, maxPixel: 1024)
        #expect(small?.pixelWidth == 375)
        #expect(large?.pixelWidth == 1024)
        #expect((small?.byteCost ?? 0) < (large?.byteCost ?? 0))
    }

    @Test("非图片数据解不出图，返回 nil")
    func garbageReturnsNil() {
        #expect(ImageDownsampler.downsample(data: Data("not an image".utf8), maxPixel: 300) == nil)
        #expect(ImageDownsampler.downsample(data: Data(), maxPixel: 300) == nil)
    }

    @Test(
        "目标尺寸换算不放大、不丢比例",
        arguments: [
            (sourceWidth: 4000, sourceHeight: 3000, maxPixel: 1000, width: 1000, height: 750),
            (sourceWidth: 3000, sourceHeight: 4000, maxPixel: 1000, width: 750, height: 1000),
            (sourceWidth: 200, sourceHeight: 100, maxPixel: 1000, width: 200, height: 100),
            (sourceWidth: 1000, sourceHeight: 1000, maxPixel: 375, width: 375, height: 375)
        ]
    )
    func targetSizeMath(
        sourceWidth: Int,
        sourceHeight: Int,
        maxPixel: Int,
        width: Int,
        height: Int
    ) {
        let size = ImageDownsampler.targetSize(
            sourceWidth: sourceWidth,
            sourceHeight: sourceHeight,
            maxPixel: maxPixel
        )
        #expect(Int(size.width) == width)
        #expect(Int(size.height) == height)
    }

    @Test("实测字节数不是「边长 × 4」推出来的")
    func byteCostIsMeasured() {
        let image = makeDecodedImage(width: 100, height: 50)
        #expect(image.byteCost == image.cgImage.bytesPerRow * 50)
        #expect(image.byteCost > 0)
    }
}

// MARK: - 失败分类与预算

@Suite("失败分类与预算")
struct ImageFailureTests {

    @Test(
        "可重试的只有传输层、429 与 5xx",
        arguments: [
            (ImageFetchFailure.transport(.offline), true),
            (.transport(.timedOut), true),
            (.transport(.interrupted), true),
            (.transport(.serverUnavailable), true),
            (.httpStatus(429), true),
            (.httpStatus(500), true),
            (.httpStatus(503), true),
            (.notFound, false),
            (.httpStatus(403), false),
            (.payloadTooLarge(limit: 1), false),
            (.decodeFailed, false),
            (.invalidURL, false),
            // 明文 http 被传输安全策略拒绝：重试三次也不会有一次成功。
            (.insecureConnectionBlocked, false),
            (.blockedByPolicy(.loopbackHost), false)
        ]
    )
    func retryability(failure: ImageFetchFailure, expected: Bool) {
        #expect(failure.isRetryable == expected)
    }

    @Test("面向用户的是短句，不是裸状态码")
    func shortDescriptions() {
        #expect(ImageFetchFailure.notFound.shortDescription == "内容不存在")
        #expect(ImageFetchFailure.payloadTooLarge(limit: 1).shortDescription == "内容太大")
        #expect(ImageFetchFailure.httpStatus(403).shortDescription == "服务器返回 403")
    }

    @Test("字节上限按类型分两档：图片 128MB、非图片 24MB，没给类型按图片算")
    func sizeCapDependsOnMIME() {
        #expect(ImageFetchBudget.maxImageBytes == 128 * 1024 * 1024)
        #expect(ImageFetchBudget.maxPayloadBytes == 24 * 1024 * 1024)
        // 45MP 的原始 JPEG 落在 30–50MB，16MB 那版把它们一概判成「内容太大」。
        #expect(ImageFetchBudget.allows(declaredLength: 40 * 1024 * 1024, mime: "image/jpeg"))
        #expect(!ImageFetchBudget.allows(declaredLength: 129 * 1024 * 1024, mime: "image/jpeg"))
        // 没有 Content-Type 的按图片算：很多图床不给，按窄的那一档会误杀。
        #expect(ImageFetchBudget.byteCap(forMIME: nil) == ImageFetchBudget.maxImageBytes)
        #expect(ImageFetchBudget.allows(receivedBytes: 30 * 1024 * 1024, mime: nil))
        // 非图片只是缩略图的原料，128MB 的视频没有意义。
        #expect(ImageFetchBudget.byteCap(forMIME: "video/mp4") == ImageFetchBudget.maxPayloadBytes)
        #expect(!ImageFetchBudget.allows(receivedBytes: 25 * 1024 * 1024, mime: "video/mp4"))
        #expect(ImageFetchBudget.allows(receivedBytes: 25 * 1024 * 1024, mime: "image/png"))
    }

    @Test("重试三次，退避约 0.6 / 1.8 / 4 秒，总共最多四次请求")
    func retryPolicyShape() {
        let policy = RetryPolicy.standard
        #expect(policy.maxAttempts == 4)
        #expect(policy.delay(afterAttempt: 1) == .milliseconds(600))
        #expect(policy.delay(afterAttempt: 2) == .milliseconds(1800))
        #expect(policy.delay(afterAttempt: 3) == .milliseconds(4000))
        #expect(policy.delay(afterAttempt: 4) == nil)
        #expect(policy.shouldRetry(after: .transport(.offline), completedAttempts: 3))
        #expect(!policy.shouldRetry(after: .transport(.offline), completedAttempts: 4))
        #expect(!policy.shouldRetry(after: .notFound, completedAttempts: 1))
    }

    @Test(
        "URLError 的码翻成失败分类：断网类归离线，ATS 拒绝不重试",
        arguments: [
            (NSURLErrorNotConnectedToInternet, ImageFetchFailure.transport(.offline)),
            (NSURLErrorNetworkConnectionLost, .transport(.offline)),
            (NSURLErrorCannotFindHost, .transport(.offline)),
            (NSURLErrorTimedOut, .transport(.timedOut)),
            (NSURLErrorAppTransportSecurityRequiresSecureConnection, .insecureConnectionBlocked),
            (NSURLErrorSecureConnectionFailed, .insecureConnectionBlocked),
            (NSURLErrorCancelled, .transport(.interrupted)),
            (-1, .transport(.interrupted))
        ]
    )
    func urlErrorMapping(code: Int, expected: ImageFetchFailure) {
        #expect(ImageFetchFailure(urlErrorCode: code) == expected)
    }
}

// MARK: - 管线

@Suite("取图管线")
struct ImagePipelineTests {

    @Test("出图：返回降采样结果并写入缓存")
    func successCachesImage() async {
        let data = makePNGData(width: 1200, height: 900)
        let image = try! #require(ImageDownsampler.downsample(data: data, maxPixel: 300))
        let fetcher = ScriptedFetcher([.image(image)])
        let (pipeline, cache) = makePipeline(fetcher: fetcher)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(outcome.asImage?.pixelWidth == 300)

        let cached = await cache.image(forKey: ImageCacheKey(identity: "content-1", targetPixel: 300))
        #expect(cached != nil)
        let count = await cache.count
        #expect(count == 1)
        let requests = await fetcher.requestCount
        #expect(requests == 1)
    }

    @Test("404 不重试，一次就落为失败")
    func notFoundDoesNotRetry() async {
        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let clock = RecordingClock()
        let (pipeline, cache) = makePipeline(fetcher: fetcher, clock: clock)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(outcome.asFailure == .notFound)

        let requests = await fetcher.requestCount
        let slept = await clock.recordedDelays
        let cached = await cache.count
        #expect(requests == 1)
        #expect(slept.isEmpty)
        #expect(cached == 0)
    }

    @Test(
        "可重试的失败最多重试三次后落为失败",
        arguments: [
            ImageFetchFailure.httpStatus(500),
            .httpStatus(429),
            .transport(.interrupted),
            .transport(.offline)
        ]
    )
    func retriesThenGivesUp(failure: ImageFetchFailure) async {
        let fetcher = ScriptedFetcher([.failed(failure)])
        let clock = RecordingClock()
        let (pipeline, _) = makePipeline(fetcher: fetcher, clock: clock)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(outcome.asFailure == failure)

        let requests = await fetcher.requestCount
        let slept = await clock.recordedDelays
        #expect(requests == 4)
        #expect(slept == [.milliseconds(600), .milliseconds(1800), .milliseconds(4000)])
    }

    @Test("失败不写负缓存：下一次调用会重新请求")
    func failureIsNotCached() async {
        let data = makePNGData(width: 400, height: 300)
        let image = try! #require(ImageDownsampler.downsample(data: data, maxPixel: 300))
        let fetcher = ScriptedFetcher([.failed(.notFound), .image(image)], repeatsLast: false)
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let first = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(first.asFailure == .notFound)

        let second = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(second.asImage != nil)

        let requests = await fetcher.requestCount
        #expect(requests == 2)
    }

    @Test("非图片载荷原样返回，不当失败也不进图缓存")
    func nonImagePassesThrough() async {
        let payload = Data([0x00, 0x01, 0x02, 0x03])
        let fetcher = ScriptedFetcher([.nonImage(payload: payload, mime: "video/mp4")])
        let (pipeline, cache) = makePipeline(fetcher: fetcher)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        let nonImage = try! #require(outcome.asNonImage)
        #expect(nonImage.payload == payload)
        #expect(nonImage.mime == "video/mp4")

        let count = await cache.count
        #expect(count == 0)
    }

    @Test("同一 URL 并发两处要，只发一次请求，两边都拿到结果")
    func concurrentCallsDeduplicate() async {
        let data = makePNGData(width: 600, height: 450)
        let image = try! #require(ImageDownsampler.downsample(data: data, maxPixel: 300))
        let gate = FetchGate()
        let fetcher = GatedFetcher(gate: gate, outcome: .image(image))
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let first = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }
        let second = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }

        await gate.waitUntilStarted()
        // 给第二个调用方留出进入管线的机会，再放行——否则测到的可能是「缓存命中」而不是「去重」。
        try? await Task.sleep(for: .milliseconds(30))
        let inFlight = await pipeline.inFlightCount
        #expect(inFlight == 1)

        await gate.release()
        let outcomes = await (first.value, second.value)
        #expect(outcomes.0.asImage != nil)
        #expect(outcomes.1.asImage != nil)
        #expect(outcomes.0.asImage?.cgImage === outcomes.1.asImage?.cgImage)
    }

    @Test("离屏后才下完的图进缓存，重新可见时直接命中")
    func lateCompletionIsStillCached() async {
        let data = makePNGData(width: 600, height: 450)
        let image = try! #require(ImageDownsampler.downsample(data: data, maxPixel: 300))
        let fetcher = ScriptedFetcher([.image(image)])
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        _ = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        let again = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(again.asImage != nil)

        let requests = await fetcher.requestCount
        #expect(requests == 1)
    }

    @Test("任务被取消时结果是「已取消」，而图仍然留下")
    func cancellationDoesNotDiscardWork() async {
        let data = makePNGData(width: 600, height: 450)
        let image = try! #require(ImageDownsampler.downsample(data: data, maxPixel: 300))
        let gate = FetchGate()
        let fetcher = GatedFetcher(gate: gate, outcome: .image(image))
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let task = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }
        await gate.waitUntilStarted()
        task.cancel()
        await gate.release()

        let outcome = await task.value
        #expect(outcome.isCancelled)
        // 顺序的验收：取消发生在「已写缓存」之后，所以图不该白白丢掉。
        let cached = await pipeline.cachedImage(for: "content-1", targetPixel: 300)
        #expect(cached != nil)
    }


    // MARK: 取消要真的停掉传输

    /// #6 的回归证据：`slot.task` 是非结构化任务，调用方被取消不会传下去。
    /// 没有这一下，划走的每张卡都把 16MB 下完，而连接数只有 3——
    /// 新进入视野的那张排在它们后面，表现为几十秒的骨架屏。
    @Test("唯一等待方取消后，在飞的那次传输被真的掐掉")
    func cancelStopsTransferWhenLastWaiterLeaves() async {
        let gate = FetchGate()
        let spy = CancellationSpy()
        let fetcher = CancellableFetcher(gate: gate, spy: spy, outcome: .failed(.notFound))
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let task = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }
        await gate.waitUntilStarted()
        task.cancel()
        _ = await task.value

        // 有界等待：真回归时这里给出明确的失败，而不是把测试挂死。
        let cancelled = await eventually { await spy.wasCancelled }
        #expect(cancelled, "最后一个等待方走了，传输就该被掐掉")
    }

    @Test("还有别的等待方时不掐传输：一处划走不该影响另一处")
    func cancelKeepsTransferWhenAnotherWaiterRemains() async {
        let gate = FetchGate()
        let spy = CancellationSpy()
        let image = makeDecodedImage(width: 200, height: 200)
        let fetcher = CancellableFetcher(gate: gate, spy: spy, outcome: .image(image))
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let first = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }
        let second = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }
        await gate.waitUntilStarted()
        // 两个都挂上等待再取消，否则「只剩一个等待方」的时机不确定。
        #expect(await eventually { await pipeline.waiterCount == 2 })

        first.cancel()
        // 先放闸再收尾：传输没被掐时 `first` 要等闸门才结束，反过来会死等。
        await gate.release()

        let outcome = await second.value
        #expect(outcome.asImage != nil, "另一个等待方仍应拿到图")
        #expect(await spy.wasCancelled == false)
        #expect((await first.value).isCancelled, "被取消的那一方仍应拿到「已取消」")
    }

    @Test("同一缓存标识在不同目标像素下是两份缓存，各请求一次")
    func differentTargetPixelsAreSeparateEntries() async {
        let image = makeDecodedImage(width: 200, height: 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        _ = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 375)
        _ = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 1024)
        _ = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 375)

        let requests = await fetcher.requestCount
        #expect(requests == 2)
        let small = await pipeline.cachedImage(for: "content-1", targetPixel: 375)
        let large = await pipeline.cachedImage(for: "content-1", targetPixel: 1024)
        #expect(small != nil)
        #expect(large != nil)
        let other = await pipeline.cachedImage(for: "content-1", targetPixel: 800)
        #expect(other == nil)
    }

    @Test("同一缓存标识换了下载地址：只发一次请求，两次拿到同一张图")
    func identityOutranksDownloadURL() async {
        let image = makeDecodedImage(width: 200, height: 200)
        let fetcher = ScriptedFetcher([.image(image)])
        let (pipeline, _) = makePipeline(fetcher: fetcher)
        // 签名地址每轮都换 token，内容其实一样。身份相同就不该再取第二次。
        let refreshed = URL(string: "https://cdn.example.com/a.jpg?token=fresh")!

        let first = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        let second = await pipeline.image(for: refreshed, identity: "content-1", targetPixel: 300)

        #expect(first.asImage != nil)
        #expect(second.asImage?.pixelWidth == 200)
        let requests = await fetcher.requestCount
        #expect(requests == 1, "身份相同，换了地址也不该再取一次")
    }

    @Test("同一地址换了两份内容：各取一次，互不顶替")
    func sameURLWithDifferentIdentitiesIsNotMerged() async {
        let left = makeDecodedImage(width: 200, height: 200)
        let right = makeDecodedImage(width: 300, height: 150)
        let fetcher = ScriptedFetcher([.image(left), .image(right)], repeatsLast: false)
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let a = await pipeline.image(for: sampleURL, identity: "slot-1", targetPixel: 300)
        let b = await pipeline.image(for: sampleURL, identity: "slot-2", targetPixel: 300)

        #expect(a.asImage?.pixelWidth == 200)
        #expect(b.asImage?.pixelWidth == 300, "地址一样不代表内容一样，合并会让后一张显示前一张")
        let requests = await fetcher.requestCount
        #expect(requests == 2)

        let cachedA = await pipeline.cachedImage(for: "slot-1", targetPixel: 300)
        let cachedB = await pipeline.cachedImage(for: "slot-2", targetPixel: 300)
        #expect(cachedA?.pixelWidth == 200)
        #expect(cachedB?.pixelWidth == 300)
    }

    @Test("明文 http 不被安全闸门拦下（局域网壁纸服务就靠它），失败交给传输层判定")
    func plainHTTPIsNotBlockedByPolicy() async {
        // 安全闸门只管「本机与链路本地」，不管协议：用户自己的 `http://192.168.1.10/a.jpg`
        // 必须能过。明文能不能真的取到，由系统的传输安全策略说了算，所以这里验的是
        // 「管线放行、失败照原样上抛、不崩」。
        let fetcher = ScriptedFetcher([.failed(.insecureConnectionBlocked)])
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let outcome = await pipeline.image(
            for: URL(string: "http://example.com/a.jpg")!,
            identity: "content-1",
            targetPixel: 300
        )
        #expect(outcome.asFailure == .insecureConnectionBlocked)
        #expect(outcome.asFailure?.shortDescription == "只能用 HTTPS 地址")

        let requests = await fetcher.requestCount
        #expect(requests == 1)
    }

    @Test("回环地址在管线里再拦一次（纵深防御）")
    func loopbackIsBlockedAtPipelineLevel() async {
        let fetcher = ScriptedFetcher([.failed(.decodeFailed)])
        let (pipeline, _) = makePipeline(fetcher: fetcher)

        let outcome = await pipeline.image(
            for: URL(string: "http://127.0.0.1/a.jpg")!,
            identity: "content-1",
            targetPixel: 300
        )
        #expect(outcome.asFailure == .blockedByPolicy(.loopbackHost))

        let requests = await fetcher.requestCount
        #expect(requests == 0)
    }

    // MARK: 磁盘层接进来的那一段

    @Test("预置磁盘条目后取图：不联网，尺寸与预置时一致，并晋升内存")
    func diskHitSkipsNetwork() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = makeDecodedImage(width: 300, height: 220)
        let encoded = try! #require(ImageEncoder.encode(source))
        await disk.put(
            DiskCacheEntry(bytes: encoded.bytes, kind: .image, mime: encoded.mime, targetPixel: 300),
            for: "content-1"
        )

        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(outcome.asImage?.pixelWidth == 300)
        #expect(await fetcher.requestCount == 0, "磁盘命中就不该发请求")
        #expect(await pipeline.cachedImage(for: "content-1", targetPixel: 300) != nil, "命中之后要晋升内存")
    }

    @Test("网络取到之后落盘：清掉内存层再取，命中磁盘且请求数不增")
    func networkResultLandsOnDisk() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = ScriptedFetcher([.image(makeDecodedImage(width: 240, height: 240))])
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        _ = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(await fetcher.requestCount == 1)
        await pipeline.flushPendingWrites()

        // 换轮：内存与在飞都清掉，磁盘不受影响。
        await pipeline.clearCache()

        let again = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(again.asImage?.pixelWidth == 240)
        #expect(await fetcher.requestCount == 1, "第二次该从磁盘来")
    }

    @Test("取图还没回来就清缓存：结果仍然落盘，但不进内存")
    func lateResultLandsOnDiskButNotInMemory() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = makeDecodedImage(width: 200, height: 200)
        let gate = FetchGate()
        let fetcher = GatedFetcher(gate: gate, outcome: .image(image))
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        let task = Task { await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300) }
        await gate.waitUntilStarted()
        await pipeline.clearCache()
        await gate.release()

        let outcome = await task.value
        #expect(outcome.asImage != nil, "已经下完的图仍然交给这一次调用")
        #expect(await pipeline.cachedImage(for: "content-1", targetPixel: 300) == nil, "迟到的位图不许穿进下一轮")
        await pipeline.flushPendingWrites()
        #expect(await disk.entry(for: "content-1", targetPixel: 300) != nil, "结果已经产生，就该留在磁盘上")
    }

    @Test("磁盘条目被截断：删掉它、回退网络，界面上不出半张图")
    func truncatedDiskEntryFallsBackToNetwork() async throws {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = makeDecodedImage(width: 300, height: 300)
        let encoded = try #require(ImageEncoder.encode(image))
        await disk.put(
            DiskCacheEntry(bytes: encoded.bytes, kind: .image, mime: encoded.mime, targetPixel: 300),
            for: "content-1"
        )

        // 手工把条目文件切成半条，模拟写盘中断。
        let directory = root.appendingPathComponent(DiskCacheFormat.directoryName, isDirectory: true)
        let name = try #require(try FileManager.default.contentsOfDirectory(atPath: directory.path).first)
        let file = directory.appendingPathComponent(name)
        let full = try Data(contentsOf: file)
        try full.prefix(full.count / 2).write(to: file)

        let fetcher = ScriptedFetcher([.image(image)])
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(outcome.asImage?.pixelWidth == 300)
        #expect(await fetcher.requestCount == 1, "坏条目要回退到网络")
        await pipeline.flushPendingWrites()
        // 坏的那条被扔掉了，但同一条路上来的新结果又把位置填了回来——这正是 F3 的第二段。
        let repaired = await disk.entry(for: "content-1", targetPixel: 300)
        #expect(repaired != nil, "重新取到的结果要落回磁盘")
        #expect(repaired?.kind == .image)
    }

    @Test("非图片载荷命中磁盘：直接交回，不联网")
    func payloadHitSkipsNetwork() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data(repeating: 0x42, count: 500)
        await disk.put(
            DiskCacheEntry(bytes: payload, kind: .payload, mime: "video/mp4", targetPixel: 300),
            for: "clip-1"
        )

        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        let outcome = await pipeline.image(for: sampleURL, identity: "clip-1", targetPixel: 300)
        let nonImage = try! #require(outcome.asNonImage)
        #expect(nonImage.payload == payload)
        #expect(nonImage.mime == "video/mp4")
        #expect(await fetcher.requestCount == 0)
    }

    @Test("非图片结果也落盘：换轮之后再取，整包载荷不再重下")
    func nonImageResultLandsOnDisk() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data(repeating: 0x07, count: 800)
        let fetcher = ScriptedFetcher([.nonImage(payload: payload, mime: "video/mp4")])
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        _ = await pipeline.image(for: sampleURL, identity: "clip-1", targetPixel: 300)
        #expect(await fetcher.requestCount == 1)
        await pipeline.flushPendingWrites()
        await pipeline.clearCache()

        let again = await pipeline.image(for: sampleURL, identity: "clip-1", targetPixel: 300)
        #expect(again.asNonImage?.payload == payload)
        #expect(await fetcher.requestCount == 1)
    }

    @Test("失败不落盘：断一次网不会在磁盘上留下几十秒的负缓存")
    func failureIsNotStoredOnDisk() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        let fetcher = ScriptedFetcher([.failed(.notFound)])
        let (pipeline, _) = makePipeline(fetcher: fetcher, disk: disk)

        let outcome = await pipeline.image(for: sampleURL, identity: "content-1", targetPixel: 300)
        #expect(outcome.asFailure == .notFound)
        #expect(await disk.entry(for: "content-1", targetPixel: 300) == nil)
    }
}

// MARK: - 缓存账目

@Suite("缓存账目")
struct ImageCacheTests {

    @Test("同一张图写两次不重复计入")
    func repeatedInsertIsNotDoubleCounted() async {
        let cache = ImageCache(costLimit: 10_000_000, countLimit: 8)
        let image = makeDecodedImage(width: 100, height: 100)
        let key = ImageCacheKey(identity: "content-1", targetPixel: 300)

        await cache.insert(image, forKey: key)
        let afterFirst = await cache.totalCost
        #expect(afterFirst == image.byteCost)

        await cache.insert(image, forKey: key)
        let afterSecond = await cache.totalCost
        #expect(afterSecond == image.byteCost)

        let other = makeDecodedImage(width: 100, height: 100)
        await cache.insert(other, forKey: ImageCacheKey(identity: "content-1", targetPixel: 600))
        let afterThird = await cache.totalCost
        #expect(afterThird == image.byteCost + other.byteCost)
    }

    @Test("超出条数上限时淘汰最久未用的那张")
    func evictsLeastRecentlyUsed() async {
        let image = makeDecodedImage(width: 100, height: 100)
        let cache = ImageCache(costLimit: image.byteCost * 3, countLimit: 2)
        let keys = (0..<3).map { ImageCacheKey(identity: "content-\($0)", targetPixel: 300) }

        await cache.insert(image, forKey: keys[0])
        await cache.insert(image, forKey: keys[1])
        // 碰一下第一个，让它变成「最近用过」。
        _ = await cache.image(forKey: keys[0])
        await cache.insert(image, forKey: keys[2])

        let count = await cache.count
        #expect(count == 2)
        let evicted = await cache.image(forKey: keys[1])
        #expect(evicted == nil)
        let kept = await cache.image(forKey: keys[0])
        #expect(kept != nil)
    }

    @Test("清空后账目归零")
    func removeAllResetsAccounting() async {
        let cache = ImageCache(costLimit: 10_000_000, countLimit: 8)
        await cache.insert(makeDecodedImage(width: 100, height: 100), forKey: ImageCacheKey(identity: "content-1", targetPixel: 300))
        await cache.removeAll()
        let total = await cache.totalCost
        let count = await cache.count
        #expect(total == 0)
        #expect(count == 0)
    }

    @Test("预算只声明总量：能放几张由图多大决定，不由张数决定")
    func budgetIsDeclaredInBytes() {
        // 90MB 是明说的数，不再由「单图成本 × 张数」反推。
        // 那个公式的前提（一张 10–14MB）和解码实际出的尺寸（长边约 1160px，一张约 4MB）
        // 差了两倍多，算出来的上限永远碰不到，也就永远验证不了。
        #expect(ImageCacheBudget.standard.costLimit == 90 * 1024 * 1024)
        #expect(ImageCacheBudget.standard.countLimit == 64)
        // 显式给值不再被夹：写 200MB 就是 200MB，不存在「写了却不生效」。
        #expect(ImageCacheBudget(costLimit: 200 * 1024 * 1024).costLimit == 200 * 1024 * 1024)
        // 可见 1 + 前方预取 3，再留 1 条余量给回滑时补取。
        #expect(ImageFetchBudget.maxConcurrentDecodes == 5)
    }
}

// MARK: - 预取范围

@Suite("预取范围")
struct PrefetchPolicyTests {

    private func candidates(_ items: [String]) -> [PreviewCandidate] {
        CandidateBatch.build(rawItems: items)
    }

    private let imageItems = (0..<5).map { "https://example.com/\($0).jpg" }

    @Test("只往前取三张，不往后取——后方已经加载过了")
    func prefetchesForwardOnly() {
        let policy = PrefetchPolicy.standard
        let list = candidates(imageItems)
        // 预取只补「还没下过的」，左边那几张的字节早在缓存里。
        // 再取一次等于把一条连接从真正缺图的前方抢走。
        #expect(policy.prefetchIndices(focus: 0, candidates: list) == [1, 2, 3])
        // 2：前方 3、4，再往后越界。
        #expect(policy.prefetchIndices(focus: 2, candidates: list) == [3, 4])
        // 4 是最后一张：前面没有了。
        #expect(policy.prefetchIndices(focus: 4, candidates: list).isEmpty)
    }

    @Test("区间放大后仍按由近到远排，同一距离内先后方再前方")
    func radiusOrdersByDistance() {
        // 上限松开，否则默认的并发上限会先把结果截断，测不到排序。
        let policy = PrefetchPolicy(ahead: 2, behind: 2, maxConcurrent: 6)
        let list = candidates(imageItems)
        #expect(policy.prefetchIndices(focus: 2, candidates: list) == [1, 3, 0, 4])
    }

    @Test("已知非图片的候选不进预取范围（U6）")
    func knownNonImagesAreSkipped() {
        let policy = PrefetchPolicy(ahead: 2, behind: 2, maxConcurrent: 6)
        let list = candidates(imageItems)
        #expect(policy.prefetchIndices(focus: 2, candidates: list, knownNonImage: [1]) == [3, 0, 4])
    }

    @Test("文本候选从不预取")
    func textCandidatesNeverPrefetched() {
        let policy = PrefetchPolicy(ahead: 2, behind: 2)
        let list = candidates(["https://example.com/0.jpg", "这一项是文本", "https://example.com/2.jpg"])
        #expect(policy.prefetchIndices(focus: 0, candidates: list) == [2])
    }

    @Test("并发上限压得住范围")
    func maxConcurrentCapsResult() {
        let policy = PrefetchPolicy(ahead: 3, behind: 3, maxConcurrent: 2)
        let list = candidates((0..<8).map { "https://example.com/\($0).jpg" })
        #expect(policy.prefetchIndices(focus: 4, candidates: list).count == 2)
    }

    @Test("空列表与越界焦点都不崩")
    func degenerateInputs() {
        let policy = PrefetchPolicy.standard
        #expect(policy.prefetchIndices(focus: 0, candidates: []).isEmpty)
        let list = candidates(imageItems)
        // 越界焦点夹到两端，然后按同一个窗口算。夹到最后一张时前方已经没有了。
        #expect(policy.prefetchIndices(focus: 99, candidates: list).isEmpty)
        #expect(policy.prefetchIndices(focus: -5, candidates: list) == [1, 2, 3])
    }
}
