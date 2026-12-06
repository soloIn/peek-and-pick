import Combine
import CoreGraphics
import Foundation
import os
import PeekPickCore

// MARK: - 传输层

/// 取消句柄。`cancel()` 可能在任何线程上来，`install()` 也可能晚于它，
/// 所以「已取消」这个事实要和 task 引用一起放在锁后面：先取消后安装也能生效。
private final class CancellationBox: @unchecked Sendable {

    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func install(_ task: URLSessionTask) {
        lock.lock()
        self.task = task
        lock.unlock()
        if isCancelled { task.cancel() }
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

/// 一次在飞请求的状态。
///
/// 约束：`continuation` 与 `isSettled` 有锁；其余字段只在 delegate 队列上读写
/// （URLSession 的 delegate 队列是串行的，所以缓冲区的追加天然互斥）。
private final class PendingFetch: @unchecked Sendable {

    let originalURL: URL
    let box: CancellationBox

    // 只在 delegate 队列上读写
    var currentURL: URL
    var buffer = Data()
    var statusCode = 0
    var mime: String?
    var redirectCount = 0

    private let lock = NSLock()
    private var continuation: CheckedContinuation<BoundedResponse, Never>?
    private var isSettled = false

    init(
        originalURL: URL,
        box: CancellationBox,
        continuation: CheckedContinuation<BoundedResponse, Never>
    ) {
        self.originalURL = originalURL
        self.box = box
        self.currentURL = originalURL
        self.continuation = continuation
    }

    /// 恰好恢复一次。取消与「超上限」都会试着收口，重复调用是常态而不是意外。
    func settle(_ response: BoundedResponse) {
        lock.lock()
        guard !isSettled else {
            lock.unlock()
            return
        }
        isSettled = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: response)
    }
}

/// 一次下载的结局。
enum BoundedResponse: Sendable {
    case body(statusCode: Int, mime: String?, data: Data)
    case rejected(ImageFetchFailure)
    case cancelled
}

/// 把一次请求收成「有上限的一段字节」。
///
/// 这里放三件在 `URLSession.data(for:)` 里做不到的事：
/// 1. **响应体上限**在流式读取时生效，超了就地掐断，不会先把 200MB 读进内存再发现太大；
/// 2. **重定向逐跳校验**——不校验的话，一个 `https://` 输入可以 302 到 `http://127.0.0.1`；
/// 3. **取消**与「超上限」都收口成明确结局，不会挂住等待方。
private final class BoundedDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    private let policy: URLSafetyPolicy
    private let lock = NSLock()
    private var pendings: [Int: PendingFetch] = [:]

    init(policy: URLSafetyPolicy) {
        self.policy = policy
    }

