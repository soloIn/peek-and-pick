import CryptoKit
import Foundation

/// 磁盘缓存的预算。
///
/// 图片与非图片载荷共用这一个上限、同一条写入顺序（R11）：调用方按批写入、按批读取，
/// 分池会让「这一批还留不留」取决于另一类的写入量。
public enum DiskCacheBudget {
    /// 500MB，按条目文件的字节数记账，不另扣头。
    public static let standardBytes = 500 * 1024 * 1024
}

/// 条目格式的版本。
///
/// 降采样口径或编码容器一变就要加一：目录名跟着换、旧目录整棵删除，不做迁移（R10）。
/// 它同时写在目录名与条目头里，所以「换了版本却读到了旧条目」这种事在两层都被挡住。
public enum DiskCacheFormat {
    public static let version: UInt16 = 1
    public static var directoryName: String { "v\(version)" }
}

/// 条目装的是什么。图片走编码图，其余原样存载荷（R8）。
public enum DiskCacheKind: UInt8, Sendable, Equatable {
    case image = 1
    case payload = 2
}

/// 从磁盘读回或写入的一条。
public struct DiskCacheEntry: Sendable, Equatable {
    /// 图片是降采样后的编码字节（JPEG / PNG），载荷是原始字节。
    public let bytes: Data
    public let kind: DiskCacheKind
    public let mime: String
    public let targetPixel: Int

    public init(bytes: Data, kind: DiskCacheKind, mime: String, targetPixel: Int) {
        self.bytes = bytes
        self.kind = kind
        self.mime = mime
        self.targetPixel = targetPixel
    }
}

