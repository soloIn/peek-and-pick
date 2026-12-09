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
/// （URLSession 的 delegate 队列是串行的，所以缓冲区天然互斥）。
private final class PendingFetch: @unchecked Sendable {

    let originalURL: URL
    let box: CancellationBox

    // 只在 delegate 队列上读写
    var currentURL: URL
    var statusCode = 0
    var mime: String?
    var redirectCount = 0
    /// 响应体落在这个临时文件里，**不落在内存里**（原因见 `BoundedDownloader`）。
    var spool: URL?
    var handle: FileHandle?
    var receivedBytes = 0

    private let lock = NSLock()
    private var continuation: CheckedContinuation<BoundedResponse, Never>?
    private var isSettled = false

    init(
        originalURL: URL,
        box: CancellationBox,
        spool: URL,
        handle: FileHandle,
        continuation: CheckedContinuation<BoundedResponse, Never>
    ) {
        self.originalURL = originalURL
        self.box = box
        self.currentURL = originalURL
        self.spool = spool
        self.handle = handle
        self.continuation = continuation
    }

    /// 关掉再交出去：不关的话末尾几 KB 还在句柄的缓冲里，映射出来就是一张截断的图。
    func closeHandle() {
        try? handle?.close()
        handle = nil
    }

    /// 这次下载不留东西了：关句柄、删文件。重复调用是常态（取消与超限都会走到）。
    func discardSpool() {
        closeHandle()
        guard let spool else { return }
        self.spool = nil
        try? FileManager.default.removeItem(at: spool)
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
        // 只有 `.body` 把文件的所有权交出去；其余结局自己收拾。
        if case .body = response {} else { discardSpool() }
        continuation?.resume(returning: response)
    }
}

/// 一次下载的结局。
enum BoundedResponse: Sendable {
    /// 响应体已经落在 `fileURL` 上。**文件的所有权归调用方**：谁收下谁删。
    case body(statusCode: Int, mime: String?, fileURL: URL, byteCount: Int)
    case rejected(ImageFetchFailure)
    case cancelled
}

/// 把一次请求收成「有上限的一段字节」。
///
/// 这里放四件在 `URLSession.data(for:)` 里做不到的事：
/// 1. **响应体落盘而不是进内存**。一张 45MP 的原始 JPEG 有 30–50MB，三张同时在飞就是
///    上百 MB 的 `Data`，而它解码出来的图只有 7MB——中间那些字节本来只需要从磁盘路过一次。
///    落盘之后上限按磁盘给（128MB），内存峰值与文件大小无关。
/// 2. **响应体上限**在流式读取时生效，超了就地掐断。
/// 3. **重定向逐跳校验**——不校验的话，一个 `https://` 输入可以 302 到 `http://127.0.0.1`。
/// 4. **取消**与「超上限」都收口成明确结局，不会挂住等待方。
private final class BoundedDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {

    private let policy: URLSafetyPolicy
    private let spoolDirectory: URL
    private let lock = NSLock()
    private var pendings: [Int: PendingFetch] = [:]

    init(policy: URLSafetyPolicy) {
        self.policy = policy
        self.spoolDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("peekpick-bodies", isDirectory: true)
    }

    /// 开一个空的落盘文件。写不进去（磁盘满、目录只读）就走不完整条路径了。
    private func openSpool() -> (URL, FileHandle)? {
        do {
            try FileManager.default.createDirectory(at: spoolDirectory, withIntermediateDirectories: true)
            let url = spoolDirectory.appendingPathComponent(UUID().uuidString)
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else { return nil }
            return (url, try FileHandle(forWritingTo: url))
        } catch {
            return nil
        }
    }

