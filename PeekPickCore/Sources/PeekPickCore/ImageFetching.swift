import CoreGraphics
import Foundation

/// 一次取图的结局。四态：出图、非图片载荷、被取消、失败。
///
/// 取消不是失败——它必须是独立结果，且从不出现在界面上（U5）。
public enum ImageFetchOutcome: Sendable {
    case image(DecodedImage)
    case nonImage(payload: Data, mime: String)
    case cancelled
    case failed(ImageFetchFailure)

    public var asImage: DecodedImage? {
        if case .image(let image) = self { return image }
        return nil
    }

    public var asNonImage: (payload: Data, mime: String)? {
        if case .nonImage(let payload, let mime) = self { return (payload, mime) }
        return nil
    }

    public var asFailure: ImageFetchFailure? {
        if case .failed(let failure) = self { return failure }
        return nil
    }

    public var isCancelled: Bool {
        if case .cancelled = self { return true }
        return false
    }

    public var isRetryable: Bool {
        asFailure?.isRetryable ?? false
    }
}

/// 降采样后的图。`byteCost` 是它在内存里的真实占用，缓存按它记账——
/// 不能用「边长 × 4」推，量纲会差出三个数量级（KTD10）。
public struct DecodedImage: @unchecked Sendable {
    public let cgImage: CGImage
    public let pixelWidth: Int
    public let pixelHeight: Int

    public init(cgImage: CGImage) {
        self.cgImage = cgImage
        self.pixelWidth = cgImage.width
        self.pixelHeight = cgImage.height
    }

    /// 实测字节数。`bytesPerRow` 带按行对齐的填充，所以它不等于 `width × 4`。
    public var byteCost: Int {
        cgImage.bytesPerRow * cgImage.height
    }

    public var pixelSize: CGSize {
        CGSize(width: pixelWidth, height: pixelHeight)
    }
}

public enum ImageFetchFailure: Sendable, Equatable {
    case invalidURL
    case blockedByPolicy(URLSafetyPolicy.Rejection)
    /// 明确不存在。
    case notFound
    /// 其余非 2xx。
    case httpStatus(Int)
    case payloadTooLarge(limit: Int)
    /// 传输层问题：离线、超时、中断、5xx、429。这几类才值得重试。
    case transport(TransportFailure)
    /// 明文 http 被系统的传输安全策略拒了。它不是网络问题，重试多少次都一样，
    /// 所以单列一条——混进 `transport` 会被无谓地重试三次，文案也会变成误导人的「连接中断」。
    case insecureConnectionBlocked
    case decodeFailed

    public enum TransportFailure: Sendable, Equatable {
        case offline
        case timedOut
        case interrupted
        case serverUnavailable
        case rateLimited
    }

    public var isRetryable: Bool {
        switch self {
        case .transport, .httpStatus(429), .httpStatus(500...599):
            return true
        case .invalidURL, .blockedByPolicy, .notFound, .httpStatus, .payloadTooLarge,
             .insecureConnectionBlocked, .decodeFailed:
            return false
        }
    }

    /// 面向用户的短句，不是裸状态码（U5）。
    public var shortDescription: String {
        switch self {
        case .invalidURL: "地址无效"
        case .blockedByPolicy: "地址不被允许"
        case .notFound: "内容不存在"
        case .httpStatus(let code): "服务器返回 \(code)"
        case .payloadTooLarge: "内容太大"
        case .transport(.offline): "网络不可用"
        case .transport(.timedOut): "请求超时"
        case .transport(.interrupted): "连接中断"
        case .transport(.serverUnavailable): "服务器暂不可用"
        case .transport(.rateLimited): "请求太频繁"
        case .insecureConnectionBlocked: "只能用 HTTPS 地址"
        case .decodeFailed: "无法解析"
        }
    }
}

/// 取一张图。协议放在核心（纯值类型），实现留在 App。
public protocol ImageFetching: Sendable {
    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome
}

