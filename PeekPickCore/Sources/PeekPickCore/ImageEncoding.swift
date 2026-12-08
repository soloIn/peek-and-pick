import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 落盘用的一张编码图。
public struct EncodedImage: Sendable, Equatable {
    public let bytes: Data
    /// `image/jpeg` 或 `image/png`。条目头里记的就是它，命中后原样交回。
    public let mime: String
}

/// 把降采样后的位图变成磁盘上的小文件。
///
/// 为什么存编码图而不是原始字节：原图常有 30–50MB，编完只剩几百 KB；何况命中的目的是
/// 「一帧出图」，存原始字节的话首帧仍要解一次——省下的只是下载，不是等待。
///
/// 容器按 alpha 选：不透明走 JPEG（体积小一个数量级），带 alpha 走 PNG（JPEG 会把透明区填黑）。
/// **口径一变就要把 `DiskCacheFormat.version` 加一**（换容器、换质量都算），
/// 否则旧条目会被当新口径读出来，用户看到上一次那张图。版本与目录的起停归磁盘层。
public enum ImageEncoder {

    /// JPEG 质量。0.8 是「肉眼分不出来、体积掉一个数量级」的那一档。
    public static let jpegQuality: Double = 0.8

    /// 这张位图要不要保住 alpha。
    public static func needsAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
            return true
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        @unknown default:
            // 认不出来就按带 alpha 存：宁可文件大一点，也不要把通道丢掉。
            return true
        }
    }

    /// 编码。编不出来返回 nil，由调用方按「未落盘」处理——这是缓存，不是必须成功的路径。
    public static func encode(_ image: DecodedImage, quality: Double = jpegQuality) -> EncodedImage? {
        let keepsAlpha = needsAlpha(image.cgImage)
        let type = keepsAlpha ? UTType.png : UTType.jpeg
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            type.identifier as CFString,
            1,
            nil
        ) else { return nil }

        let options: CFDictionary = keepsAlpha
            ? ([:] as CFDictionary)
            : ([kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        CGImageDestinationAddImage(destination, image.cgImage, options)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return EncodedImage(bytes: data as Data, mime: keepsAlpha ? "image/png" : "image/jpeg")
    }
}
