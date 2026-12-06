import CoreGraphics
import Foundation

/// 缩略图的结局。这里没有「取消」：它总是很快，失败时立刻回落到文字卡，
/// 留一个中间态只会让卡片多闪一下。
public enum ThumbnailOutcome: Sendable {
    case image(DecodedImage)
    case failed(ThumbnailFailure)

    public var asImage: DecodedImage? {
        if case .image(let image) = self { return image }
        return nil
    }
}

public enum ThumbnailFailure: Sendable, Equatable {
    /// 临时目录建不出来。
    case spoolUnavailable
    /// 写不进去：磁盘满、目录只读。
    case writeFailed
    /// 系统也认不出这个文件。
    case providerFailed
}

/// 窄口：给一个文件 URL 与目标像素，回一张图或失败。
///
/// 系统唯一的入口就是「基于文件 URL」，所以非图片内容必须先落盘（KTD9）。
/// 实现留在 App（`QLThumbnailGenerator`），核心只跟这个协议打交道。
public protocol ThumbnailProviding: Sendable {
    func thumbnail(forFileAt url: URL, maxPixel: Int) async -> DecodedImage?
}

/// 整条：落盘 → 出图 → 删文件。视图侧只认这一层，于是删除时机可以被单测钉住。
public protocol ThumbnailGenerating: Sendable {
    func thumbnail(payload: Data, mime: String, maxPixel: Int) async -> ThumbnailOutcome
}

// MARK: - 落盘

/// 临时目录下的一次性落盘。
///
/// 三条规矩都是 KTD9 的直接后果：
/// 1. 每次请求一个**新文件名**——系统会按路径缓存缩略图，复用路径就会拿到上一张的图；
/// 2. 写用 `.atomic`，失败时不会留下半个文件；
/// 3. 删在生成回调之后（由调用方负责），而不是等卡片离屏。
public struct ThumbnailSpool: Sendable {

    public let directory: URL

    public init(
        directory: URL = FileManager.default.temporaryDirectory
            .appendingPathComponent("peekpick-thumbnails", isDirectory: true)
    ) {
        self.directory = directory
    }

    /// 建目录。失败即意味着这条路走不通（只读卷、路径被占），上层落为失败而不是重试。
    public func prepare() -> Bool {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    /// 写一份载荷，返回它的临时文件 URL。失败返回 `nil`。
    public func write(_ payload: Data, mime: String) -> URL? {
        guard prepare() else { return nil }
        let url = directory.appendingPathComponent(
            "\(UUID().uuidString).\(Self.fileExtension(forMIME: mime))"
        )
        do {
            try payload.write(to: url, options: .atomic)
            return url
        } catch {
            // 原子写不该留下半个文件，但真留下了也要清掉。
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    public func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 目录里还剩几个文件。测试用它验收「请求结束后无残留」。
    public func remainingFileCount() -> Int {
        let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )
        return contents?.count ?? 0
    }

    /// 文件扩展名。系统要靠它判类型，所以常见类型逐个列出来；
    /// 认不出的退回子类型里能用的字母，再不行给 `bin`。
    public static func fileExtension(forMIME mime: String) -> String {
        let essence = mime
            .split(separator: ";", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""

        switch essence {
        case "application/pdf": return "pdf"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/x-m4v": return "m4v"
        case "audio/mpeg", "audio/mp3": return "mp3"
        case "audio/mp4", "audio/x-m4a", "audio/m4a": return "m4a"
        case "audio/wav", "audio/x-wav": return "wav"
        case "text/plain": return "txt"
        case "text/html": return "html"
        case "application/rtf": return "rtf"
        default: break
        }

        // 未知类型：从子类型里取字母，长度压到 8，免得生成一长串无意义的文件名。
        guard let slash = essence.firstIndex(of: "/") else { return "bin" }
        let subtype = essence[essence.index(after: slash)...]
        let letters = subtype.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }
        guard !letters.isEmpty else { return "bin" }
        return String(letters.prefix(8))
    }
}

// MARK: - 生成

/// 落盘、请求、删除三件事按固定顺序串起来。
///
/// 串行执行（actor）是刻意的：缩略图是「进入视野才要」的少数几张，
/// 同时向系统要三张没有收益，反而让临时目录的清理时机更难说清。
public actor ThumbnailGenerator: ThumbnailGenerating {

    private let provider: any ThumbnailProviding
    private let spool: ThumbnailSpool

    public init(provider: any ThumbnailProviding, spool: ThumbnailSpool = ThumbnailSpool()) {
        self.provider = provider
        self.spool = spool
    }

    public func thumbnail(payload: Data, mime: String, maxPixel: Int) async -> ThumbnailOutcome {
        guard spool.prepare() else { return .failed(.spoolUnavailable) }
        guard let url = spool.write(payload, mime: mime) else { return .failed(.writeFailed) }

        // 删在回调之后，成功与失败都删：系统可能要到回调返回前才真正去读这个文件，
        // 早一步删就得到「生成成功但内容是空的」这种最难查的结局。
        defer { spool.remove(url) }

        guard let image = await provider.thumbnail(forFileAt: url, maxPixel: maxPixel) else {
            return .failed(.providerFailed)
        }
        return .image(image)
    }
}