extension ImageFetchFailure {

    /// 把 `URLError` 的码翻成失败分类。
    ///
    /// 翻译逻辑放在核心而不是 App 的接线里，是因为它是纯判断、每一项都能被断言；
    /// 留在 `URLSession` 旁边就只剩「上线后才发现 -1005 被当成可重试」这种发现方式。
    public init(urlErrorCode code: Int) {
        switch code {
        case NSURLErrorNotConnectedToInternet,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
            self = .transport(.offline)
        case NSURLErrorTimedOut:
            self = .transport(.timedOut)
        case NSURLErrorAppTransportSecurityRequiresSecureConnection,
             NSURLErrorSecureConnectionFailed:
            // 重试不会让它变好：要么换 https，要么这条候选就只能落失败。
            self = .insecureConnectionBlocked
        case NSURLErrorCancelled:
            self = .transport(.interrupted)
        default:
            self = .transport(.interrupted)
        }
    }
}

// MARK: - 预算

/// 取图的硬数字都收在这一个地方，避免图片分支与非图片分支各有一套口径。
public enum ImageFetchBudget {

    /// 一张图的响应体上限。
    ///
    /// 16MB 那版是按「手机拍的照片几 MB」估的，而 Shortcuts 里传进来的常常是原图导出：
    /// 一张 45MP 的 JPEG 就有 30–50MB，一张 PNG 截图能到 20MB 以上。那些全部落成
    /// 「内容太大」，而它们恰恰是最需要看清的那些。上限按**磁盘**给，不按内存给——
    /// 响应体是流式落盘的（见 `BoundedDownloader`），128MB 只占磁盘，读的时候是映射。
    public static let maxImageBytes = 128 * 1024 * 1024

    /// 非图片载荷的上限，比图片小一个数量级。
    ///
    /// 非图片要整包落盘再交给 QuickLook 出缩略图（U6），而它只是一张缩略图的原料：
    /// 一个 100MB 的视频下完，屏幕上得到的仍是 1000px 的一帧。这类候选不参与预取，
    /// 只有真的滑到它时才下载，所以这个值管的是「单次的耐心」，不是「批次的流量」。
    public static let maxPayloadBytes = 24 * 1024 * 1024

    /// 同时在飞的解码数（KTD10）。可见 1 + 前方预取 3 + 后方 1。
    public static let maxConcurrentDecodes = 5

    public static let requestTimeout: TimeInterval = 30
    /// 整包的总时限。大图在蜂窝网络下本来就要几十秒，30 秒那版会把它们一概判成超时，
    /// 而超时是**可重试**的，于是同一张 40MB 的图会被重下四遍。给到 3 分钟。
    public static let resourceTimeout: TimeInterval = 180
    public static let maxRedirects = 5

    /// 这一个候选的字节上限。没有 `Content-Type` 的按图片算——那是更宽的那一侧。
    public static func byteCap(forMIME mime: String?) -> Int {
        guard let mime, !mime.isEmpty else { return maxImageBytes }
        return mime.lowercased().hasPrefix("image/") ? maxImageBytes : maxPayloadBytes
    }

    /// 声明的 `Content-Length` 是否仍在预算内。App 侧据此在读字节之前就放弃。
    public static func allows(declaredLength: Int64, mime: String?) -> Bool {
        declaredLength <= Int64(byteCap(forMIME: mime))
    }

    /// 已经读到的字节数是否仍在预算内。分块读取时每一块都要过这一关。
    public static func allows(receivedBytes: Int, mime: String?) -> Bool {
        receivedBytes <= byteCap(forMIME: mime)
    }
}

// MARK: - 重试

/// 重试策略。时钟由外部注入，所以退避可以在测试里瞬间走完，不必真等 6 秒。
public struct RetryPolicy: Sendable {

    /// 三次重试，约 0.6 / 1.8 / 4 秒。首次请求失败之后才开始算，所以最多四次请求。
    public let delays: [Duration]

