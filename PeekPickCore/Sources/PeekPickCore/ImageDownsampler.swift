import CoreGraphics
import Foundation
import ImageIO

/// 把字节变成一张「刚好够卡片用」的图。
///
/// 为什么降采样在核心而不在 App 侧：ImageIO 是系统框架，与 UIKit / SwiftUI 无关，
/// 放在这里「长边不超过目标像素」「小图不放大」这两条就都能被单测钉住（U5）。
/// `URLSession` 的接线仍然留在 `PeekPick/UI/ImageLoader.swift`。
///
/// 关键在于**直接按目标尺寸解码**，而不是先解全图再缩：一张 4000×3000 的 JPEG
/// 解全图是 48MB，缩完只剩几百 KB，中间那 48MB 从来不必出现。
public enum ImageDownsampler {

    /// 等比缩到长边等于 `maxPixel`；已经更小的不放大。
    ///
    /// 纯函数，不碰屏幕尺寸——目标像素永远由调用方传入（U5 的测试场景）。
    public static func targetSize(sourceWidth: Int, sourceHeight: Int, maxPixel: Int) -> CGSize {
        let width = max(sourceWidth, 1)
        let height = max(sourceHeight, 1)
        let limit = max(maxPixel, 1)
        let longest = max(width, height)
        guard longest > limit else {
            return CGSize(width: width, height: height)
        }
        let scale = Double(limit) / Double(longest)
        // 四舍五入而不是取整：除了长边那一条，另一条边也要尽量贴近原比例。
        let scaledWidth = max(Int((Double(width) * scale).rounded()), 1)
        let scaledHeight = max(Int((Double(height) * scale).rounded()), 1)
        return CGSize(width: scaledWidth, height: scaledHeight)
    }

    /// 从内存字节降采样。非图片数据返回 `nil`（上层落为 `decodeFailed`）。
    public static func downsample(data: Data, maxPixel: Int) -> DecodedImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        return downsample(source: source, maxPixel: maxPixel)
    }

    /// 从文件 URL 降采样。U6 的非图片缩略图也走这里。
    public static func downsample(fileURL: URL, maxPixel: Int) -> DecodedImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions) else { return nil }
        return downsample(source: source, maxPixel: maxPixel)
    }

    /// 源数据里有几张图（动图、多页 PDF 之类）。只用来判断「是不是连一张都解不出」。
    public static func imageCount(in data: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return 0 }
        return CGImageSourceGetCount(source)
    }

    private static func downsample(source: CGImageSource, maxPixel: Int) -> DecodedImage? {
        let limit = max(maxPixel, 1)
        let options: [CFString: Any] = [
            // 就算源图带了缩略图也按全图重出，否则拿到的可能是几十像素的预览图。
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            // 尊重 EXIF 方向：竖拍的照片不该横着躺在卡片上。
            kCGImageSourceCreateThumbnailWithTransform: true,
            // 在后台就把像素解完，别把解码留到主线程绘制那一帧。
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: limit
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return DecodedImage(cgImage: cgImage)
    }
}
