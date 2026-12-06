import CoreGraphics
import Foundation
import Testing

@testable import PeekPickCore

/// 记录每次回调看到的东西：URL、目标像素、文件当时是否存在、内容是否完整。
private actor RecordingThumbnailProvider: ThumbnailProviding {

    struct Call: Sendable {
        let url: URL
        let maxPixel: Int
        let fileExisted: Bool
        let contents: Data
    }

    private(set) var calls: [Call] = []
    private let result: DecodedImage?

    init(result: DecodedImage?) {
        self.result = result
    }

    var recordedCalls: [Call] { calls }

    func thumbnail(forFileAt url: URL, maxPixel: Int) async -> DecodedImage? {
        let existed = FileManager.default.fileExists(atPath: url.path)
        let contents = (try? Data(contentsOf: url)) ?? Data()
        calls.append(Call(url: url, maxPixel: maxPixel, fileExisted: existed, contents: contents))
        return result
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
    context.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return DecodedImage(cgImage: context.makeImage()!)
}

private func makeSpool() -> ThumbnailSpool {
    ThumbnailSpool(
        directory: FileManager.default.temporaryDirectory
            .appendingPathComponent("peekpick-tests-\(UUID().uuidString)", isDirectory: true)
    )
}

@Suite("非图片缩略图")
struct ThumbnailRequestTests {

    @Test("同一份内容请求两次，两次用的临时文件名不同")
    func filenamesAreNeverReused() async throws {
        let provider = RecordingThumbnailProvider(result: makeImage(100, 100))
        let spool = makeSpool()
        let generator = ThumbnailGenerator(provider: provider, spool: spool)
        let payload = Data("fake video bytes".utf8)

        _ = await generator.thumbnail(payload: payload, mime: "video/mp4", maxPixel: 300)
        _ = await generator.thumbnail(payload: payload, mime: "video/mp4", maxPixel: 300)

        let calls = await provider.recordedCalls
        #expect(calls.count == 2)
        // 复用路径会让系统把上一张的缩略图还回来——这正是 KTD9 要躲的坑。
        #expect(calls[0].url != calls[1].url)
        #expect(calls[0].url.lastPathComponent != calls[1].url.lastPathComponent)
    }

    @Test("生成成功：结果上抛为图片，临时文件已删")
    func successCleansUp() async {
        let image = makeImage(120, 90)
        let provider = RecordingThumbnailProvider(result: image)
        let spool = makeSpool()
        let generator = ThumbnailGenerator(provider: provider, spool: spool)

        let outcome = await generator.thumbnail(payload: Data([0x01, 0x02]), mime: "application/pdf", maxPixel: 300)
        #expect(outcome.asImage?.pixelWidth == 120)

        let calls = await provider.recordedCalls
        #expect(calls.count == 1)
        // 回调期间文件必须还在，回调之后必须没了。
        #expect(calls[0].fileExisted)
        #expect(!FileManager.default.fileExists(atPath: calls[0].url.path))
        #expect(spool.remainingFileCount() == 0)
    }

    @Test("生成失败：上抛为失败，临时文件同样删掉")
    func failureAlsoCleansUp() async {
        let provider = RecordingThumbnailProvider(result: nil)
        let spool = makeSpool()
        let generator = ThumbnailGenerator(provider: provider, spool: spool)

        let outcome = await generator.thumbnail(payload: Data([0x03]), mime: "audio/mpeg", maxPixel: 240)
        #expect(outcome.asImage == nil)
        if case .failed(let failure) = outcome {
            #expect(failure == .providerFailed)
        } else {
            Issue.record("失败回调应该上抛为 providerFailed")
        }

        let calls = await provider.recordedCalls
        #expect(calls[0].fileExisted)
        #expect(!FileManager.default.fileExists(atPath: calls[0].url.path))
        #expect(spool.remainingFileCount() == 0)
    }

    @Test("落盘的是原样的载荷，目标像素原样透传")
    func payloadAndPixelArePassedThrough() async {
        let provider = RecordingThumbnailProvider(result: makeImage(50, 50))
        let spool = makeSpool()
        let generator = ThumbnailGenerator(provider: provider, spool: spool)
        let payload = Data((0..<512).map { UInt8($0 % 251) })

        _ = await generator.thumbnail(payload: payload, mime: "video/quicktime", maxPixel: 375)

        let calls = await provider.recordedCalls
        #expect(calls[0].contents == payload)
        #expect(calls[0].maxPixel == 375)
        #expect(calls[0].url.pathExtension == "mov")
    }

    @Test("临时目录建不出来时落为失败，不崩、不留残留")
    func spoolUnavailableIsReported() async {
        let provider = RecordingThumbnailProvider(result: makeImage(10, 10))
        // `/dev/null` 下建不出目录：这是「目录不可建」最省事的真实样本。
        let spool = ThumbnailSpool(directory: URL(fileURLWithPath: "/dev/null/peekpick-tests"))
        let generator = ThumbnailGenerator(provider: provider, spool: spool)

        let outcome = await generator.thumbnail(payload: Data([0x01]), mime: "video/mp4", maxPixel: 300)
        if case .failed(let failure) = outcome {
            #expect(failure == .spoolUnavailable)
        } else {
            Issue.record("目录建不出来时应该落为 spoolUnavailable")
        }

        let calls = await provider.recordedCalls
        #expect(calls.isEmpty)
    }

    @Test("目录只读时落为写入失败，且不留半个文件")
    func writeFailureIsReported() async throws {
        let spool = makeSpool()
        #expect(spool.prepare())
        // 目录存在但不可写：建目录这一步会过，写文件这一步才失败。
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555],
            ofItemAtPath: spool.directory.path
        )
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: spool.directory.path
            )
        }

        let provider = RecordingThumbnailProvider(result: makeImage(10, 10))
        let generator = ThumbnailGenerator(provider: provider, spool: spool)

        let outcome = await generator.thumbnail(payload: Data([0x01]), mime: "video/mp4", maxPixel: 300)
        if case .failed(let failure) = outcome {
            #expect(failure == .writeFailed)
        } else {
            Issue.record("写入失败应该落为 writeFailed")
        }

        let calls = await provider.recordedCalls
        #expect(calls.isEmpty)
        #expect(spool.remainingFileCount() == 0)
    }

    @Test(
        "扩展名按 MIME 给出，认不出的退回子类型字母",
        arguments: [
            ("application/pdf", "pdf"),
            ("video/mp4", "mp4"),
            ("video/quicktime", "mov"),
            ("audio/mpeg", "mp3"),
            ("audio/mp4", "m4a"),
            ("text/plain", "txt"),
            ("text/plain; charset=utf-8", "txt"),
            ("text/html", "html"),
            ("", "bin"),
            ("garbage", "bin"),
            // 少见的容器类型只能给出一个「像扩展名」的东西，真正的类型交给系统嗅探。
            ("application/vnd.oasis.opendocument.text", "vndoasis"),
            ("image/heic", "heic")
        ]
    )
    func extensionMapping(mime: String, expected: String) {
        #expect(ThumbnailSpool.fileExtension(forMIME: mime) == expected)
    }
}
