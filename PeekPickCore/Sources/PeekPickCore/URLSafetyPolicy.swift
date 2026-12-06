import Foundation

/// 远程内容的安全闸门。候选 URL 由调用方给出，来源不可知，所以每次请求前都要过。
///
/// 拦的是「本机与链路本地」这一类地址：它们让一个外部提供的 URL 变成对用户自己设备的探测。
/// **不拦私有网段**——用户自己的局域网壁纸服务就要靠它（U2 的测试场景明确要求）。
public struct URLSafetyPolicy: Sendable {

    public enum Rejection: Sendable, Equatable {
        case unsupportedScheme
        case missingHost
        case userinfoPresent
        case loopbackHost
        case linkLocalHost
        case unspecifiedHost
        case insecureDowngrade
    }

    public enum Verdict: Sendable, Equatable {
        case allowed
        case rejected(Rejection)

        public var isAllowed: Bool {
            if case .allowed = self { return true }
            return false
        }
    }

    public static let `default` = URLSafetyPolicy()

    public init() {}

    /// 首次请求的校验。
    public func validate(_ url: URL) -> Verdict {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return .rejected(.unsupportedScheme)
        }
        if url.user != nil || url.password != nil {
            return .rejected(.userinfoPresent)
        }
        guard let host = url.host, !host.isEmpty else {
            return .rejected(.missingHost)
        }
        return Self.validateHost(host)
    }

    /// 重定向的校验。除目标自身要合法，还不许从 https 掉到 http。
    public func validateRedirect(from source: URL, to target: URL) -> Verdict {
        if source.scheme?.lowercased() == "https", target.scheme?.lowercased() == "http" {
            return .rejected(.insecureDowngrade)
        }
        return validate(target)
    }

    /// 图片解码前的纵深防御：重定向链上每一跳都要过。
    public func validateRedirectChain(from source: URL, through targets: [URL]) -> Verdict {
        var current = source
        for target in targets {
            let verdict = validateRedirect(from: current, to: target)
            guard verdict.isAllowed else { return verdict }
            current = target
        }
        return .allowed
    }

    // MARK: - Host checks

    static func validateHost(_ rawHost: String) -> Verdict {
        var host = rawHost.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // 结尾的点是同一个主机：`localhost.` 仍然是本机。
        while host.hasSuffix(".") { host = String(host.dropLast()) }
        guard !host.isEmpty else { return .rejected(.missingHost) }

        if host == "localhost" || host.hasSuffix(".localhost") {
            return .rejected(.loopbackHost)
        }

        if host.contains(":") {
            return validateIPv6(host)
        }
        if let address = parseIPv4(host) {
            return validateIPv4(address)
        }
        // 不是 IP 字面量就是一个域名，交给系统解析。不拦私有网段。
        return .allowed
    }

    private static func validateIPv4(_ address: UInt32) -> Verdict {
        if address == 0 { return .rejected(.unspecifiedHost) }
        if address >> 24 == 127 { return .rejected(.loopbackHost) }
        if address >> 16 == 0xA9FE { return .rejected(.linkLocalHost) }   // 169.254.0.0/16
        return .allowed
    }

    private static func validateIPv6(_ host: String) -> Verdict {
        // 点分尾巴必须先折算成最后两组，再统一判地址：`::0.0.0.1` 就是 `::1`。
        // 早先在这里直接对尾巴调 validateIPv4，等于拿「IPv4 0.0.0.1 不是回环」去回答
        // 「整条 v6 是不是回环」，同一地址换个写法就绕过了闸门。
        guard let normalized = foldEmbeddedIPv4(host) else { return .rejected(.missingHost) }
        // 判的是地址而不是写法：`::1`、`0::1`、`00::1`、`::0:1` 是同一个地址，
        // 只认字面量就会留下一条能探测本机的旁路。
        guard let groups = expandIPv6(normalized) else { return .rejected(.missingHost) }

        if groups.allSatisfy({ $0 == 0 }) {
            return .rejected(.unspecifiedHost)
        }
        if groups.dropLast().allSatisfy({ $0 == 0 }), groups[7] == 1 {
            return .rejected(.loopbackHost)
        }
        // ::ffff:7f00:1 这种十六进制写的 IPv4 映射同样是回环，低 32 位当 v4 再判一次。
        if groups[0...4].allSatisfy({ $0 == 0 }), groups[5] == 0 || groups[5] == 0xFFFF {
            let mapped = (UInt32(groups[6]) << 16) | UInt32(groups[7])
            if mapped != 0 { return validateIPv4(mapped) }
        }
        if groups[0] & 0xFFC0 == 0xFE80 { return .rejected(.linkLocalHost) }   // fe80::/10
        if groups[0] & 0xFF00 == 0xFF00 { return .rejected(.linkLocalHost) }   // ff00::/8 组播
        return .allowed
    }

    /// 把内嵌 IPv4 的点分尾巴折算成最后两组十六进制：`::ffff:127.0.0.1` -> `::ffff:7f00:1`。
    /// 认不出来的尾巴返回 `nil`——判不出地址时不能当 `allowed`。
    static func foldEmbeddedIPv4(_ host: String) -> String? {
        guard let lastColon = host.lastIndex(of: ":") else { return host }
        let tail = String(host[host.index(after: lastColon)...])
        guard tail.contains(".") else { return host }
        guard let address = parseIPv4(tail) else { return nil }
        let high = String(address >> 16, radix: 16)
        let low = String(address & 0xFFFF, radix: 16)
        return "\(host[..<lastColon]):\(high):\(low)"
    }

    /// 把任意合法 v6 文本展开成固定的八组：`::` 压缩、前导零、大小写都在这里归一。
    /// 认不出来就返回 `nil`——判不出地址时不能当 `allowed`。
    static func expandIPv6(_ host: String) -> [UInt16]? {
        let halves = host.components(separatedBy: "::")
        guard halves.count <= 2 else { return nil }
        let parts: [String]
        if halves.count == 1 {
            parts = halves[0].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        } else {
            let left = halves[0].isEmpty
                ? []
                : halves[0].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            let right = halves[1].isEmpty
                ? []
                : halves[1].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            guard left.count + right.count <= 8 else { return nil }
            parts = left + Array(repeating: "0", count: 8 - left.count - right.count) + right
        }
        guard parts.count == 8 else { return nil }
        var values: [UInt16] = []
        values.reserveCapacity(8)
        for part in parts {
            guard let value = UInt16(part, radix: 16) else { return nil }
            values.append(value)
        }
        return values
    }

    /// 按 inet_aton 的规则解析，这样 `0177.0.0.1`、`0x7f.0.0.1`、`2130706433` 都归到同一个地址。
    static func parseIPv4(_ text: String) -> UInt32? {
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else { return nil }
        var values: [UInt32] = []
        values.reserveCapacity(parts.count)
        for part in parts {
            guard let value = parseIPv4Component(String(part)) else { return nil }
            values.append(value)
        }
        var result: UInt32 = 0
        let lastIndex = values.count - 1
        for (index, value) in values.enumerated() {
            if index == lastIndex {
                let bytesRemaining = 4 - index
                let ceiling: UInt32 = bytesRemaining >= 4 ? UInt32.max : (UInt32(1) << (8 * UInt32(bytesRemaining))) - 1
                guard value <= ceiling else { return nil }
                result |= value
            } else {
                guard value <= 0xFF else { return nil }
                result |= value << (8 * UInt32(3 - index))
            }
        }
        return result
    }

    private static func parseIPv4Component(_ component: String) -> UInt32? {
        guard !component.isEmpty else { return nil }
        let lower = component.lowercased()
        if lower.hasPrefix("0x") {
            let digits = String(lower.dropFirst(2))
            return digits.isEmpty ? 0 : UInt32(digits, radix: 16)
        }
        if lower.count > 1, lower.hasPrefix("0") {
            return UInt32(lower.dropFirst(), radix: 8)
        }
        return UInt32(lower, radix: 10)
    }
}
