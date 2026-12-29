import Foundation
import Testing

@testable import PeekPickCore

// MARK: - 台架

private func makeTemporaryRoot() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("peekpick-disk-cache-tests", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
}

private func versionDirectory(in root: URL) -> URL {
    root.appendingPathComponent(DiskCacheFormat.directoryName, isDirectory: true)
}

/// 目录里所有条目文件（`<摘要>.bin`）。
private func entryFiles(in root: URL) -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: versionDirectory(in: root).path)) ?? []
    return names
        .filter { $0.hasSuffix(".bin") }
        .sorted()
        .map { versionDirectory(in: root).appendingPathComponent($0) }
}

private func byteCount(of url: URL) -> Int {
    (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
}

private func byteCount(ofDirectory url: URL) -> Int {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
    return names.reduce(0) { $0 + byteCount(of: url.appendingPathComponent($1)) }
}

/// 一条条目的总字节数：固定头 17 + MIME 的 UTF-8 长度 + 体长。
private func entrySize(body: Int, mime: String) -> Int {
    17 + mime.utf8.count + body
}

// MARK: - 存取

@Suite("磁盘缓存")
struct DiskImageCacheTests {

    @Test("预算就是 500MB，写死在一个地方而非常量各处自算")
    func budgetIsDeclaredOnce() {
        #expect(DiskCacheBudget.standardBytes == 500 * 1024 * 1024)
        // 与内存层的 90MB 是两个量纲，不该被谁顺手改齐。
        #expect(ImageCacheBudget.standardBytes == 90 * 1024 * 1024)
        #expect(ImageCacheBudget.standard.countLimit == 64)
    }

    @Test("新实例从同一目录读回上一个实例写的条目")
    func survivesAcrossInstances() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data(repeating: 0xAB, count: 1200)

        let writer = DiskImageCache(directory: root)
        await writer.put(
            DiskCacheEntry(bytes: bytes, kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "photo-1"
        )

        // 模拟下一次唤醒：全新实例，目录还是那一个。
        let reader = DiskImageCache(directory: root)
        let entry = await reader.entry(for: "photo-1", targetPixel: 1024)
        #expect(entry?.bytes == bytes)
        #expect(entry?.kind == .image)
        #expect(entry?.mime == "image/jpeg")
        #expect(entry?.targetPixel == 1024)
    }

    @Test("同一标识在不同目标像素下是两条，互不覆盖")
    func targetPixelSeparatesEntries() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)

        let small = Data(repeating: 0x01, count: 300)
        let large = Data(repeating: 0x02, count: 900)
        await cache.put(
            DiskCacheEntry(bytes: small, kind: .image, mime: "image/jpeg", targetPixel: 375),
            for: "photo-1"
        )
        await cache.put(
            DiskCacheEntry(bytes: large, kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "photo-1"
        )

        #expect(await cache.entry(for: "photo-1", targetPixel: 375)?.bytes == small)
        #expect(await cache.entry(for: "photo-1", targetPixel: 1024)?.bytes == large)
        #expect(entryFiles(in: root).count == 2)
    }

    @Test("非图片载荷与图片混在同一本账上")
    func payloadAndImageShareOneAccount() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)

        let image = Data(repeating: 0x11, count: 400)
        let payload = Data(repeating: 0x22, count: 600)
        await cache.put(
            DiskCacheEntry(bytes: image, kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "photo"
        )
        await cache.put(
            DiskCacheEntry(bytes: payload, kind: .payload, mime: "video/mp4", targetPixel: 1024),
            for: "clip"
        )

        let expected = entrySize(body: 400, mime: "image/jpeg") + entrySize(body: 600, mime: "video/mp4")
        #expect(await cache.rescan() == expected)
        #expect(await cache.entry(for: "clip", targetPixel: 1024)?.kind == .payload)
        #expect(await cache.entry(for: "clip", targetPixel: 1024)?.mime == "video/mp4")
    }

    // MARK: 淘汰

    @Test("写入超过预算时按写入顺序淘汰，图片与载荷不分池")
    func evictsInWriteOrder() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mime = "video/mp4"
        let one = entrySize(body: 400, mime: mime)
        // 正好三条的空间。
        let cache = DiskImageCache(directory: root, budget: one * 3)

        // 交替写图片与载荷：分池的话「图片那条最老」不会被优先扔掉。
        let kinds: [DiskCacheKind] = [.image, .payload, .image, .payload, .image]
        for (index, kind) in kinds.enumerated() {
            await cache.put(
                DiskCacheEntry(
                    bytes: Data(repeating: UInt8(index), count: 400),
                    kind: kind,
                    mime: mime,
                    targetPixel: 1024
                ),
                for: "item-\(index)"
            )
        }

        let total = await cache.rescan() ?? -1
        #expect(total <= one * 3, "总量不该超过上限")
        #expect(total > 0)
        #expect(await cache.entry(for: "item-0", targetPixel: 1024) == nil, "最早写入的先走")
        #expect(await cache.entry(for: "item-4", targetPixel: 1024) != nil, "刚写的那条必须留着")
    }

    @Test("超出上限时淘汰到低水位以下，为后续写入留出缓冲")
    func evictsDownToLowWatermark() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mime = "video/mp4"
        let one = entrySize(body: 400, mime: mime)
        // 预算 10 条（默认低水位 85% = 8.5 条 -> 淘汰到 8 条）。
        let cache = DiskImageCache(directory: root, budget: one * 10)

        for index in 0..<11 {
            await cache.put(
                DiskCacheEntry(
                    bytes: Data(repeating: UInt8(index), count: 400),
                    kind: .payload,
                    mime: mime,
                    targetPixel: 1024
                ),
                for: "item-\(index)"
            )
        }

        let total = await cache.rescan() ?? -1
        #expect(total == one * 8, "一次淘汰应当降到低水位以下，而不是刚压到预算线就停")
        #expect(await cache.entry(for: "item-0", targetPixel: 1024) == nil)
        #expect(await cache.entry(for: "item-2", targetPixel: 1024) == nil)
        #expect(await cache.entry(for: "item-3", targetPixel: 1024) != nil)
    }

    @Test("同一标识重写：只剩一条，占用不重复计入，位置排到队尾")
    func rewriteReplacesAndMovesToTail() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mime = "video/mp4"
        let one = entrySize(body: 400, mime: mime)
        let cache = DiskImageCache(directory: root, budget: one * 2, lowWatermark: one * 2)

        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 1, count: 400), kind: .payload, mime: mime, targetPixel: 1024),
            for: "a"
        )
        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 2, count: 400), kind: .payload, mime: mime, targetPixel: 1024),
            for: "b"
        )

        let rewritten = Data(repeating: 9, count: 400)
        await cache.put(
            DiskCacheEntry(bytes: rewritten, kind: .payload, mime: mime, targetPixel: 1024),
            for: "a"
        )

        #expect(await cache.entry(for: "a", targetPixel: 1024)?.bytes == rewritten)
        #expect(await cache.rescan() == one * 2, "重写不该重复计入")
        #expect(entryFiles(in: root).count == 2)

        // 再写一条：该被淘汰的是 b，因为 a 刚被重写过。
        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 3, count: 400), kind: .payload, mime: mime, targetPixel: 1024),
            for: "c"
        )
        #expect(await cache.entry(for: "b", targetPixel: 1024) == nil, "b 才是最早写入的")
        #expect(await cache.entry(for: "a", targetPixel: 1024) != nil)
        #expect(await cache.entry(for: "c", targetPixel: 1024) != nil)
    }

    @Test("单条超过上限：不落盘，已有条目一条都不少")
    func oversizedEntryIsSkipped() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let mime = "video/mp4"
        let kept = entrySize(body: 300, mime: mime)
        let cache = DiskImageCache(directory: root, budget: kept + 10)

        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 1, count: 300), kind: .payload, mime: mime, targetPixel: 1024),
            for: "keep"
        )
        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 2, count: 4000), kind: .payload, mime: mime, targetPixel: 1024),
            for: "huge"
        )

        #expect(await cache.entry(for: "huge", targetPixel: 1024) == nil)
        #expect(await cache.entry(for: "keep", targetPixel: 1024) != nil, "不为写它而清空全部")
        #expect(await cache.rescan() == kept)
    }

    // MARK: 坏条目

    @Test("截断的条目读回 nil，文件被删掉")
    func truncatedEntryIsDeleted() async throws {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)
        await cache.put(
            DiskCacheEntry(
                bytes: Data(repeating: 0x7F, count: 900),
                kind: .image,
                mime: "image/jpeg",
                targetPixel: 1024
            ),
            for: "photo-1"
        )

        let file = try #require(entryFiles(in: root).first)
        let full = try Data(contentsOf: file)
        try full.dropLast(120).write(to: file)

        #expect(await cache.entry(for: "photo-1", targetPixel: 1024) == nil, "半张图不能当命中")
        #expect(!FileManager.default.fileExists(atPath: file.path), "坏条目要删掉，不能反复踩")
        #expect(await cache.rescan() == 0)
    }

    @Test("版本不符的条目读回 nil 并被删掉")
    func staleFormatVersionIsDeleted() async throws {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)
        await cache.put(
            DiskCacheEntry(
                bytes: Data(repeating: 0x33, count: 500),
                kind: .image,
                mime: "image/jpeg",
                targetPixel: 1024
            ),
            for: "photo-1"
        )

        let file = try #require(entryFiles(in: root).first)
        var patched = try Data(contentsOf: file)
        // 头里的版本在偏移 4，两字节大端：改成 99。
        patched[4] = 0x00
        patched[5] = 0x63
        try patched.write(to: file)

        #expect(await cache.entry(for: "photo-1", targetPixel: 1024) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("魔数被打乱的条目读回 nil 并被删掉")
    func corruptedMagicIsDeleted() async throws {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)
        await cache.put(
            DiskCacheEntry(
                bytes: Data([0x01, 0x02, 0x03]),
                kind: .payload,
                mime: "video/mp4",
                targetPixel: 1024
            ),
            for: "clip-1"
        )

        let file = try #require(entryFiles(in: root).first)
        var patched = try Data(contentsOf: file)
        patched[0] = 0xFF
        try patched.write(to: file)

        #expect(await cache.entry(for: "clip-1", targetPixel: 1024) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: 退化

    @Test("目录不可用：写入不抛、读取一律 miss、占用为 nil")
    func unusableDirectoryDegrades() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        // 把根目录本身做成一个文件：版本子目录就建不出来了。
        // 全新环境下父目录还不存在，createFile 会静默失败，所以先建出父目录并确认文件建成。
        try? FileManager.default.createDirectory(
            at: root.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        #expect(FileManager.default.createFile(atPath: root.path, contents: Data([0x00])))

        let cache = DiskImageCache(directory: root)
        await cache.put(
            DiskCacheEntry(bytes: Data([1, 2, 3]), kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "x"
        )

        #expect(await cache.entry(for: "x", targetPixel: 1024) == nil)
        // nil 与「占用是 0」是两件事：前者该显示「缓存不可用」，后者该显示 0 并禁用按钮。
        #expect(await cache.rescan() == nil)
        await cache.clear()
    }

    // MARK: 目录起停

    @Test("版本目录换过之后，旧目录整棵被删、新目录为空")
    func staleVersionDirectoryIsPurged() async {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = root.appendingPathComponent("v0", isDirectory: true)
        try? FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try? Data(repeating: 0, count: 100).write(to: stale.appendingPathComponent("old.bin"))

        let cache = DiskImageCache(directory: root)
        // 起停发生在第一次用到时，构造本身不碰磁盘。
        #expect(await cache.rescan() == 0)

        #expect(!FileManager.default.fileExists(atPath: stale.path), "旧版本目录不做迁移")
        #expect(FileManager.default.fileExists(atPath: versionDirectory(in: root).path))
    }

    @Test("目录里的非条目文件被清掉，也不计入占用")
    func strayFilesAreRemoved() async throws {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)
        // 先把版本目录建出来。
        #expect(await cache.rescan() == 0)

        let stray = versionDirectory(in: root).appendingPathComponent("peekpick-\(UUID().uuidString).tmp")
        try Data(repeating: 5, count: 700).write(to: stray)

        // 上一次写盘中断留下的东西会在下一次枚举时被发现。
        #expect(await cache.rescan() == 0, "残留文件不算占用")
        #expect(!FileManager.default.fileExists(atPath: stray.path))
    }

    @Test("外部清空目录后 rescan 归零，clear 之后也是零")
    func rescanAndClearTrackTheDirectory() async throws {
        let root = makeTemporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = DiskImageCache(directory: root)

        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 1, count: 400), kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "a"
        )
        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 2, count: 500), kind: .payload, mime: "video/mp4", targetPixel: 1024),
            for: "b"
        )

        let accounted = await cache.rescan() ?? -1
        #expect(accounted > 0)
        #expect(accounted == byteCount(ofDirectory: versionDirectory(in: root)), "占用要与目录里各文件之和一致")

        // 系统把 Caches 清了。
        let dir = versionDirectory(in: root)
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }

        #expect(await cache.rescan() == 0)
        #expect(await cache.entry(for: "a", targetPixel: 1024) == nil)

        await cache.put(
            DiskCacheEntry(bytes: Data(repeating: 3, count: 200), kind: .image, mime: "image/jpeg", targetPixel: 1024),
            for: "c"
        )
        #expect((await cache.rescan() ?? 0) > 0)
        await cache.clear()
        #expect(await cache.rescan() == 0)
        #expect(byteCount(ofDirectory: versionDirectory(in: root)) == 0)
    }
}