    func bytes(for request: URLRequest, originalURL: URL, using session: URLSession) async -> BoundedResponse {
        if Task.isCancelled { return .cancelled }
        // 箱子建在两个闭包之外：`onCancel` 拿不到 continuation 里的局部变量，
        // 而取消必须只落在**这一个**请求上——共用一个「取消全部」会把同屏其它图一起掐死。
        let box = CancellationBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let pending = PendingFetch(originalURL: originalURL, box: box, continuation: continuation)
                let task = session.dataTask(with: request)
                lock.lock()
                pendings[task.taskIdentifier] = pending
                lock.unlock()
                pending.box.install(task)
                task.resume()
                // 取消抢在 install 之前发生：此时不会再有回调来收口，自己收。
                if pending.box.isCancelled {
                    task.cancel()
                    pending.settle(.cancelled)
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func pending(for task: URLSessionTask) -> PendingFetch? {
        lock.lock()
        defer { lock.unlock() }
        return pendings[task.taskIdentifier]
    }

    private func removePending(for task: URLSessionTask) {
        lock.lock()
        pendings[task.taskIdentifier] = nil
        lock.unlock()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let pending = pending(for: dataTask) else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            pending.settle(.rejected(.transport(.interrupted)))
            completionHandler(.cancel)
            return
        }
        pending.statusCode = http.statusCode
        pending.mime = http.mimeType

        // 声明的长度就超了，连一个字节都不必读。
        let declared = http.expectedContentLength
        if declared > 0, !ImageFetchBudget.allows(declaredLength: declared) {
            pending.settle(.rejected(.payloadTooLarge(limit: ImageFetchBudget.maxResponseBytes)))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let pending = pending(for: dataTask) else { return }
        pending.buffer.append(data)
        // 声明的长度可能缺失或撒谎，所以每读一块都要自己数。
        guard ImageFetchBudget.allows(receivedBytes: pending.buffer.count) else {
            pending.settle(.rejected(.payloadTooLarge(limit: ImageFetchBudget.maxResponseBytes)))
            dataTask.cancel()
            return
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let pending = pending(for: task) else {
            completionHandler(nil)
            return
        }
        guard let target = request.url else {
            pending.settle(.rejected(.invalidURL))
            completionHandler(nil)
            return
        }
        pending.redirectCount += 1
        guard pending.redirectCount <= ImageFetchBudget.maxRedirects else {
            pending.settle(.rejected(.httpStatus(response.statusCode)))
            completionHandler(nil)
            return
        }
        let verdict = policy.validateRedirect(from: pending.currentURL, to: target)
        guard verdict.isAllowed else {
            if case .rejected(let rejection) = verdict {
                pending.settle(.rejected(.blockedByPolicy(rejection)))
            } else {
                pending.settle(.rejected(.invalidURL))
            }
            completionHandler(nil)
            return
        }
        pending.currentURL = target
        // 换了一站，响应体重来——不重置就会把上一跳的字节和这一跳的拼在一起。
        pending.buffer.removeAll(keepingCapacity: true)
        pending.statusCode = 0
        pending.mime = nil
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let pending = pending(for: task) else { return }
        defer { removePending(for: task) }

        if let error {
            if pending.box.isCancelled {
                pending.settle(.cancelled)
            } else {
                pending.settle(.rejected(URLSessionImageFetcher.failure(from: error)))
            }
            return
        }
        if pending.box.isCancelled {
            pending.settle(.cancelled)
            return
        }
        pending.settle(
            .body(statusCode: pending.statusCode, mime: pending.mime, data: pending.buffer)
        )
    }
}

// MARK: - 取图实现

/// 核心只定义了「取一张图」这个窄口，这里给它一条真的网络通路。
///
/// 会话是专用的：只留内存缓存、禁磁盘、不带 cookie、连接数压在并发上限上。
/// 禁磁盘是因为跨会话不该拿到上一轮的同名图——签名 URL 过期后仍读旧图会很难查。
final class URLSessionImageFetcher: ImageFetching {

    private let downloader: BoundedDownloader
    private let session: URLSession

    init(policy: URLSafetyPolicy = .default) {
        let downloader = BoundedDownloader(policy: policy)
        self.downloader = downloader
        self.session = URLSession(
            configuration: Self.makeConfiguration(),
            delegate: downloader,
            delegateQueue: nil
        )
    }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        guard let request = Self.makeRequest(for: url) else { return .failed(.invalidURL) }
        let response = await downloader.bytes(for: request, originalURL: url, using: session)
        switch response {
        case .cancelled:
            return .cancelled
        case .rejected(let failure):
            return .failed(failure)
        case .body(let statusCode, let mime, let data):
            return Self.classify(statusCode: statusCode, mime: mime, data: data, targetPixel: targetPixel)
        }
    }

    // MARK: 接线细节

    private static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0, directory: nil)
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = ImageFetchBudget.requestTimeout
        configuration.timeoutIntervalForResource = ImageFetchBudget.resourceTimeout
        configuration.httpMaximumConnectionsPerHost = ImageFetchBudget.maxConcurrentDecodes
        // 不排队等网络回来：等出来的结果没人要，而用户已经在滑下一张了。
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .useProtocolCachePolicy
        return configuration
    }

    private static func makeRequest(for url: URL) -> URLRequest? {
        guard url.scheme != nil, url.host != nil else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        return request
    }

