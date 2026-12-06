import Foundation
import Testing
@testable import PeekPickCore

/// 重定向校验：这条规则的全部价值就是「外部给的 `https` 不能把你拽回明文或本机」，
/// 而它只有生产调用方、没有任何一条构造 source/target 组合的用例，
/// 于是把 `insecureDowngrade` 改成只校验 target，整个测试面仍然全绿。
@Suite("重定向校验")
struct URLSafetyRedirectTests {

    private let policy = URLSafetyPolicy.default

    private func verdict(from source: String, to target: String) -> URLSafetyPolicy.Verdict {
        policy.validateRedirect(from: URL(string: source)!, to: URL(string: target)!)
    }

    @Test(
        "同协议同主机放行",
        arguments: [
            ("https://example.com/a.jpg", "https://cdn.example.com/b.jpg"),
            ("http://192.168.1.10/a.jpg", "http://192.168.1.11/b.jpg"),
        ]
    )
    func sameSchemeAllowed(source: String, target: String) {
        #expect(verdict(from: source, to: target).isAllowed, "\(source) -> \(target)")
    }

    @Test("http 升到 https 放行")
    func upgradeAllowed() {
        #expect(verdict(from: "http://example.com/a", to: "https://example.com/b").isAllowed)
    }

    @Test("https 降级到 http 被拦，且降级优先于目标自身是否合法")
    func downgradeRejected() {
        #expect(verdict(from: "https://example.com/a", to: "http://example.com/b") == .rejected(.insecureDowngrade))
        // 目标本身就是本机：报的必须是 downgrade，而不是 loopbackHost——
        // 这样「先把 https 拽到 http」这件事本身不会被误读成一个次要问题。
        #expect(
            verdict(from: "https://example.com/a", to: "http://127.0.0.1/b") == .rejected(.insecureDowngrade),
            "降级判定必须先于目标主机判定"
        )
    }

    @Test(
        "目标自身不合法时按目标的原因拦下",
        arguments: [
            ("https://example.com/a", "https://localhost/b", URLSafetyPolicy.Rejection.loopbackHost),
            ("https://example.com/a", "https://127.0.0.1/b", URLSafetyPolicy.Rejection.loopbackHost),
            ("https://example.com/a", "https://[0::1]/b", URLSafetyPolicy.Rejection.loopbackHost),
            ("https://example.com/a", "https://169.254.1.1/b", URLSafetyPolicy.Rejection.linkLocalHost),
            ("https://example.com/a", "file:///etc/passwd", URLSafetyPolicy.Rejection.unsupportedScheme),
            ("https://user:pass@example.com/a", "https://user:pass@example.com/b", URLSafetyPolicy.Rejection.userinfoPresent),
        ]
    )
    func targetRejectionSurfaces(source: String, target: String, rejection: URLSafetyPolicy.Rejection) {
        #expect(verdict(from: source, to: target) == .rejected(rejection), "\(target)")
    }

    /// 逐跳累积：第几跳被拦下，就报第几跳的原因。下载器自己按跳调用，这条只钉住语义。
    @Test("多跳里任何一跳被拦就整体不放行")
    func chainStopsAtFirstRejection() {
        #expect(policy.validateRedirectChain(from: URL(string: "https://a.com/1")!, through: []).isAllowed)
        #expect(
            policy.validateRedirectChain(
                from: URL(string: "https://a.com/1")!,
                through: [URL(string: "https://b.com/2")!, URL(string: "https://c.com/3")!]
            ).isAllowed
        )
        #expect(
            policy.validateRedirectChain(
                from: URL(string: "https://a.com/1")!,
                through: [URL(string: "https://b.com/2")!, URL(string: "http://c.com/3")!]
            ) == .rejected(.insecureDowngrade),
            "第二跳降级必须在第二跳被拦，而不是等到末尾"
        )
    }
}
