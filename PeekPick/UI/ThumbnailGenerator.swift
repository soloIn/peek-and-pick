import CoreGraphics
import Foundation
import PeekPickCore
import QuickLookThumbnailing

/// 系统缩略图。核心只给它一个文件 URL 与目标像素，其余（落盘、命名、删除时机）都不归它管。
///
/// `QLThumbnailGenerator` 只有「基于文件 URL」这一个入口，所以非图片内容必须先落盘（KTD9）。
/// 它同时是这一层唯一依赖 QuickLook 的地方——换成别的实现只要满足 `ThumbnailProviding`。
final class QLThumbnailProvider: ThumbnailProviding {

    func thumbnail(forFileAt url: URL, maxPixel: Int) async -> DecodedImage? {
        let side = CGFloat(max(maxPixel, 32))
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            // 尺度传 1、尺寸直接给像素：免得被屏幕倍率再乘一次，缩略图糊掉。
            size: CGSize(width: side, height: side),
            scale: 1,
            representationTypes: .thumbnail
        )
        do {
            let representation = try await QLThumbnailGenerator.shared.generateBestRepresentation(for: request)
            return DecodedImage(cgImage: representation.cgImage)
        } catch {
            // 系统认不出来（未知容器、损坏文件）：上层回落到文字卡，不重试。
            return nil
        }
    }
}
