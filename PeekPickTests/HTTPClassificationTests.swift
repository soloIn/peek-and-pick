import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import PeekPickCore
@testable import PeekPick

/// 这张卡的结局由 HTTP 状态码、Content-Type 与字节三件东西共同决定，
/// 而这套映射此前是 `private`，App 测试目标够不到——计划里列的 404 / 429 / 5xx /
/// 中断 / 超 16MB / 非图片 MIME 六个场景全都只在核心的 `ScriptedFetcher` 上伪造结局，
/// 真实映射一行未跑。把 429 错归成 `httpStatus(429)`、或把空 MIME 的非图片字节判成
/// `decodeFailed`，都不会有任何测试变红。
@Suite("HTTP 响应分类", .serialized)
struct HTTPClassificationTests {

    private typealias Fetcher = URLSessionImageFetcher

    private func pngData(width: Int = 4, height: Int = 4) -> Data? {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else { return nil }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    @Test(
        "状态码直接决定失败分类",
        arguments: [
            (404, ImageFetchFailure.notFound),
            (410, ImageFetchFailure.notFound),
            (429, ImageFetchFailure.transport(.rateLimited)),
            (500, ImageFetchFailure.transport(.serverUnavailable)),
            (503, ImageFetchFailure.transport(.serverUnavailable)),
            (403, ImageFetchFailure.httpStatus(403)),
            (0, ImageFetchFailure.transport(.interrupted)),
        ]
    )
    func statusCodesMapToFailures(code: Int, expected: ImageFetchFailure) {
        let outcome = Fetcher.classify(
            statusCode: code,
            mime: "image/png",
            data: pngData() ?? Data(),
            targetPixel: 512
        )
        #expect(outcome.asFailure == expected, "状态码 \(code)")
    }

    @Test("2xx + 真图片 → 出图")
    func imageBodyDecodes() {
        let outcome = Fetcher.classify(
            statusCode: 200,
            mime: "image/png",
            data: pngData(width: 8, height: 8) ?? Data(),
            targetPixel: 8
        )
        #expect(outcome.asImage?.pixelWidth == 8)
        #expect(outcome.asFailure == nil)
    }

    @Test("2xx + 非图片 MIME → 交给缩略图，不算失败")
    func nonImageBodyBecomesThumbnailPayload() {
        let outcome = Fetcher.classify(
            statusCode: 200,
            mime: "application/pdf",
            data: Data("%PDF-1.4 假装是一份 PDF".utf8),
            targetPixel: 512
        )
        #expect(outcome.asNonImage?.mime == "application/pdf")
        #expect(outcome.asFailure == nil)
    }

    /// 有些服务器不给 Content-Type。没给就按图试一次，解不出来也只能按非图片处理，
    /// 而不是判成 `decodeFailed`——那样本该出缩略图的视频会变成一张失败卡。
    @Test("2xx + 缺 MIME + 非图片字节 → 落 octet-stream，不判解码失败")
    func missingMIMEFallsBackToOctetStream() {
        let outcome = Fetcher.classify(
            statusCode: 200,
            mime: nil,
            data: Data([0x00, 0x01, 0x02, 0x03, 0x04]),
            targetPixel: 512
        )
        #expect(outcome.asNonImage?.mime == "application/octet-stream")
        #expect(outcome.asFailure == nil)
    }

    @Test("2xx + 声明是图但解不出来 → 解码失败")
    func garbageImageBodyFails() {
        let outcome = Fetcher.classify(
            statusCode: 200,
            mime: "image/png",
            data: Data(repeating: 0xAB, count: 64),
            targetPixel: 512
        )
        #expect(outcome.asFailure == .decodeFailed)
    }

    @Test("2xx + 空响应体 → 解码失败")
    func emptyBodyFails() {
        let outcome = Fetcher.classify(statusCode: 200, mime: "image/png", data: Data(), targetPixel: 512)
        #expect(outcome.asFailure == .decodeFailed)
    }

    @Test(
        "URLError 的码翻成失败分类（核心已测，这里钉住 App 侧的入口）",
        arguments: [
            (NSURLErrorNotConnectedToInternet, ImageFetchFailure.transport(.offline)),
            (NSURLErrorTimedOut, ImageFetchFailure.transport(.timedOut)),
            (NSURLErrorAppTransportSecurityRequiresSecureConnection, ImageFetchFailure.insecureConnectionBlocked),
        ]
    )
    func urlErrorsMapThroughAppEntry(code: Int, expected: ImageFetchFailure) {
        let error = NSError(domain: NSURLErrorDomain, code: code)
        #expect(Fetcher.failure(from: error) == expected, "码 \(code)")
    }

    @Test("非 URL 域的 error 一律按连接中断处理，不当成离线")
    func nonURLErrorFallsBackToInterrupted() {
        let error = NSError(domain: "SomeOtherDomain", code: -1)
        #expect(Fetcher.failure(from: error) == .transport(.interrupted))
    }
}
