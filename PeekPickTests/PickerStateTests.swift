import CoreGraphics
import Foundation
import Testing

import PeekPickCore

@testable import PeekPick

@MainActor
@Suite("卡片流形态", .serialized)
struct PickerStateTests {

    private func presented(
        count: Int,
        hasMore: Bool = false,
        focused: Int = 0,
        onTail: Bool = false,
        title: String? = nil,
        awaiting: Bool = false
    ) -> SessionStore.Presented {
        SessionStore.Presented(
            sessionKey: "会话-测试",
            candidates: CandidateBatch.build(rawItems: (0..<count).map { "https://example.com/\($0 + 1).jpg" }),
            hasMore: hasMore,
            title: title,
            focusedIndex: focused,
            isOnTailCard: onTail,
            isAwaitingNextBatch: awaiting
        )
    }

    // MARK: 形态

    @Test("12 项、无续加载 → 首帧在第 1 项，尾卡是静态提示")
    func basicLayout() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.pages.count == 13)
        #expect(layout.pages.first == .candidate(0))
        #expect(layout.pages.last == .tail)
        #expect(layout.initialPage == .candidate(0))
        #expect(layout.tailKind == .exhausted)
    }

    @Test("声明还有更多 → 尾卡换成可续加载的那一张")
    func hasMoreLayout() {
        let layout = PickerLayout(presented: presented(count: 12, hasMore: true))
        #expect(layout.tailKind == .more)
    }

    @Test("1 项 → 只有一张卡加尾卡，首帧停在第 1 项（尾部哨兵的首帧误判是这个 bug 的经典形态）")
    func singleItem() {
        let layout = PickerLayout(presented: presented(count: 1))
        #expect(layout.pages == [.candidate(0), .tail])
        #expect(layout.initialPage == .candidate(0))
    }

    @Test("从第 5 项重进同一会话 → 首帧落在第 5 项，不是第 1 项（AE7）")
    func resumesAtFocus() {
        let layout = PickerLayout(presented: presented(count: 12, focused: 4))
        #expect(layout.initialPage == .candidate(4))
    }

    @Test("停在尾部状态卡 → 首帧在尾卡，序号停在最后一张，不清空也不跳成 13（R9）")
    func tailCardKeepsPosition() {
        let layout = PickerLayout(presented: presented(count: 12, focused: 11, onTail: true))
        #expect(layout.initialPage == .tail)
        // 序号本身由卡片自己显示（`position = index + 1`），这里钉的是"页码表里有几张候选"：
        // 尾卡不是候选，所以它不产生第 13 张。
        #expect(layout.pages.filter { $0 == .candidate(12) }.isEmpty)
    }

    @Test("标题原样透传，没给就是空（不代填名称为标题，AE13）")
    func titlePassesThrough() {
        #expect(PickerLayout(presented: presented(count: 3, title: "选一张壁纸")).title == "选一张壁纸")
        #expect(PickerLayout(presented: presented(count: 3)).title == nil)
    }

    @Test("焦点越界被夹回最后一张")
    func focusIsClamped() {
        let layout = PickerLayout(presented: presented(count: 5, focused: 99))
        #expect(layout.initialPage == .candidate(4))
    }

    // MARK: 交互

    private func storeWithSession(count: Int, hasMore: Bool = false) -> (SessionStore, UUID) {
        let store = SessionStore()
        let items = (1...count).map { "https://example.com/\($0).jpg" }
        let keys = items.map { "key:\($0)" }
        let candidates = CandidateBatch.build(rawItems: items, cacheIdentities: keys)
        guard case .presenting(let token) = store.install(
            SessionStore.BatchRequest(
                candidates: candidates,
                sessionIdentifier: "",
                hasMore: hasMore,
                title: nil
            )
        ) else {
            Issue.record("安装应当呈现")
            return (store, UUID())
        }
        return (store, token)
    }

    @Test("选中第 3 项 → 结果带内容与两项序号，屏幕回到空态")
    func pickingSettles() async {
        let (store, token) = storeWithSession(count: 12)
        let waiting = Task { await store.waitForSelection(token: token) }

        let accepted = store.pick(candidateIndex: 2)
        #expect(accepted)
        #expect(store.presented == nil)

        let outcome = await waiting.value
        guard case .picked(let selection) = outcome else {
            Issue.record("应当返回选中结果，实际是 \(outcome)")
            return
        }
        #expect(selection.content == "https://example.com/3.jpg")
        #expect(selection.sessionOrdinal == 3)
        #expect(selection.batchOrdinal == 3)
    }

    @Test("连点两次「选中」→ 第二次无效，等待方只被放行一次")
    func doubleTapPicksOnce() async {
        let (store, token) = storeWithSession(count: 12)
        let waiting = Task { await store.waitForSelection(token: token) }

        #expect(store.pick(candidateIndex: 0))
        #expect(store.pick(candidateIndex: 1) == false)

        let outcome = await waiting.value
        guard case .picked(let selection) = outcome else {
            Issue.record("应当返回选中结果，实际是 \(outcome)")
            return
        }
        // 第一次点击的那一项，不是第二次的。
        #expect(selection.sessionOrdinal == 1)
    }

    @Test("尾部请求 → 返回需要下一批，且连点两次只返回一次")
    func tailRequestsMoreOnce() async {
        let (store, token) = storeWithSession(count: 12, hasMore: true)
        let waiting = Task { await store.waitForSelection(token: token) }
        let key = store.presented!.sessionKey

        #expect(store.requestMoreFromTail())
        #expect(store.requestMoreFromTail() == false)
        // 屏幕不交出去：调用方正在取下一批，用户该看着尾部那张在转圈的卡。
        #expect(store.presented?.isAwaitingNextBatch == true)

        let outcome = await waiting.value
        guard case .needsMore(let sessionID) = outcome else {
            Issue.record("应当返回需要下一批，实际是 \(outcome)")
            return
        }
        #expect(sessionID == key)
        // 会话留着：用同一标识再来一次，候选会从第 13 项接着排。
        guard case .presenting = store.install(
            SessionStore.BatchRequest(
                candidates: CandidateBatch.build(
                    rawItems: ["https://example.com/13.jpg"],
                    cacheIdentities: ["https://example.com/13.jpg"],
                    startingOrdinal: 13
                ),
                sessionIdentifier: sessionID,
                hasMore: false,
                title: nil
            )
        ) else {
            Issue.record("续加载应当再次呈现")
            return
        }
        #expect(store.presented?.candidates.count == 13)
        #expect(store.presented?.candidates.last?.id == 13)
    }

    @Test("顶栏取消 → 取消原因是用取消，屏幕回到空态")
    func cancelSettles() async {
        let (store, token) = storeWithSession(count: 12)
        let waiting = Task { await store.waitForSelection(token: token) }

        store.cancelByUser()
        #expect(store.presented == nil)

        let outcome = await waiting.value
        #expect(outcome == .cancelled(.userCancelled))
    }

    // MARK: 容器级翻页

    /// KTD7 放弃 `TabView(.page)` 之后，容器级「上一张 / 下一张」要自己补。
    /// 补的时候最容易漏的就是从尾部状态卡往回走这一格——漏了，读屏用户滑到末尾
    /// 就再也回不到最后一张候选，只能逐卡拉焦点过去。
    @Test("从尾部状态卡按「上一张」回到最后一张候选")
    func steppingBackFromTail() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.page(steppingFrom: .tail, by: -1) == .candidate(11))
        // 尾卡已经是最末一格，「下一张」原地不动。
        #expect(layout.page(steppingFrom: .tail, by: 1) == nil)
    }

    @Test("最后一张候选再「下一张」进入尾部状态卡，不是原地不动")
    func steppingForwardIntoTail() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.page(steppingFrom: .candidate(11), by: 1) == .tail)
        #expect(layout.page(steppingFrom: .candidate(5), by: 1) == .candidate(6))
    }

    @Test("两端越界时原地不动")
    func steppingStopsAtEnds() {
        let layout = PickerLayout(presented: presented(count: 12))
        #expect(layout.page(steppingFrom: .candidate(0), by: -1) == nil)
        #expect(layout.page(steppingFrom: .candidate(6), by: 0) == nil)
    }

    /// 空批次不会呈现选择器，但布局仍要能算出来且不越界（尾卡是唯一一页）。
    @Test("没有候选项时尾卡上翻页原地不动")
    func steppingWithNoCandidates() {
        let layout = PickerLayout(presented: presented(count: 0))
        #expect(layout.page(steppingFrom: .tail, by: -1) == nil)
        #expect(layout.page(steppingFrom: .tail, by: 1) == nil)
    }
}