/// 跨会话的磁盘缓存：按缓存标识存取字节，单一预算、先写入先删除。
///
/// 它只管「字节在不在、还装得下吗」，不解释内容、不碰位图——那个边界属于 `ImagePipeline`。
/// 所有失败都退化成 miss：读不到就是没有，写不进就是没写，一个都不上抛（KTD2）。
public actor DiskImageCache {

    private struct Record {
        let bytes: Int
        let createdAt: Date
        /// 同一次枚举内的时间可能撞在一起（同一毫秒写入两条），靠它把顺序钉死。
        let sequence: UInt64
    }

    private struct ScannedEntry: Sendable {
        let name: String
        let bytes: Int
        let createdAt: Date
    }

    private struct ScanResult: Sendable {
        let isUsable: Bool
        let entries: [ScannedEntry]
    }

    private let rootDirectory: URL
    /// 当前版本的目录。旧版本的兄弟目录在第一次使用时整棵删掉。
    private let directory: URL
    public let budget: Int
    /// 触发淘汰后的低水位线：一次淘汰到该水位之下，避免稳态下每次写入都全表重排。
    private let lowWatermark: Int

    private var records: [String: Record] = [:]
    private var totalBytes = 0
    private var sequence: UInt64 = 0
    /// 目录建不出或读不了时为 false：此后读一律 miss、写一律按未落盘处理。
    private var isUsable = false
    private var didLoad = false
    /// 进行中的加载/重扫任务：并发唤醒合并到同一个扫描任务上，不重复扫盘。
    private var scanTask: Task<Int?, Never>?

    /// `directory` 是**根**目录，版本子目录由这一层自己起停；测试传临时目录即可。
    public init(
        directory: URL? = nil,
        budget: Int = DiskCacheBudget.standardBytes,
        lowWatermark: Int? = nil
    ) {
        let root = directory ?? Self.defaultRootDirectory()
        self.rootDirectory = root
        self.directory = root.appendingPathComponent(DiskCacheFormat.directoryName, isDirectory: true)
        let clampedBudget = max(budget, 1)
        self.budget = clampedBudget
        let defaultLowWatermark = max(clampedBudget * 85 / 100, 1)
        self.lowWatermark = min(max(lowWatermark ?? defaultLowWatermark, 1), clampedBudget)
    }

    // MARK: 读

    /// 按缓存标识与目标像素取一条。损坏、截断、版本不符都当作没有，并顺手删掉（R9）。
    public func entry(for identity: String, targetPixel: Int) async -> DiskCacheEntry? {
        await loadIfNeeded()
        guard isUsable else { return nil }
        let pixel = max(targetPixel, 1)
        let name = Self.fileName(identity: identity, targetPixel: pixel)
        let url = directory.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            // 文件不在了（多半是系统清过 Caches）：把账抹平，别让占用一直虚高。
            dropRecord(name)
            return nil
        }
        guard let header = Self.decodeHeader(data), header.targetPixel == pixel else {
            removeEntry(name)
            return nil
        }
        return DiskCacheEntry(
            bytes: data.subdata(in: header.bodyOffset..<data.count),
            kind: header.kind,
            mime: header.mime,
            targetPixel: header.targetPixel
        )
    }

    // MARK: 写

    /// 落一条。写不进、单条超上限、目录不可用都只是「没落盘」，不抛（KTD2、R12）。
    public func put(_ entry: DiskCacheEntry, for identity: String) async {
        await loadIfNeeded()
        guard isUsable else { return }
        let pixel = max(entry.targetPixel, 1)
        let normalized = DiskCacheEntry(
            bytes: entry.bytes,
            kind: entry.kind,
            mime: entry.mime,
            targetPixel: pixel
        )
        let payload = Self.encodeEntry(normalized)
        // 单条就超上限：这条不写，也不为了写它去清空全部（R12）。
        guard payload.count <= budget else { return }

        let name = Self.fileName(identity: identity, targetPixel: pixel)
        do {
            // 原子写：Foundation 自己写临时文件再替换，进程中途被挂起时要么是旧的完整版、
            // 要么不存在，不会留下半条能命中的文件。
            try payload.write(to: directory.appendingPathComponent(name), options: .atomic)
        } catch {
            return
        }
        // 重写换掉了文件本身，创建时间随之更新，这一条自然排到队尾。
        record(name, bytes: payload.count, createdAt: Date())
    }

    // MARK: 起停

    /// 重新枚举目录。系统可能在后台把 Caches 清掉，空态出现与回到前台时用它对齐。
    /// 并发调用共享同一次扫描，避免一次唤醒触发多次全盘枚举。
    public func rescan() async -> Int? {
        if let scanTask {
            return await scanTask.value
        }
        didLoad = false
        return await runScan()
    }

    /// 清空磁盘层。调用方只清这一层，内存层归管线管（R18）。
    public func clear() async {
        await loadIfNeeded()
        guard isUsable else { return }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? []
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        records.removeAll()
        totalBytes = 0
    }

    // MARK: 目录

    private static func defaultRootDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("peekpick-disk-cache", isDirectory: true)
    }

    /// 第一次用到时枚举一次目录，此后占用与淘汰都不扫盘（KTD3）。
    private func loadIfNeeded() async {
        if let scanTask {
            _ = await scanTask.value
            return
        }
        guard !didLoad else { return }
        _ = await runScan()
    }

    private func runScan() async -> Int? {
        let root = rootDirectory
        let dir = directory
        let task = Task<Int?, Never> { [weak self] in
            let result = await Self.scanDirectory(rootDirectory: root, directory: dir)
            guard let self else { return nil }
            return await self.applyScanResult(result)
        }
        scanTask = task
        return await task.value
    }

    private func applyScanResult(_ result: ScanResult) -> Int? {
        scanTask = nil
        didLoad = true
        isUsable = result.isUsable
        guard result.isUsable else {
            records.removeAll()
            totalBytes = 0
            return nil
        }
        records.removeAll()
        totalBytes = 0
        for item in result.entries {
            sequence &+= 1
            records[item.name] = Record(
                bytes: item.bytes,
                createdAt: item.createdAt,
                sequence: sequence
            )
            totalBytes += item.bytes
        }
        evictIfNeeded()
        return totalBytes
    }

    /// 在全局并发执行器上完成目录起停与批量属性读取，不阻塞 `DiskImageCache` actor。
    private nonisolated static func scanDirectory(rootDirectory: URL, directory: URL) async -> ScanResult {
        let fileManager = FileManager.default

        // 起停：别的版本目录整棵删掉。它只可能出自我们自己，不做迁移。
        let siblings = (try? fileManager.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        let current = directory.lastPathComponent
        for url in siblings where url.lastPathComponent != current {
            try? fileManager.removeItem(at: url)
        }

        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return ScanResult(isUsable: false, entries: [])
        }
        guard fileManager.isReadableFile(atPath: directory.path) else {
            return ScanResult(isUsable: false, entries: [])
        }

        let keys: Set<URLResourceKey> = [.fileSizeKey, .creationDateKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        ) else {
            return ScanResult(isUsable: false, entries: [])
        }

        var entries: [ScannedEntry] = []
        entries.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            // 只认 `<摘要>.bin`：上次写盘留下的临时文件、别的东西都删掉，也不计入占用。
            guard isEntryFileName(name) else {
                try? fileManager.removeItem(at: url)
                continue
            }
            let values = try? url.resourceValues(forKeys: keys)
            entries.append(ScannedEntry(
                name: name,
                bytes: values?.fileSize ?? 0,
                createdAt: values?.creationDate ?? values?.contentModificationDate ?? .distantPast
            ))
        }
        return ScanResult(isUsable: true, entries: entries)
    }

    // MARK: 记账

    private func record(_ name: String, bytes: Int, createdAt: Date) {
        if let existing = records[name] {
            totalBytes -= existing.bytes
        }
        sequence &+= 1
        records[name] = Record(bytes: bytes, createdAt: createdAt, sequence: sequence)
        totalBytes += bytes
        evictIfNeeded()
    }

    /// 先写入先删除。图片与载荷在同一条队列里，不按类型分池，也不看过时间（R11、R13）。
    /// 超出 `budget` 时淘汰到 `lowWatermark` 以下，避免稳态下每次写入都触发全表排序。
    private func evictIfNeeded() {
        guard totalBytes > budget else { return }
        let ordered = records.sorted { lhs, rhs in
            if lhs.value.createdAt != rhs.value.createdAt {
                return lhs.value.createdAt < rhs.value.createdAt
            }
            return lhs.value.sequence < rhs.value.sequence
        }
        for (name, record) in ordered where totalBytes > lowWatermark {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            records[name] = nil
            totalBytes -= record.bytes
        }
    }

    /// 只抹账目，不动文件——用在「文件本来就不在了」那条路上。
    private func dropRecord(_ name: String) {
        guard let record = records[name] else { return }
        records[name] = nil
        totalBytes -= record.bytes
    }

    private func removeEntry(_ name: String) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        dropRecord(name)
    }

    // MARK: 条目格式

    private struct Header {
        let kind: DiskCacheKind
        let targetPixel: Int
        let mime: String
        let bodyOffset: Int
        let bodyLength: Int
    }

    private static let magic: [UInt8] = [0x50, 0x4B, 0x44, 0x43]  // "PKDC"
    /// magic(4) + 版本(2) + 类型(1) + 目标像素(4) + MIME 长度(2) + 体长(4)
    private static let fixedHeaderBytes = 17

    /// 文件名是标识与像素的摘要。
    ///
    /// 必须用密码学哈希：`Hasher` 按进程随机加盐，重启后同一标识会落到不同文件，
    /// 那等于缓存永不命中——而且错得很安静，只会表现为「跨会话好像没生效」。
    private static func fileName(identity: String, targetPixel: Int) -> String {
        var material = Data(identity.utf8)
        // 分隔一下：否则「ab」+ 1 与「a」+ 0x0062 之类的拼接会撞进同一个摘要输入。
        material.append(0x00)
        material.append(UInt8((targetPixel >> 24) & 0xFF))
        material.append(UInt8((targetPixel >> 16) & 0xFF))
        material.append(UInt8((targetPixel >> 8) & 0xFF))
        material.append(UInt8(targetPixel & 0xFF))
        let digest = SHA256.hash(data: material)
        return digest.map { String(format: "%02x", $0) }.joined() + ".bin"
    }

    private static func isEntryFileName(_ name: String) -> Bool {
        // SHA-256 的十六进制是 64 位，加上扩展名。
        guard name.count == 68, name.hasSuffix(".bin") else { return false }
        return name.dropLast(4).allSatisfy(\.isHexDigit)
    }

    private static func encodeEntry(_ entry: DiskCacheEntry) -> Data {
        let mimeBytes = Array(entry.mime.utf8)
        var out = Data(capacity: fixedHeaderBytes + mimeBytes.count + entry.bytes.count)
        out.append(contentsOf: magic)
        appendBigEndian(DiskCacheFormat.version, to: &out)
        out.append(entry.kind.rawValue)
        appendBigEndian(UInt32(clamping: entry.targetPixel), to: &out)
        appendBigEndian(UInt16(clamping: mimeBytes.count), to: &out)
        appendBigEndian(UInt32(clamping: entry.bytes.count), to: &out)
        out.append(contentsOf: mimeBytes)
        out.append(entry.bytes)
        return out
    }

    /// 校验魔数、版本、类型与体长；体长必须与文件实际大小严丝合缝。
    /// 把它写成「至少这么长」会放行一次写盘中断留下的尾巴——那种文件解出来是半张图。
    private static func decodeHeader(_ data: Data) -> Header? {
        guard data.count >= fixedHeaderBytes else { return nil }
        return data.withUnsafeBytes { raw -> Header? in
            guard raw[0] == magic[0], raw[1] == magic[1],
                  raw[2] == magic[2], raw[3] == magic[3]
            else { return nil }
            guard UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt16.self))
                    == DiskCacheFormat.version
            else { return nil }
            guard let kind = DiskCacheKind(rawValue: raw[6]) else { return nil }
            let pixel = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 7, as: UInt32.self)))
            let mimeLength = Int(UInt16(bigEndian: raw.loadUnaligned(fromByteOffset: 11, as: UInt16.self)))
            let bodyLength = Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: 13, as: UInt32.self)))
            let bodyOffset = fixedHeaderBytes + mimeLength
            guard raw.count == bodyOffset + bodyLength else { return nil }
            let mime = String(
                decoding: UnsafeRawBufferPointer(rebasing: raw[fixedHeaderBytes..<bodyOffset]),
                as: UTF8.self
            )
            return Header(
                kind: kind,
                targetPixel: pixel,
                mime: mime,
                bodyOffset: bodyOffset,
                bodyLength: bodyLength
            )
        }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
    }
}
