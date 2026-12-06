import Testing
@testable import PeekPick

@Suite("骨架")
struct SmokeTests {
    @Test("工程能编译并被测试目标看到")
    func projectLoads() {
        #expect(Bool(true))
    }
}