    public init(delays: [Duration] = [.milliseconds(600), .milliseconds(1800), .milliseconds(4000)]) {
        self.delays = delays
    }

    public static let standard = RetryPolicy()

    /// 最多允许的请求次数：首次一次，加上每个退避一次。
    public var maxAttempts: Int { delays.count + 1 }

    /// `completedAttempts` 是「已经白跑了几次」，从 1 开始。
    public func shouldRetry(after failure: ImageFetchFailure, completedAttempts: Int) -> Bool {
        failure.isRetryable && completedAttempts < maxAttempts
    }

    /// 第 `attempt` 次失败之后该等多久。`attempt` 从 1 开始。
    public func delay(afterAttempt attempt: Int) -> Duration? {
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }
}

/// 可注入的时钟。生产用真实的 `Task.sleep`，测试用记录型实现。
public protocol BackoffClock: Sendable {
    func sleep(for duration: Duration) async
}

public struct LiveBackoffClock: BackoffClock {
    public init() {}
    public func sleep(for duration: Duration) async {
        try? await Task.sleep(for: duration)
    }
}

// MARK: - 缓存

/// 缓存键。身份只来自调用方给的缓存标识，下载地址不参与。
///
/// URL 当身份等于让缓存永不命中：签名地址每次唤醒都换一批 token，而内容其实一样。
/// 目标像素是键的一部分——同一份内容在 375 与 1024 下是两份不同大小的缓存。
public struct ImageCacheKey: Hashable, Sendable {
    public let identity: String
    public let targetPixel: Int

    public init(identity: String, targetPixel: Int) {
        self.identity = identity
        self.targetPixel = targetPixel
    }
}

/// 缓存预算。抄公式不抄数值（KTD10）：单图成本取实测字节数，
/// 上限 = 单图成本 ×（留在窗口里的张数），夹在 48MB 与 96MB 之间。
///
/// 「留在窗口里的张数」= 焦点 1 + 后方 5 + 前方 3 = 9。窗口由 `ImageLoader.trim` 定义，
/// 缓存必须装得下整个窗口——装不下的话，刚预取好的下一张会在写入时被自己挤掉，
/// 滑过去仍然要重新请求，预取等于没做。
public struct ImageCacheBudget: Sendable {
    public let costLimit: Int
    public let countLimit: Int

    /// 90MB，按位图实测字节（`bytesPerRow × height`）记账。
    ///
    /// 以前这里是「单图成本 × 张数」再夹进 48–96MB。公式本身没错，错在成本那个乘数：
    /// 按 10MB/张 估，而实际解码只到屏幕分辨率（长边约 1160px），一张 3:4 竖图约 4MB。
    /// 于是算出来的上限是真实用量的两倍多，永远碰不到——一个永远不会触发、也就永远
    /// 验证不了的边界，等于没写。
    ///
    /// 现在只声明总量。能放几张由图自己多大决定，不由「窗口里有几张」决定。
    public static let standardBytes = 90 * 1024 * 1024

    /// `countLimit` 是兜底不是主控：一堆 20KB 的小图加起来还没一张竖图大，
    /// 但条目数会无限涨。64 条盖得住任何一次连续滑动。
    public init(costLimit: Int = standardBytes, countLimit: Int = 64) {
        self.costLimit = max(costLimit, 1)
        self.countLimit = max(countLimit, 1)
    }

    public static let standard = ImageCacheBudget()
}

