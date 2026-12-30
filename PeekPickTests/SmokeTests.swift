import PeekPickCore
import Testing
@testable import PeekPick

@MainActor
@Suite("骨架", .serialized)
struct SmokeTests {

    /// 这条以前是 `#expect(Bool(true))`——语法上有断言，语义上什么都没有，
    /// 被测代码怎么坏它都通过，只在测试计数里多一层假保障。
    /// 换成两条真能失败的事实：编译可见性由「文件在 target 里」保证，不必用断言再说一遍。
    @Test("测试目标能看到 App 与核心的公开类型")
    func moduleIsReachable() {
        #expect(SessionStore().presented == nil, "没有会话时不该有呈现")
        #expect(CandidateBatch.build(rawItems: []).isEmpty, "空输入应当产出空批次")
    }
}
