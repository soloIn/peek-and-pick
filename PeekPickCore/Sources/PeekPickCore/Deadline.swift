import Foundation

/// 给一个「不响应取消」的异步操作套上硬上限。
///
/// 这里不能用 `withThrowingTaskGroup` 来赛跑：作用域退出前必须等所有子任务结束，
/// 而系统回调式的 `await`（比如 QuickLook 的缩略图生成）不理会取消，于是「到点返回」
/// 实际变成「到点开始等」——注释里要防的那个失败模式原样保留。
///
/// 所以真正的等待对象被放进非结构化任务：到点就返回，那个任务自己留在后台结束，
/// 结果往一个已经关闭的闸门里塞，丢掉即可。
public func withDeadline<Value: Sendable>(
    _ timeout: Duration,
    operation: @escaping @Sendable () async -> Value
) async -> Value? {
    let gate = RaceGate<Value>()
    let work = Task {
        let value = await operation()
        gate.settle(value)
    }
    let timer = Task {
        try? await Task.sleep(for: timeout)
        gate.settle(nil)
    }
    let outcome = await gate.wait()
    // 只取消、不等待：真挂住的那个任务不该再拖住调用方。
    work.cancel()
    timer.cancel()
    return outcome
}

/// 一次性闸门：第一个到达的结算生效，后到的全部丢弃。
///
/// 用锁而不是 actor：`wait()` 必须在锁外让出，否则结算方永远拿不到锁。
final class RaceGate<Value: Sendable>: @unchecked Sendable {

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value?, Never>?
    private var isSettled = false
    private var stored: Value?

    func settle(_ value: Value?) {
        lock.lock()
        guard !isSettled else {
            lock.unlock()
            return
        }
        isSettled = true
        stored = value
        let waiter = continuation
        continuation = nil
        lock.unlock()
        waiter?.resume(returning: value)
    }

    func wait() async -> Value? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isSettled {
                // 结算先于等待：把已经存下的结果直接交回去，别把这次等待挂死。
                let value = stored
                lock.unlock()
                continuation.resume(returning: value)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}