/// 按实测字节记账的图缓存。
///
/// 不用 `NSCache`：它的淘汰时机与成本计算都在系统手里，账目既测不了也不单调。
/// 这里的契约是可断言的——同一个键重复写入不重复计入，超限时淘汰最久未用的那张。
public actor ImageCache {

    private struct Entry {
        var image: DecodedImage
        var lastUsed: UInt64
    }

    private var entries: [ImageCacheKey: Entry] = [:]
    private var tick: UInt64 = 0

    public let costLimit: Int
    public let countLimit: Int
    public private(set) var totalCost: Int = 0

    public init(costLimit: Int, countLimit: Int) {
        self.costLimit = max(costLimit, 1)
        self.countLimit = max(countLimit, 1)
    }

    public init(budget: ImageCacheBudget) {
        self.init(costLimit: budget.costLimit, countLimit: budget.countLimit)
    }

    public var count: Int { entries.count }

    public func image(forKey key: ImageCacheKey) -> DecodedImage? {
        guard var entry = entries[key] else { return nil }
        tick &+= 1
        entry.lastUsed = tick
        entries[key] = entry
        return entry.image
    }

    /// 写入。同一个键再写一次只更新内容与使用时刻，成本不重复计入。
    public func insert(_ image: DecodedImage, forKey key: ImageCacheKey) {
        tick &+= 1
        if let existing = entries[key] {
            totalCost -= existing.image.byteCost
        }
        entries[key] = Entry(image: image, lastUsed: tick)
        totalCost += image.byteCost
        evictOverflow(protecting: key)
    }

    public func removeAll() {
        entries.removeAll()
        totalCost = 0
    }

    /// 刚写入的那张无论如何留着——否则一张图就超限时会把刚下完的东西立刻扔掉，
    /// 滚动一回又要重下一遍。
    private func evictOverflow(protecting protected: ImageCacheKey) {
        while (totalCost > costLimit || entries.count > countLimit), entries.count > 1 {
            let victim = entries
                .filter { $0.key != protected }
                .min { $0.value.lastUsed < $1.value.lastUsed }?
                .key
            guard let victim else { break }
            totalCost -= entries[victim]?.image.byteCost ?? 0
            entries[victim] = nil
        }
    }
}

// MARK: - 管线