// MARK: - 空态占用与清理

/// 只给这一组用：不碰网络。
private actor IdleFetcher: ImageFetching {
    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome { .failed(.notFound) }
}

/// 返回一张确定位图，用来把 `ImageLoader.states` 填成非空已加载态再测磁盘清理。
private actor StubImageFetcher: ImageFetching {
    private let image: DecodedImage

    init() {
        let context = CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        self.image = DecodedImage(cgImage: context.makeImage()!)
    }

    func fetch(_ url: URL, targetPixel: Int) async -> ImageFetchOutcome {
        .image(image)
    }
}

private func makeDiskCache() -> (DiskImageCache, URL) {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("peekpick-empty-state-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    return (DiskImageCache(directory: root), root)
}

@MainActor
@Suite("空态占用与清理", .serialized)
struct CacheUsageTests {

    @Test("三档尺寸：0 是 B、千级是 KB、兆级是 MB")
    func sizesReadCorrectly() {
        #expect(CacheUsageText.size(0) == "0 B")
        #expect(CacheUsageText.size(512 * 1024) == "512 KB")
        #expect(CacheUsageText.size(12 * 1024 * 1024) == "12 MB")
        // 小数点后那一位要留住：整数化会把 12.5 读成 12。
        #expect(CacheUsageText.size(Int(12.5 * 1024 * 1024)) == "12.5 MB")
    }

    @Test("占用行与朗读标签不是同一句")
    func textAndLabelDiffer() {
        let bytes = 12_845_056
        #expect(CacheUsageText.usage(bytes: bytes).hasPrefix("缓存 "))
        #expect(CacheUsageText.usage(bytes: bytes).contains("/"))
        // 斜杠不能照念：「M B 斜杠」听不出哪个是已用、哪个是上限。
        #expect(!CacheUsageText.accessibilityLabel(bytes: bytes).contains("/"))
        #expect(CacheUsageText.accessibilityLabel(bytes: bytes).contains("已用"))
    }

    @Test("上限与磁盘预算同一个数，不另写一处")
    func limitMatchesBudget() {
        #expect(CacheUsageText.limit == DiskCacheBudget.standardBytes)
        #expect(CacheUsageText.usage(bytes: 0).contains("500 MB"))
        #expect(CacheUsageText.usage(bytes: 0).hasPrefix("缓存 0 B"))
    }

    @Test("没注入磁盘层时报「不可用」，而不是 0")
    func missingDiskIsUnavailable() async {
        let loader = ImageLoader(fetcher: IdleFetcher(), thumbnails: nil)
        // 首帧先是不确定：先报 0 会让人以为缓存是空的，而其实还没读。
        #expect(loader.diskUsage == .loading)
        await loader.refreshDiskUsage()
        #expect(loader.diskUsage == .unavailable)
    }

    @Test("占用读得到、清得掉，且不动内存缓存与卡片状态")
    func clearingLeavesBitmapStateAlone() async {
        let (disk, root) = makeDiskCache()
        defer { try? FileManager.default.removeItem(at: root) }
        await disk.put(
            DiskCacheEntry(bytes: Data(repeating: 1, count: 400), kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "photo-1"
        )

        let loader = ImageLoader(fetcher: StubImageFetcher(), thumbnails: nil, disk: disk)
        let candidate = CandidateBatch.build(
            rawItems: ["https://example.com/1.jpg"],
            cacheIdentities: ["photo-2"]
        )[0]
        loader.load(index: 0, candidate: candidate)
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if case .image = loader.state(for: 0) { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        guard case .image = loader.state(for: 0) else {
            Issue.record("清理前应当先加载出位图状态")
            return
        }
        let statesBeforeClear = loader.states

        await loader.refreshDiskUsage()
        guard case .available(let before) = loader.diskUsage else {
            Issue.record("应当读到占用，实际是 \(loader.diskUsage)")
            return
        }
        #expect(before > 0)

        await loader.clearDiskCache()

        #expect(loader.diskUsage == .available(bytes: 0))
        #expect(await disk.entry(for: "photo-1", targetPixel: 1024) == nil)
        #expect(loader.states == statesBeforeClear, "清理只作用于磁盘层，卡片状态一点都不该动（R18）")
        #expect(!loader.isClearingCache, "清完要把「正在清理…」放掉")
    }
}