    /// App 层唯一决定「这张是图 / 非图载荷 / 哪种失败」的地方。
    ///
    /// 不设成 `private`：它是纯判断、每一项都能被断言，留在私有里就只剩
    /// 「上线后才发现 429 被归成了 httpStatus」这种发现方式。
    /// 核心的 `ImageFetchFailure.init(urlErrorCode:)` 出于同样的理由放在核心。
    static func classify(
        statusCode: Int,
        mime: String?,
        data: Data,
        targetPixel: Int
    ) -> ImageFetchOutcome {
        switch statusCode {
        case 404, 410:
            return .failed(.notFound)
        case 429:
            return .failed(.transport(.rateLimited))
        case 500...599:
            return .failed(.transport(.serverUnavailable))
        case 200...299:
            break
        case 0:
            // 一个响应都没拿到就结束了（连接被对端直接断掉）。
            return .failed(.transport(.interrupted))
        default:
            return .failed(.httpStatus(statusCode))
        }

        guard !data.isEmpty else { return .failed(.decodeFailed) }
        let mimeType = (mime ?? "").lowercased()
        if mimeType.isEmpty || mimeType.hasPrefix("image/") {
            // 有些服务器不给 Content-Type。给了 `image/*` 的一定是图，没给的按图试一次——
            // 解不出来才落失败，比直接判「不是图」更宽。
            if let image = ImageDownsampler.downsample(data: data, maxPixel: targetPixel) {
                return .image(image)
            }
            if !mimeType.isEmpty { return .failed(.decodeFailed) }
        }
        // 既不是图片：整包交给 U6 落盘出系统缩略图，这不算失败。
        return .nonImage(payload: data, mime: mimeType.isEmpty ? "application/octet-stream" : mimeType)
    }

    static func failure(from error: Error) -> ImageFetchFailure {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return .transport(.interrupted) }
        return ImageFetchFailure(urlErrorCode: nsError.code)
    }
}

// MARK: - 视图侧的加载器

/// 卡片流要的「这一张现在是什么状态」。
///
/// 骨架、图、非图片、失败四态与核心的结局一一对应，只多一个 `loading`：
/// 重试期间保持骨架，而不是闪一下错误再自己好了（U5）。
@MainActor
final class ImageLoader: ObservableObject {