/// 取图管线的唯一入口：缓存命中、去重、重试、取消顺序都在这里。
///
/// 顺序是被要求写死的（U5）：**结果先写缓存，再检查取消**。离屏时才下完的图不该白白浪费，
/// 而「取消」只影响要不要把它交给调用方，不影响它值不值得留下。
public actor ImagePipeline {

    private struct Slot {
        let task: Task<ImageFetchOutcome, Never>
        /// 这一个 slot 的身份。后来者顶替时新建一个，于是「只清自己那一个」的两处守卫
        /// 有了真正可比的凭据。
        ///
        /// 这里原本是一个 `generations` 计数器，但它和 `inFlight` 永远成对写入、成对清除，
        /// 所以建 slot 时读到的必然是 0，值恒为 1——两处守卫退化成「表里还有没有这个键」，
        /// 而它们注释里承诺的「别误伤后来者」从未生效。
        let token: UUID
    }

    private let fetcher: any ImageFetching
    private let cache: ImageCache
    private let disk: DiskImageCache?
    private let policy: RetryPolicy
    private let clock: any BackoffClock
    private let urlPolicy: URLSafetyPolicy

    private var inFlight: [ImageCacheKey: Slot] = [:]
    /// 每个键当前的等待方。最后一个走了才真的掐传输——同一张图有两处要时，
    /// 一处划走不该把另一处正在看的下载也停掉。
    private var waiters: [ImageCacheKey: Set<UUID>] = [:]
    /// 每次清缓存自增。在飞的那一次若跨过了清空点，它的结果不该再插回缓存——
    /// 否则「会话切换时清空」这个硬边界会被一个迟到的响应重新凿穿。
    private var epoch: UInt64 = 0
    /// 后台编码与落盘任务，确保在飞写入不阻塞返回路径、不丢结果且可追踪。
    private var pendingWrites: [UUID: Task<Void, Never>] = [:]

    public init(
        fetcher: any ImageFetching,
        cache: ImageCache,
        policy: RetryPolicy = .standard,
        clock: any BackoffClock = LiveBackoffClock(),
        urlPolicy: URLSafetyPolicy = .default,
        disk: DiskImageCache? = nil
    ) {
        self.fetcher = fetcher
        self.cache = cache
        self.disk = disk
        self.policy = policy
        self.clock = clock
        self.urlPolicy = urlPolicy
    }

    /// 只在缓存里找，不发请求。用来判断「重新可见时是否已经有图」。
    public func cachedImage(for identity: String, targetPixel: Int) async -> DecodedImage? {
        await cache.image(forKey: ImageCacheKey(identity: identity, targetPixel: targetPixel))
    }

    /// 取一张图。`identity` 是缓存身份，`url` 只是这一次的下载地址：
    /// 同一个身份换了地址只取一次，同一个地址换了两份内容各取一次。
    public func image(for url: URL, identity: String, targetPixel: Int) async -> ImageFetchOutcome {
        let key = ImageCacheKey(identity: identity, targetPixel: max(targetPixel, 1))
        let startEpoch = epoch

        // 纵深防御：候选 URL 来自调用方，进管线之前再判一次，不依赖上游分类没出错。
        let verdict = urlPolicy.validate(url)
        guard verdict.isAllowed else {
            if case .rejected(let rejection) = verdict { return .failed(.blockedByPolicy(rejection)) }
            return .failed(.invalidURL)
        }

        if let cached = await cache.image(forKey: key) {
            return .image(cached)
        }

        // 磁盘层：命中就不联网，也不改动它的位置——重写会把它排到队尾，等于白送一次宽限。
        if let disk, let entry = await disk.entry(for: key.identity, targetPixel: key.targetPixel) {
            switch entry.kind {
            case .image:
                if let decoded = ImageDownsampler.downsample(data: entry.bytes, maxPixel: key.targetPixel) {
                    // 读盘是异步的，回来时可能已经换过一轮：写回内存要和网络结果走同一条守卫。
                    if epoch == startEpoch {
                        await cache.insert(decoded, forKey: key)
                    }
                    return .image(decoded)
                }
                // 结构完整但解不出来：当作没命中继续往下走。下一个成功的结果会覆盖这条，
                // 所以不必在这里专门删它——反正它已经不可能再被当成图交出去。
            case .payload:
                return .nonImage(payload: entry.bytes, mime: entry.mime)
            }
        }

        let slot: Slot
        if let existing = inFlight[key] {
            slot = existing
        } else {
            let task = Task<ImageFetchOutcome, Never> { [fetcher, policy, clock] in
                await Self.fetchWithRetry(
                    url: url,
                    targetPixel: key.targetPixel,
                    fetcher: fetcher,
                    policy: policy,
                    clock: clock
                )
            }
            slot = Slot(task: task, token: UUID())
            inFlight[key] = slot
        }

        let outcome = await waitFor(slot: slot, key: key)

        // 只清掉自己那一个 slot，别把后来者新建的请求从表里抹掉（两处并发时后收尾的那一方会撞上）。
        if inFlight[key]?.token == slot.token {
            inFlight[key] = nil
        }

        if let image = outcome.asImage, epoch == startEpoch {
            await cache.insert(image, forKey: key)
        }

        // 落盘：结果已经产生，哪怕这一刻已经换轮、已经没人再等，也留下——下一次唤醒正好用上。
        // 编码与原子写放到独立后台任务中执行，不阻塞图片返回路径；不看 `epoch`（R7）。
        if let disk {
            enqueueStore(outcome, into: disk, for: key)
        }

        // 先落缓存，再看取消。
        if Task.isCancelled { return .cancelled }
        return outcome
    }

    /// 从 `nonisolated` 上下文启动低优先级写盘任务，避免阻塞 `ImagePipeline` actor 与返回路径，
    /// 同时不继承调用方的取消信号，确保已下载的图不会丢结果。
    private func enqueueStore(
        _ outcome: ImageFetchOutcome,
        into disk: DiskImageCache,
        for key: ImageCacheKey
    ) {
        switch outcome {
        case .image, .nonImage:
            break
        case .cancelled, .failed:
            return
        }
        let writeID = UUID()
        let task = Self.spawnStoreTask(outcome, into: disk, for: key) { [weak self] in
            await self?.finishWrite(id: writeID)
        }
        pendingWrites[writeID] = task
    }

    private func finishWrite(id: UUID) {
        pendingWrites[id] = nil
    }

    /// 等待所有后台写盘任务完成，供测试验证落盘结果。
    public func flushPendingWrites() async {
        let tasks = Array(pendingWrites.values)
        for task in tasks {
            await task.value
        }
    }

    private nonisolated static func spawnStoreTask(
        _ outcome: ImageFetchOutcome,
        into disk: DiskImageCache,
        for key: ImageCacheKey,
        onComplete: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task(priority: .utility) {
            await store(outcome, into: disk, for: key)
            await onComplete()
        }
    }

    /// 把一次结局变成磁盘上的一条。图片先编码（编不出来就按未落盘处理），载荷原样写。
    private nonisolated static func store(
        _ outcome: ImageFetchOutcome,
        into disk: DiskImageCache,
        for key: ImageCacheKey
    ) async {
        switch outcome {
        case .image(let image):
            guard let encoded = ImageEncoder.encode(image) else { return }
            await disk.put(
                DiskCacheEntry(
                    bytes: encoded.bytes,
                    kind: .image,
                    mime: encoded.mime,
                    targetPixel: key.targetPixel
                ),
                for: key.identity
            )
        case .nonImage(let payload, let mime):
            await disk.put(
                DiskCacheEntry(
                    bytes: payload,
                    kind: .payload,
                    mime: mime,
                    targetPixel: key.targetPixel
                ),
                for: key.identity
            )
        case .cancelled, .failed:
            // 失败与取消不产生条目：负缓存会让一次偶发的断网留住几十秒。
            break
        }
    }

    /// 会话切换时的硬边界（KTD10）：缓存上限是软的，「这一轮的图不带进下一轮」是硬的。
    /// 先自增代际把在飞结果的写回权拿掉，再清表与缓存。
    public func clearCache() async {
        epoch &+= 1
        for slot in inFlight.values { slot.task.cancel() }
        inFlight.removeAll()
        waiters.removeAll()
        await cache.removeAll()
    }

    /// 等这一张的下载结果，同时登记/撤销等待方。
    ///
    /// 撤销是这里唯一能真正停掉传输的地方：`slot.task` 是非结构化任务，调用方被取消
    /// 并不会传下去，所以划走的那些卡会把整包字节一直下完——而连接数只有
    /// `maxConcurrentDecodes` 条，新进入视野的那张就排在它们后面，表现为几十秒的骨架屏。
    private func waitFor(slot: Slot, key: ImageCacheKey) async -> ImageFetchOutcome {
        let token = UUID()
        // 先取出来：`onCancel` 是 `@Sendable`，捕获一个值比捕获整个 slot 更干净。
        let slotToken = slot.token
        waiters[key, default: []].insert(token)

        let outcome = await withTaskCancellationHandler {
            await slot.task.value
        } onCancel: {
            // onCancel 既不是 async 也碰不到 actor 状态，只能甩回队列里撤销登记。
            Task { await self.releaseWaiter(token, key: key, slotToken: slotToken) }
        }
        // 正常路径也撤销一次；与上面那次重复调用是幂等的（同一个 token 从集合里删两次）。
        releaseWaiter(token, key: key, slotToken: slotToken)
        return outcome
    }

    /// 最后一个等待方离开时把在飞的传输掐掉。
    private func releaseWaiter(_ token: UUID, key: ImageCacheKey, slotToken: UUID) {
        guard var tokens = waiters[key], tokens.remove(token) != nil else { return }
        if tokens.isEmpty {
            waiters[key] = nil
            // 只掐自己那一个 slot：中途有新请求顶替时，取消不该误伤后来者。
            if inFlight[key]?.token == slotToken {
                inFlight[key]?.task.cancel()
                inFlight[key] = nil
            }
        } else {
            waiters[key] = tokens
        }
    }

    public var inFlightCount: Int { inFlight.count }

    /// 当前登记的等待方数量。与 `inFlightCount` 一样服务于诊断与测试。
    var waiterCount: Int { waiters.values.reduce(0) { $0 + $1.count } }

    private static func fetchWithRetry(
        url: URL,
        targetPixel: Int,
        fetcher: any ImageFetching,
        policy: RetryPolicy,
        clock: any BackoffClock
    ) async -> ImageFetchOutcome {
        var attempt = 1
        while true {
            let outcome = await fetcher.fetch(url, targetPixel: targetPixel)
            guard case .failed(let failure) = outcome,
                  policy.shouldRetry(after: failure, completedAttempts: attempt),
                  let delay = policy.delay(afterAttempt: attempt)
            else { return outcome }
            attempt += 1
            // 重试期间保持骨架，而不是闪一下错误再自动恢复：这里不派发任何中间态。
            await clock.sleep(for: delay)
            if Task.isCancelled { return .cancelled }
        }
    }
}

