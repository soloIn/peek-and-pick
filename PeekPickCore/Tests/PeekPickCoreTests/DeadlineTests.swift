import Foundation
import Testing

@testable import PeekPickCore

@Suite("超时闸门")
struct DeadlineTests {

    /// 这条是 #20 的反向证据：旧实现用任务组赛跑，超时子任务抛出后作用域仍要等
    /// 那个不响应取消的子任务结束，于是这个用例会一直挂着。
    @Test("到点就返回，即使操作永不结束")
    func returnsAtDeadlineEvenIfOperationHangs() async {
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await withDeadline(.milliseconds(150)) { () -> Int in
            // 模拟「回调一去不回」：比上限长得多，且不检查取消。
            try? await Task.sleep(for: .seconds(600))
            return 42
        }
        let elapsed = clock.now - start

        #expect(outcome == nil, "到点应当判为没有结果")
        #expect(elapsed < .seconds(5), "不该等到那个挂住的操作结束，实测 \(elapsed)")
    }

    @Test("操作先完成时立刻拿到它的值，不必等满超时")
    func valueWinsBeforeDeadline() async {
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await withDeadline(.seconds(30)) { 7 }
        let elapsed = clock.now - start

        #expect(outcome == 7)
        #expect(elapsed < .seconds(5), "值先到就该立刻返回，实测 \(elapsed)")
    }

    /// 结算先于等待是真实时序：操作可能在 `wait()` 挂上之前就结束了。
    /// 闸门若不把结果存下来，这次等待会永久挂死。
    @Test("结算早于等待时，等待方仍然拿到值")
    func settleBeforeWaitStillDelivers() async {
        let gate = RaceGate<Int>()
        gate.settle(11)
        let value = await gate.wait()

        #expect(value == 11)
    }

    @Test("先到者说了算，后到的结算被丢弃")
    func firstSettlementWins() async {
        let gate = RaceGate<Int>()
        gate.settle(1)
        gate.settle(2)
        let value = await gate.wait()

        #expect(value == 1)
    }
}
