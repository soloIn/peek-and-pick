import CoreGraphics
import Foundation
import PeekPickCore
import QuickLookThumbnailing

/// 系统缩略图。核心只给它一个文件 URL 与目标像素，其余（落盘、命名、删除时机）都不归它管。
///
/// `QLThumbnailGenerator` 只有「基于文件 URL」这一个入口，所以非图片内容必须先落盘（KTD9）。
/// 它同时是这一层唯一依赖 QuickLook 的地方——换成别的实现只要满足 `ThumbnailProviding`。
final class QLThumbnailProvider: ThumbnailProviding {

    /// 系统回调的等待上限。`generateBestRepresentation` 没有超时参数，而且不响应取消，
    /// 所以上限必须由调用方在外层硬切——见 `withDeadline` 里为什么不使用任务组。
    /// 没有这道闸，回调一去不回时临时文件与对应的加载任务都永远留着。
    private let timeout: Duration

    init(timeout: Duration = .seconds(5)) {
        self.timeout = timeout
    }

    func thumbnail(forFileAt url: URL, maxPixel: Int) async -> DecodedImage? {
        let side = CGFloat(max(maxPixel, 32))
        // 双层可选：外层是「到点还没回来」，内层是「回来了但系统认不出来」。两者对上层都是 nil。
        let outcome = await withDeadline(timeout) { () -> DecodedImage? in
            // 请求对象就地构造：它不是 `Sendable`，跨隔离域捕获会被编译器拦下。
            let request = QLThumbnailGenerator.Request(
                fileAt: url,
                // 尺度传 1、尺寸直接给像素：免得被屏幕倍率再乘一次，缩略图糊掉。
                size: CGSize(width: side, height: side),
                scale: 1,
                representationTypes: .thumbnail
            )
            do {
                let representation = try await QLThumbnailGenerator.shared
                    .generateBestRepresentation(for: request)
                return DecodedImage(cgImage: representation.cgImage)
            } catch {
                // 系统认不出来（未知容器、损坏文件）：上层回落到文字卡，不重试。
                return nil
            }
        }
        return outcome ?? nil
    }
}