// MARK: - 预取

/// 预取范围。
///
/// 三条限制都在这里：
/// 1. **前方 3 张、后方 1 张**。以前是「两侧各一张」，那等于只有一张真预取——用户看到的是
///    「滑到才加载」，因为下一张的请求要等这一张停稳才发得出去；连滑两下就必然看到骨架。
///    前方三张的意义不是「同时看三张」，而是**一次停稳能覆盖后面两三次滑动**。
/// 2. 后方只留 1：已经加载过的邻位由 `ImageLoader.trim` 的窗口（后方 5）兜着，
///    它们是从缓存里拿，不需要提前发请求。
/// 3. **已知是「非图片」的候选不预取**——它们要整包落盘才能出缩略图（U6），
///    十几条视频的批次在蜂窝网络下会先吃掉几百 MB 才轮到第一张。
public struct PrefetchPolicy: Sendable {

    /// 焦点之后几张。
    public let ahead: Int
    /// 焦点之前几张。
    public let behind: Int
    public let maxConcurrent: Int

    /// `behind` 默认 0：**后方本来就已经加载过了**。预取的意义是把「还没下过的」提前下，
    /// 而左边那几张的字节早在缓存里，再取一次只是把一条连接从真正缺图的那几张手里抢走。
    /// 回滑不重新请求靠的是缓存保留（见 `ImageLoader.trim`），不是靠预取。
    public init(
        ahead: Int = 3,
        behind: Int = 0,
        maxConcurrent: Int = ImageFetchBudget.maxConcurrentDecodes
    ) {
        self.ahead = max(ahead, 0)
        self.behind = max(behind, 0)
        self.maxConcurrent = max(maxConcurrent, 1)
    }

    public static let standard = PrefetchPolicy()

    /// 该预取哪几张（0-based，按距离由近到远；同一距离内先后方再前方）。
    /// 文本候选与 `knownNonImage` 里的候选都会被剔掉。
    public func prefetchIndices(
        focus: Int,
        candidates: [PreviewCandidate],
        knownNonImage: Set<Int> = []
    ) -> [Int] {
        guard !candidates.isEmpty, ahead > 0 || behind > 0 else { return [] }
        let clampedFocus = min(max(focus, 0), candidates.count - 1)
        var result: [Int] = []
        let reach = max(ahead, behind)
        for distance in 1...reach {
            var ring: [Int] = []
            if distance <= behind { ring.append(clampedFocus - distance) }
            if distance <= ahead { ring.append(clampedFocus + distance) }
            for index in ring {
                guard candidates.indices.contains(index) else { continue }
                guard !knownNonImage.contains(index) else { continue }
                guard candidates[index].remoteURL != nil else { continue }
                result.append(index)
                if result.count >= maxConcurrent { return result }
            }
        }
        return result
    }
}
