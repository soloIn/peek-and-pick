import CoreGraphics
import Foundation
import Testing

@testable import PeekPickCore

// MARK: - 造图

private func makeImage(
    width: Int,
    height: Int,
    alphaInfo: CGImageAlphaInfo,
    alpha: CGFloat = 1
) -> DecodedImage {
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: alphaInfo.rawValue
    )!
    context.setFillColor(CGColor(red: 0.3, green: 0.6, blue: 0.9, alpha: alpha))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return DecodedImage(cgImage: context.makeImage()!)
}

@Suite("图片编码")
struct ImageEncodingTests {

    @Test("不透明的图编成 JPEG，回读尺寸与位图一致")
    func opaqueBecomesJPEG() throws {
        let image = makeImage(width: 600, height: 450, alphaInfo: .noneSkipLast)
        let encoded = try #require(ImageEncoder.encode(image))

        #expect(encoded.mime == "image/jpeg")
        // JPEG 的 SOI 标记。钉住它，才不至于哪天悄悄换回 PNG 而没人发现。
        #expect(Array(encoded.bytes.prefix(2)) == [0xFF, 0xD8])

        let decoded = try #require(ImageDownsampler.downsample(data: encoded.bytes, maxPixel: 1024))
        #expect(decoded.pixelWidth == 600)
        #expect(decoded.pixelHeight == 450)
    }

    @Test("带 alpha 的图编成 PNG，回读之后仍然认得出它带 alpha")
    func translucentBecomesPNG() throws {
        // 半透明：全不透明的 alpha 通道可能被编码器整条丢掉，那样测到的就不是「保住了」。
        let image = makeImage(width: 400, height: 400, alphaInfo: .premultipliedLast, alpha: 0.5)
        let encoded = try #require(ImageEncoder.encode(image))

        #expect(encoded.mime == "image/png")
        #expect(Array(encoded.bytes.prefix(4)) == [0x89, 0x50, 0x4E, 0x47], "PNG 签名")

        let decoded = try #require(ImageDownsampler.downsample(data: encoded.bytes, maxPixel: 1024))
        #expect(decoded.pixelWidth == 400)
        #expect(ImageEncoder.needsAlpha(decoded.cgImage), "透明区不能变成黑块")
    }

    @Test("编码体远小于解码后的像素")
    func encodedIsFarSmallerThanPixels() throws {
        let image = makeImage(width: 1160, height: 870, alphaInfo: .noneSkipLast)
        let encoded = try #require(ImageEncoder.encode(image))
        #expect(encoded.bytes.count * 10 < image.byteCost, "这张位图约 4MB，编码后该是几十 KB 那一档")
    }

    @Test("同一张位图编两次，字节完全一致")
    func encodingIsDeterministic() throws {
        let image = makeImage(width: 300, height: 200, alphaInfo: .noneSkipLast)
        let first = try #require(ImageEncoder.encode(image))
        let second = try #require(ImageEncoder.encode(image))
        #expect(first.bytes == second.bytes)
        #expect(first.mime == second.mime)
    }

    @Test("1×1 的图也能来回一趟，不崩")
    func tinyImageRoundTrips() throws {
        let encoded = try #require(ImageEncoder.encode(makeImage(width: 1, height: 1, alphaInfo: .noneSkipLast)))
        let decoded = try #require(ImageDownsampler.downsample(data: encoded.bytes, maxPixel: 1024))
        #expect(decoded.pixelWidth == 1)
        #expect(decoded.pixelHeight == 1)
    }

    @Test(
        "容器按 alpha 选：skip / none 走 JPEG，带 alpha 的走 PNG",
        arguments: [
            (CGImageAlphaInfo.noneSkipLast, false),
            (.noneSkipFirst, false),
            (.premultipliedLast, true),
            (.premultipliedFirst, true)
        ]
    )
    func containerFollowsAlpha(alphaInfo: CGImageAlphaInfo, expectsAlpha: Bool) {
        let image = makeImage(width: 20, height: 20, alphaInfo: alphaInfo)
        #expect(ImageEncoder.needsAlpha(image.cgImage) == expectsAlpha)
        #expect(ImageEncoder.encode(image)?.mime == (expectsAlpha ? "image/png" : "image/jpeg"))
    }
}
