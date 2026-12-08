import Foundation

/// 一个候选项。只有两种形态：远程图片 URL、纯文本。绝不读本地文件（R3、R4）。
public struct PreviewCandidate: Sendable, Hashable, Identifiable {

    public enum Kind: Sendable, Hashable {
        case remoteImage(URL)
        case text
    }

    /// 全会话内的稳定标识，等于构造时给的序号。滚动位置绑定它，续加载追加后既有项不变。
    public let id: Int
    /// 调用方原样传进来的字符串，逐字节保留。
    public let rawValue: String
    public let kind: Kind
    /// 展示名称。调用方没给、或给的是空白串，都是 `nil`——两者同义，
    /// 且都不回退成 URL 尾段（R5）。
    public let title: String?
    /// 透传标识。缺失或空白时回退为候选项原文（R5）。
    public let passthroughID: String
    /// 缓存标识。只用于判定本地缓存是否命中，绝不随结果回传（R1、R3）。
    ///
    /// 这里留成可选，是因为按位置装配的长度不齐要在 `SessionStore.install` 一次性拒绝整批（R15），
    /// 而不是在这里逐项静默丢弃。缺了标识的候选项不进管线。
    public let cacheIdentity: String?

    public init(
        id: Int,
        rawValue: String,
        kind: Kind,
        title: String?,
        passthroughID: String,
        cacheIdentity: String?
    ) {
        self.id = id
        self.rawValue = rawValue
        self.kind = kind
        self.title = title
        self.passthroughID = passthroughID
        self.cacheIdentity = cacheIdentity
    }

    public var remoteURL: URL? {
        if case .remoteImage(let url) = kind { return url }
        return nil
    }

    public var isText: Bool {
        if case .text = kind { return true }
        return false
    }

    /// 追加批次时重编序号。会话表掌握全会话的累计数，批次自带的是局部的。
    public func rebased(to newID: Int) -> PreviewCandidate {
        PreviewCandidate(
            id: newID,
            rawValue: rawValue,
            kind: kind,
            title: title,
            passthroughID: passthroughID,
            cacheIdentity: cacheIdentity
        )
    }

    /// 分类规则：含任何空白字符即判文本；否则要能解析成 http/https URL 且通过安全校验。
    /// 判定为文本的项按原文呈现，绝不尝试读取本地内容——`file:///...` 正是落到这一支（AE4）。
    public static func classify(_ raw: String, policy: URLSafetyPolicy = .default) -> Kind {
        if raw.contains(where: \.isWhitespace) { return .text }
        guard let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false,
              policy.validate(url).isAllowed
        else { return .text }
        return .remoteImage(url)
    }

    /// 空白串与缺失同义，都不产生名称。
    static func normalizedTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func normalizedPassthrough(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : raw
    }
}

// MARK: - 成批构造

public enum CandidateBatch {

    /// 名称、透传标识、缓存标识与候选项按位置一对一；短于候选列表就视为缺失，长于则多余部分忽略。
    /// 不因长度不齐而整体失败（R5、U4）；长度不齐要在台上之前就被拒绝（R15）。
    public static func build(
        rawItems: [String],
        titles: [String] = [],
        passthroughIDs: [String] = [],
        cacheIdentities: [String] = [],
        startingOrdinal: Int = 1,
        policy: URLSafetyPolicy = .default
    ) -> [PreviewCandidate] {
        rawItems.enumerated().map { offset, raw in
            let title = offset < titles.count ? PreviewCandidate.normalizedTitle(titles[offset]) : nil
            let declaredPassthrough = offset < passthroughIDs.count ? passthroughIDs[offset] : nil
            return PreviewCandidate(
                id: startingOrdinal + offset,
                rawValue: raw,
                kind: PreviewCandidate.classify(raw, policy: policy),
                title: title,
                passthroughID: PreviewCandidate.normalizedPassthrough(declaredPassthrough, fallback: raw),
                cacheIdentity: offset < cacheIdentities.count ? cacheIdentities[offset] : nil
            )
        }
    }
}

// MARK: - 朗读标签

extension PreviewCandidate {

    /// 标签是纯函数、可测、可本地化：名称、序号、位置三个要素都在这里拼好，视图只负责挂上去（R15）。
    /// 文案在调用点本地化，核心不持有资源包。
    public func accessibilityLabel(position: Int, total: Int) -> String {
        let subject: String
        if let title {
            subject = title
        } else if isText {
            subject = Self.snippet(of: rawValue)
        } else {
            subject = "图片"
        }
        return "\(subject)，第 \(position) 项，共 \(total) 项"
    }

    /// 纯文本卡片在朗读里给出开头一小段，比整段原文更可用。
    static func snippet(of raw: String, limit: Int = 40) -> String {
        let collapsed = raw
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        guard collapsed.count > limit else { return collapsed }
        return String(collapsed.prefix(limit)) + "…"
    }
}