    func bytes(for request: URLRequest, originalURL: URL, using session: URLSession) async -> BoundedResponse {
        if Task.isCancelled { return .cancelled }
        guard let (spool, handle) = openSpool() else { return .rejected(.transport(.interrupted)) }
        // 箱子建在两个闭包之外：`onCancel` 拿不到 continuation 里的局部变量，
        // 而取消必须只落在**这一个**请求上——共用一个「取消全部」会把同屏其它图一起掐死。
        let box = CancellationBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let pending = PendingFetch(
                    originalURL: originalURL,
                    box: box,
                    spool: spool,
                    handle: handle,
                    continuation: continuation
                )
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

        // 声明的长度就超了，连一个字节都不必读。上限看类型：图片比载荷宽得多。
        let declared = http.expectedContentLength
        if declared > 0, !ImageFetchBudget.allows(declaredLength: declared, mime: http.mimeType) {
            pending.settle(
                .rejected(.payloadTooLarge(limit: ImageFetchBudget.byteCap(forMIME: http.mimeType)))
            )
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let pending = pending(for: dataTask) else { return }
        pending.receivedBytes += data.count
        // 声明的长度可能缺失或撒谎，所以每读一块都要自己数。
        guard ImageFetchBudget.allows(receivedBytes: pending.receivedBytes, mime: pending.mime) else {
            pending.settle(
                .rejected(.payloadTooLarge(limit: ImageFetchBudget.byteCap(forMIME: pending.mime)))
            )
            dataTask.cancel()
            return
        }
        do {
            try pending.handle?.write(contentsOf: data)
        } catch {
            // 写到一半失败（磁盘满）：这条候选只能落失败，重试也可能再满，但那是上层的事。
            pending.settle(.rejected(.transport(.interrupted)))
            dataTask.cancel()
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
        // 换了一站，响应体重来——不截断就会把上一跳的字节和这一跳的拼在一起。
        try? pending.handle?.truncate(atOffset: 0)
        pending.receivedBytes = 0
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
        pending.closeHandle()
        guard let spool = pending.spool else {
            pending.settle(.rejected(.decodeFailed))
            return
        }
        // 所有权转移给调用方，`discardSpool` 从此不再管这个文件。
        pending.spool = nil
        pending.settle(
            .body(
                statusCode: pending.statusCode,
                mime: pending.mime,
                fileURL: spool,
                byteCount: pending.receivedBytes
            )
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
        case .body(let statusCode, let mime, let fileURL, _):
            defer { try? FileManager.default.removeItem(at: fileURL) }
            return Self.classify(statusCode: statusCode, mime: mime, fileURL: fileURL, targetPixel: targetPixel)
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

    /// 落盘的那一份读成**映射**再走同一条判断。
    ///
    /// `.mappedIfSafe` 是这里的关键：判断「这是不是图」只需要文件头，而映射让 ImageIO
    /// 按需把页读进来，一张 45MP 的 JPEG 不会因为这一步整份驻留内存。文件随后就被删掉，
    /// 映射仍然有效（unlink 只断开路径，inode 活到最后一个引用消失）。
    static func classify(
        statusCode: Int,
        mime: String?,
        fileURL: URL,
        targetPixel: Int
    ) -> ImageFetchOutcome {
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else {
            return .failed(.decodeFailed)
        }
        return classify(statusCode: statusCode, mime: mime, data: data, targetPixel: targetPixel)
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

    /// 磁盘占用的三态。
    ///
    /// 不能用一个 `Int?`：冷启动首帧、读盘失败、测试里没注入磁盘层，三种情况都是 nil，
    /// 但含义完全不同——一个该先不显示，一个该说「缓存不可用」，一个该什么都不做。
    enum DiskUsageState: Equatable {
        case loading
        case available(bytes: Int)
        case unavailable
    }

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

    /// 磁盘占用。只有空态读它。
    @Published private(set) var diskUsage: DiskUsageState = .loading

    /// 正在清空磁盘层：这段时间按钮禁用，并改口说「正在清理…」。
    @Published private(set) var isClearingCache = false

    /// 目标像素，由视图按实际显示尺寸算好传进来。核心不读屏幕尺寸。
    var targetPixel: Int = 1024

    private let pipeline: ImagePipeline
    private let prefetchPolicy: PrefetchPolicy
    private let thumbnails: (any ThumbnailGenerating)?
    /// 跨会话磁盘层。占用与清理读的就是这一个实例，不许另建一个（KTD7）。
    private let disk: DiskImageCache?
    private var generations: [Int: Int] = [:]
    private var tasks: [Int: Task<Void, Never>] = [:]
    /// 一旦确认不是图片就一直记着。缩略图出来后状态会变成 `.image`，
    /// 但这个事实不能跟着丢——否则它又会被排进预取，把整个视频再下一遍。
    private var nonImageIndices: Set<Int> = []

    /// 正在为预取而飞的序号。焦点一变就要按这个集合去掐：预取的意义是「提前」，
    /// 一旦用户已经看到那一张，它就从预取降级成「抢连接的东西」。
    private var prefetching: Set<Int> = []

    /// 延迟发出的那次预取。连续快滑时只保留最后一个，中间那些直接作废。
    private var prefetchTask: Task<Void, Never>?

    /// 位图预算与保留规则。
    ///
    /// 保留的边界是**字节**，不是张数。以前这里写「后方 5 + 焦点 + 前方 3」，一共 9 张，
    /// 那个 9 是凭空定的一次性数字：一张 1160px 的竖图约 4MB，9 张才 36MB，而预算是 90MB，
    /// 于是预算闲着、第 10 张却被扔掉——这就是「往回滑两张也要重新下载」的直接原因。
    ///
    /// 现在只钉住一件必须钉的事：前方 `retainedAhead` 张不淘汰。预取发出去的结果必须落在
    /// 窗口里，否则下一拍就被自己剪掉，预取等于没做。其余全部交给字节预算，能留多少留多少。
    ///
    /// 预算与 `ImageCache` 是同一个数（`budget.costLimit`）：`states` 和缓存装的是同一批
    /// `DecodedImage`，两处各留一份账、却指同一个东西，写两个数只会互相打脸。
    private let bitmapBudget: Int
    static let retainedAhead = 3

    init(
        fetcher: any ImageFetching = URLSessionImageFetcher(),
        budget: ImageCacheBudget = .standard,
        prefetchPolicy: PrefetchPolicy = .standard,
        retryPolicy: RetryPolicy = .standard,
        thumbnails: (any ThumbnailGenerating)? = ThumbnailGenerator(provider: QLThumbnailProvider()),
        disk: DiskImageCache? = nil
    ) {
        let cache = ImageCache(budget: budget)
        self.pipeline = ImagePipeline(fetcher: fetcher, cache: cache, policy: retryPolicy, disk: disk)
        self.prefetchPolicy = prefetchPolicy
        self.thumbnails = thumbnails
        self.disk = disk
        self.bitmapBudget = budget.costLimit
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

    /// 立即把前方几张取上（测试与 `focus` 的延迟版共用这一处）。
    func prefetch(around index: Int, candidates: [PreviewCandidate]) {
        let targets = prefetchPolicy.prefetchIndices(
            focus: index,
            candidates: candidates,
            knownNonImage: knownNonImageIndices
        )
        for target in targets where state(for: target) == .idle {
            prefetching.insert(target)
            start(index: target, candidate: candidates[target], priority: .utility)
        }
    }

    /// 预取窗口铺不满了：按 `ahead` 算，前方已经凑不出足够多「还能提前下的」。
    ///
    /// 续加载就挂在这上面，而不是挂在「用户滑到了尾部那张卡片」上。两者差着好几张，
    /// 而差出来的这几张正是用户感到空白的位置——等他站到尾卡再发请求，那几秒躲不掉。
    ///
    /// 判定用「能凑出几张」而不是「还剩几个下标」：文本候选与已知非图片本来就不进预取，
    /// 它们在窗口里占位却不产出图，等于前方提前量真的少了一张。
    func isPrefetchWindowShort(at index: Int, candidates: [PreviewCandidate]) -> Bool {
        guard prefetchPolicy.ahead > 0 else { return false }
        // 下标不在表内说明调用方给的焦点是坏的：这时候发请求只会白花一次前台往返。
        guard candidates.indices.contains(index) else { return false }
        let targets = prefetchPolicy.prefetchIndices(
            focus: index,
            candidates: candidates,
            knownNonImage: knownNonImageIndices
        )
        return targets.count < prefetchPolicy.ahead
    }

    /// 焦点换了：先把连接让给这一张，再把前方铺开，最后按字节收掉远处的位图。
    ///
    /// 顺序是这一版的核心，三步各自解决一件事：
    /// 1. **掐预取**——带宽是按比例分的，三张预取在飞时焦点这张只有 1/4 的速度。
    ///    用户等的是眼前这一张，不是总吞吐，所以切页时先把预取让出来。
    /// 2. **取焦点**——立刻发，不等任何东西。
    /// 3. **延迟预取**——停 200ms 再铺。连续快滑时中间那几张的预取全是白下的，
    ///    而这一下静默正好把它们滤掉；停稳之后再取，取到的就是用户真正要看的。
    func focus(index: Int, candidates: [PreviewCandidate]) {
        guard candidates.indices.contains(index) else { return }
        cancelPrefetch(keeping: index)
        load(index: index, candidate: candidates[index])
        trim(around: index)
        schedulePrefetch(around: index, candidates: candidates)
    }

    /// 掐掉所有在飞的预取，只留 `keeper`（就是当前这张）那份。
    ///
    /// 取消的代价是零：这些请求的结果本来就没人在等，而已经下完落进缓存的那部分不受影响
    /// ——缓存归管线管，与任务生死无关。
    private func cancelPrefetch(keeping keeper: Int) {
        for target in prefetching where target != keeper {
            invalidate(index: target)
            if state(for: target) == .loading {
                states[target] = .idle
            }
        }
        prefetching.removeAll()
    }

    private func schedulePrefetch(around index: Int, candidates: [PreviewCandidate]) {
        prefetchTask?.cancel()
        prefetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.prefetch(around: index, candidates: candidates)
        }
    }

    // MARK: 磁盘占用

    /// 进行中的磁盘占用刷新任务：合并同一轮唤醒内的并发请求。
    private var refreshDiskUsageTask: Task<Void, Never>?

    /// 重新读一次磁盘占用。空态出现与 App 回到前台时各调一次。
    ///
    /// 走 `rescan()` 而不是读缓存账：系统可能在后台把 Caches 清掉，那一部分只有重新枚举
    /// 目录才看得见。没注入磁盘层（测试、或缓存被关掉）就报「不可用」。
    func refreshDiskUsage() async {
        if let refreshDiskUsageTask {
            await refreshDiskUsageTask.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let disk = self.disk else {
                self.diskUsage = .unavailable
                return
            }
            if let bytes = await disk.rescan() {
                self.diskUsage = .available(bytes: bytes)
            } else {
                // 目录读不了：这不是「占用是 0」，两件事要分开说。
                self.diskUsage = .unavailable
            }
        }
        refreshDiskUsageTask = task
        await task.value
        refreshDiskUsageTask = nil
    }

    /// 清空磁盘层。内存缓存与 `states` 一概不动——用户关心的是下一次唤醒有没有图，
    /// 而不是这一轮的卡片要不要重画（R18）。
    func clearDiskCache() async {
        guard let disk = self.disk, !isClearingCache else { return }
        isClearingCache = true
        await disk.clear()
        isClearingCache = false
        if let refreshDiskUsageTask {
            await refreshDiskUsageTask.value
        }
        // 清完再扫一遍，而不是直接把账写成 0：清理期间可能有迟到的写入已经落盘，
        // 那个数字要按实际的显示，不能替用户抹平。
        await refreshDiskUsage()
    }

    /// 会话收口：状态与在飞任务全部作废。
    func reset() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetching.removeAll()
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

    /// 按字节预算收位图：超过 90MB 就按「离焦点多远」从最远的开始退成 idle。
    ///
    /// 两个边界分开管，因为它们不同的量纲：
    /// - **已解码的图**占字节，按预算淘汰。能留几张取决于每张多大，不取决于窗口大小——
    ///   这就是「后方 5 张」被拿掉的原因。
    /// - **在飞的请求**不占字节（还没解出像素），预算管不住它们，所以只能按距离设界：
    ///   前后各 `ahead` 张之外的一律取消。少了这一条，快速连滑几十张会让几十个请求同时飞，
    ///   焦点这张排在最后。
    ///
    /// `.failed` / `.nonImage` 不动：它们承载用户可见状态、不占像素。
    /// 被淘汰的卡片重新回到视野时会再走一次 `load`，从字节同样有界的 `ImageCache` 里命中，
    /// 不走网络——除非连缓存也淘汰了它，那才是真的重下。
    func trim(around focus: Int, ahead: Int = retainedAhead) {
        let frontEdge = focus + max(ahead, 0)
        let keep = (focus - max(ahead, 0))...frontEdge

        for (index, state) in states where !keep.contains(index) {
            guard case .loading = state else { continue }
            states[index] = .idle
            invalidate(index: index)
        }

        var total = states.values.reduce(0) { $0 + Self.byteCost(of: $1) }
        guard total > bitmapBudget else { return }

        let victims = states
            .filter { index, state in
                guard !keep.contains(index) else { return false }
                guard case .image = state else { return false }
                return true
            }
            .sorted { abs($0.key - focus) > abs($1.key - focus) }

        for (index, state) in victims {
            guard total > bitmapBudget else { break }
            total -= Self.byteCost(of: state)
            states[index] = .idle
        }
    }

    /// 一张卡当前占多少像素内存。只有 `.image` 有。
    private static func byteCost(of state: State) -> Int {
        guard case .image(let image) = state else { return 0 }
        return image.byteCost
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
        // 没有缓存身份就取不了图。正常路径不可达——`SessionStore.install` 已经把长度不齐的批次
        // 整批拒绝了；走到这里是有人绕过意图直接装了一批候选，此时宁可不取，也不拿地址顶身份。
        guard let identity = candidate.cacheIdentity else {
            PickerLog.logger(.image).notice(
                "candidate \(index, privacy: .public) has no cache identity; skipped"
            )
            states[index] = .idle
            return
        }

        tasks[index]?.cancel()
        let generation = (generations[index] ?? 0) + 1
        generations[index] = generation
        states[index] = .loading

        let pixel = max(targetPixel, 1)
        tasks[index] = Task(priority: priority) { [weak self] in
            guard let self else { return }
            await self.run(index: index, url: url, identity: identity, targetPixel: pixel, generation: generation)
        }
    }

    /// 一次加载的全过程：取图、写回、必要时再出一张系统缩略图。
    ///
    /// 非图片走到两段：先落成 `.nonImage`（卡片立刻有内容，显示 MIME 与名称），
    /// 缩略图后到再换成 `.image`。这类卡片不计入首屏时延预算（U6）。
    private func run(index: Int, url: URL, identity: String, targetPixel: Int, generation: Int) async {
        let outcome = await pipeline.image(for: url, identity: identity, targetPixel: targetPixel)
        guard !Task.isCancelled else { return }
        apply(outcome, index: index, generation: generation)

        if case .nonImage(let payload, let mime) = outcome, let thumbnails {
            let thumbnail = await thumbnails.thumbnail(payload: payload, mime: mime, maxPixel: targetPixel)
            guard !Task.isCancelled else { return }
            applyThumbnail(thumbnail, index: index, generation: generation, mime: mime)
        }

        if generations[index] == generation {
            tasks[index] = nil
            prefetching.remove(index)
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