    enum State: Equatable {
        case idle
        case loading
        case image(DecodedImage)
        /// 已经拿到非图片载荷与 MIME，交给 U6 出系统缩略图。
        case nonImage(mime: String)
        case failed(ImageFetchFailure)

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle), (.loading, .loading):
                return true
            case let (.image(a), .image(b)):
                return a.pixelWidth == b.pixelWidth
                    && a.pixelHeight == b.pixelHeight
                    && a.cgImage === b.cgImage
            case let (.nonImage(a), .nonImage(b)):
                return a == b
            case let (.failed(a), .failed(b)):
                return a == b
            default:
                return false
            }
        }
    }

    /// 每张卡片的加载状态，键是候选项在会话内的序号。
    @Published private(set) var states: [Int: State] = [:]

    /// 目标像素，由视图按实际显示尺寸算好传进来。核心不读屏幕尺寸。
    var targetPixel: Int = 1024

    private let pipeline: ImagePipeline
    private let prefetchPolicy: PrefetchPolicy
    private let thumbnails: (any ThumbnailGenerating)?
    private var generations: [Int: Int] = [:]
    private var tasks: [Int: Task<Void, Never>] = [:]
    /// 一旦确认不是图片就一直记着。缩略图出来后状态会变成 `.image`，
    /// 但这个事实不能跟着丢——否则它又会被排进预取，把整个视频再下一遍。
    private var nonImageIndices: Set<Int> = []

    init(
        fetcher: any ImageFetching = URLSessionImageFetcher(),
        budget: ImageCacheBudget = ImageCacheBudget(perImageByteCost: 14 * 1024 * 1024),
        prefetchPolicy: PrefetchPolicy = .standard,
        retryPolicy: RetryPolicy = .standard,
        thumbnails: (any ThumbnailGenerating)? = ThumbnailGenerator(provider: QLThumbnailProvider())
    ) {
        let cache = ImageCache(budget: budget)
        self.pipeline = ImagePipeline(fetcher: fetcher, cache: cache, policy: retryPolicy)
        self.prefetchPolicy = prefetchPolicy
        self.thumbnails = thumbnails
    }

    func state(for index: Int) -> State {
        states[index] ?? .idle
    }

    /// 已经确认不是图片的序号。预取要跳过它们（U6）。
    var knownNonImageIndices: Set<Int> { nonImageIndices }

    // MARK: 加载

    /// 卡片进入视野：确保它在取。已经出图的不重复取。
    ///
    /// 失败态**不**自动重取：滑回去就悄悄重试，会变成一个看不见的重试风暴；
    /// 重试只走 `retry(index:candidate:)` 这个显式入口。
    func load(index: Int, candidate: PreviewCandidate) {
        guard state(for: index) == .idle else { return }
        start(index: index, candidate: candidate, priority: .userInitiated)
    }

    /// 失败态上的重试：清掉旧结局重来一遍。
    func retry(index: Int, candidate: PreviewCandidate) {
        start(index: index, candidate: candidate, priority: .userInitiated)
    }

    /// 焦点变化时顺带把两侧也取上。
    func prefetch(around index: Int, candidates: [PreviewCandidate]) {
        let targets = prefetchPolicy.prefetchIndices(
            focus: index,
            candidates: candidates,
            knownNonImage: knownNonImageIndices
        )
        for target in targets where state(for: target) == .idle {
            start(index: target, candidate: candidates[target], priority: .utility)
        }
    }

    /// 离屏：不再等这一张。已经在飞的请求不会白费——结果照样进缓存（U5 的顺序要求）。
    ///
    /// 状态必须在这里就退回 `idle`：任务被取消之后不会再有 `apply` 来改状态，
    /// 只掐任务的话这张卡会永远停在骨架屏上，滑回来也再不会重取（`load` 只认 `idle`）。
    func cancel(index: Int) {
        guard tasks[index] != nil else { return }
        invalidate(index: index)
        if state(for: index) == .loading {
            states[index] = .idle
        }
    }

    /// 会话收口：状态与在飞任务全部作废。
    func reset() {
        for task in tasks.values { task.cancel() }
        tasks.removeAll()
        generations.removeAll()
        states.removeAll()
        nonImageIndices.removeAll()
        // KTD10 的硬边界：这一轮的位图不带进下一轮。先取消在飞任务再清缓存，
        // 否则一个迟到的响应会把刚清掉的东西又插回去（`clearCache` 用代际把这条也堵住了）。
        let pipeline = self.pipeline
        Task { await pipeline.clearCache() }
    }

    /// 只保留焦点附近这几张的解码位图，其余退回 `idle`。
    ///
    /// `states` 是真正的显示缓存：它强持有 `DecodedImage`，所以 `ImageCache` 按字节淘汰
    /// 并不能释放任何内存——被淘汰的那张还在这里被引用着。不修剪的话，翻过多少张就积累多少张：
    /// 按出货 `targetPixel` 算，一张 3:4 竖图约 4MB，100 张候选浏览到底就是几百 MB，
    /// 在快捷指令的前台预算里被系统按内存压力杀掉，调用方拿到的是系统错误而不是结构化取消。
    ///
    /// `.failed` / `.nonImage` 不动：它们承载用户可见状态、不占像素。被修剪的卡片重新回到
    /// 视野时会再走一次 `load`，从字节有界的 `ImageCache` 里直接命中，不走网络。
    func trim(around focus: Int, radius: Int = 2) {
        let span = max(radius, 0)
        let keep = (focus - span)...(focus + span)
        for (index, state) in states where !keep.contains(index) {
            guard case .image = state else { continue }
            states[index] = .idle
            invalidate(index: index)
        }
    }

    // MARK: 内部

    /// 作废一张卡在飞的那一次：掐任务、摘记录、递增代际。
    ///
    /// 三步缺一不可，顺序也有意义——只清 `tasks` 而不递增代际，那次迟到回来的响应
    /// 仍然会把图写回这张卡。取消与修剪都必须走这一处，否则同一段语义要维护两份。
    private func invalidate(index: Int) {
        tasks[index]?.cancel()
        tasks[index] = nil
        // 让还在飞的那一次失去写回权：它可能已经越过取消检查了。
        generations[index] = (generations[index] ?? 0) + 1
    }

    private func start(
        index: Int,
        candidate: PreviewCandidate,
        priority: TaskPriority
    ) {
        guard let url = candidate.remoteURL else {
            // 文本卡片不取图。
            return
        }
        guard state(for: index) != .loading else { return }

        tasks[index]?.cancel()
        let generation = (generations[index] ?? 0) + 1
        generations[index] = generation
        states[index] = .loading

        let pixel = max(targetPixel, 1)
        tasks[index] = Task(priority: priority) { [weak self] in
            guard let self else { return }
            await self.run(index: index, url: url, targetPixel: pixel, generation: generation)
        }
    }

    /// 一次加载的全过程：取图、写回、必要时再出一张系统缩略图。
    ///
    /// 非图片走到两段：先落成 `.nonImage`（卡片立刻有内容，显示 MIME 与名称），
    /// 缩略图后到再换成 `.image`。这类卡片不计入首屏时延预算（U6）。
    private func run(index: Int, url: URL, targetPixel: Int, generation: Int) async {
        let outcome = await pipeline.image(for: url, targetPixel: targetPixel)
        guard !Task.isCancelled else { return }
        apply(outcome, index: index, generation: generation)

        if case .nonImage(let payload, let mime) = outcome, let thumbnails {
            let thumbnail = await thumbnails.thumbnail(payload: payload, mime: mime, maxPixel: targetPixel)
            guard !Task.isCancelled else { return }
            applyThumbnail(thumbnail, index: index, generation: generation, mime: mime)
        }

        if generations[index] == generation {
            tasks[index] = nil
        }
    }

    /// 代际守卫：只有仍然是最新的那次加载才有权写回展示状态。
    /// 没有它就会出现「失败闪一下然后自己好了」——旧任务比新任务晚回来时会覆盖正确结果。
    private func apply(_ outcome: ImageFetchOutcome, index: Int, generation: Int) {
        guard generations[index] == generation else { return }
        switch outcome {
        case .image(let image):
            states[index] = .image(image)
        case .nonImage(_, let mime):
            nonImageIndices.insert(index)
            states[index] = .nonImage(mime: mime)
        case .failed(let failure):
            PickerLog.logger(.image).notice(
                "image failed \(PickerLog.describe(failure), privacy: .public) index=\(index, privacy: .public)"
            )
            states[index] = .failed(failure)
        case .cancelled:
            // 取消从不出现在界面上。回到 idle，重新可见时还能再取一次。
            states[index] = .idle
        }
    }

    /// 缩略图到了就换成图；出不来就停在文字卡上（MIME 与名称由卡片自己显示），不留空白。
    private func applyThumbnail(
        _ outcome: ThumbnailOutcome,
        index: Int,
        generation: Int,
        mime: String
    ) {
        guard generations[index] == generation else { return }
        if let image = outcome.asImage {
            states[index] = .image(image)
        } else {
            states[index] = .nonImage(mime: mime)
        }
    }

    // MARK: 几何

    /// 由视图的显示尺寸算目标像素。
    ///
    /// 上限 4096 是护栏：某次布局异常算出个离谱数字时，缓存预算会被一张图吃掉，
    /// 而这种错误在真机上表现为「滑几张就开始重新加载」，最难查。
    nonisolated static func targetPixel(pointWidth: CGFloat, scale: CGFloat) -> Int {
        let pixels = (pointWidth * scale).rounded()
        guard pixels.isFinite, pixels > 0 else { return 1024 }
        return min(Int(pixels), 4096)
    }
}
