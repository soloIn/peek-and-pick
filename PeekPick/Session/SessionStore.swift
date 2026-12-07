import Combine
import Foundation
import os
import PeekPickCore

/// 会话的唯一所有者：呈现时机、跨轮续接、超时、抢占、收口都从这里过。
///
/// 两条不变式撑起整个设计：
/// 1. **屏幕只在两种时候非空**：存在挂起句柄的会话，或刚交回「需要下一批」、正在等下一轮的会话
///    （后者没有句柄）。所以「快捷指令取批次失败、用户随后自己点开 App」不会看到一张活着的
///    僵尸选择器，R14 自动成立。
/// 2. **挂起句柄是一次性的**：恢复前先置空，双恢复就是不可能而非「很少发生」；
///    外层再包一层取消处理，补上「至少恢复一次」的另一半。
@MainActor
final class SessionStore: ObservableObject {

    // MARK: - 对外类型

    /// 一次调用带进来的东西。候选项已在意图层完成分类。
    struct BatchRequest: Sendable {
        var candidates: [PreviewCandidate]
        /// 空串表示首次调用。
        var sessionIdentifier: String
        var hasMore: Bool
        var title: String?

        init(candidates: [PreviewCandidate], sessionIdentifier: String, hasMore: Bool, title: String?) {
            self.candidates = candidates
            self.sessionIdentifier = sessionIdentifier
            self.hasMore = hasMore
            self.title = title
        }
    }

    enum InstallResult: Sendable, Equatable {
        /// 会话已进表、已有挂起句柄，视图此刻就能读到它。调用方随后去请求前台。
        case presenting(token: UUID)
        /// 不需要呈现选择器，立刻就是这个结果。
        case immediate(PickOutcome)
    }

    /// 视图渲染用的只读快照。
    struct Presented: Identifiable, Sendable, Equatable {
        let sessionKey: String
        let candidates: [PreviewCandidate]
        let hasMore: Bool
        let title: String?
        /// 最近一张候选的序号（0-based）。滚到尾部状态卡时它停住不变。
        let focusedIndex: Int
        /// 焦点是否落在尾部状态卡上。决定续加载后落在哪里。
        let isOnTailCard: Bool
        /// 已经返回「需要下一批」，正在等调用方带着同一标识再来一次。
        ///
        /// 这一态没有挂起句柄，但界面必须留着：调用方那一侧要跑完取图、解析、再调用，
        /// 这段时间在真机上是肉眼可见的几秒。收成空态就是「滑到末尾，整屏突然白了」。
        let isAwaitingNextBatch: Bool

        var id: String { sessionKey }
        var loadedCount: Int { candidates.count }
        var currentOrdinal: Int? { candidates.isEmpty ? nil : focusedIndex + 1 }
    }

    // MARK: - 内部状态

    private struct Session {
        var key: String
        var candidates: [PreviewCandidate]
        /// 最近一批在 `candidates` 里的起点，用于算批次内序号。
        var batchStart: Int
        var focusedIndex: Int
        var isOnTailCard: Bool
        var hasMore: Bool
        var title: String?
        var pending: PendingSelection?
        /// 已交回「需要下一批」、正等下一轮调用。与 `pending` 互斥地决定屏幕是否留着。
        var isAwaitingNextBatch = false
    }

    private var sessions: [String: Session] = [:]
    private var pendingIndex: [UUID: PendingSelection] = [:]
    private var pendingOrder: [UUID] = []
    private var inactivityTask: Task<Void, Never>?

    /// 视图正在渲染的快照。没有挂起会话时是 `nil`（= 空态）。
    @Published private(set) var presented: Presented?

    /// 每次「真正开了一轮新会话」就自增。
    ///
    /// 视图靠它决定要不要把上一轮的位图丢掉。不能用 `presented?.sessionKey` 的变化来判断：
    /// 续加载会经过 `A -> nil -> A`，按「变了就丢」的写法，用户滑到末尾自动加载回来时
    /// 整屏都要重下——而这正是他现在最常走的一条路。换代际只在 `installFresh` 里发生，
    /// 续加载（`resume`）不动它。
    @Published private(set) var sessionGeneration = 0

    /// 终态收口之后由 App 层挂上：把前台交还快捷指令。
    ///
    /// 这里只留一个可注入的出口，不直接碰 UIKit——单测跑在宿主 App 里，
    /// 真跳一次会真的把快捷指令拉到前台，测试会互相打断。
    var handBack: (@MainActor () -> Void)?

    /// 收口到交还之间的空档。存在的理由是顺序：`perform()` 得先返回、结果先落到
    /// 快捷指令手上，然后才该抢前台。反过来的话，用户已经在别处了，结果还没交出去。
    var handbackGrace: Duration = .milliseconds(320)

    /// 正在等交还。空态据此换成「正在返回快捷指令…」，而不是给一个「选完了吗」的疑问句。
    @Published private(set) var isHandingBack = false

    private var handbackTask: Task<Void, Never>?

    /// 前台无交互多久收口。KTD11：不抄 mac 的 600 秒——它必须短于 `perform()` 的实际预算。
    ///
    /// 真机实测把 25 秒打掉了：看一张照片超过 25 秒是常态，而超时表现为「浏览到一半
    /// 界面突然消失、快捷指令那一侧拿到取消」。先放宽到 120 秒，等 U1 量出 iOS 到底
    /// 给 `continueInForeground` 多长时间再定值——如果打断仍稳定出现在 30 秒附近，
    /// 那说明掐断来自系统预算而不是这张表，值再大也没用。
    var idleTimeout: Duration = .seconds(120)

    /// 计时器只在「已在台前、且用户没在确认屏上」时才走。
    ///
    /// 少了前一个条件就是 KTD11 说反了：安装发生在 `continueInForeground` 之前，
    /// 用户还停在系统确认弹窗上，那段时间不是「前台无交互」，不该被计入预算。
    private var isForegroundActive = false
    /// 确认屏盖住卡片流时挂起：用户正在看放大的那一张，这不是「无交互」。
    private var isIdleSuspended = false

    init() {}

    /// 进程内唯一实例。App 启动与意图拿到的是同一个对象——冷启动时意图会早于任何视图跑起来，
    /// 这是唯一可靠的注入点（U3）。
    static let shared = SessionStore()

    // MARK: - 安装批次

    /// 装会话。**必须在请求转入前台之前调用**（KTD3）：根视图在前台上台那一刻就会求值，
    /// 会话晚一步进表，首帧就必然先闪一下空态。
    func install(_ request: BatchRequest) -> InstallResult {
        // 每次调用都留一条：真机上「被打断」到底是新调用没来、还是来了又退出，
        // 只能靠 install 与 settle 的配对看出缺口。
        PickerLog.logger(.session).notice(
            "install count=\(request.candidates.count, privacy: .public) hasMore=\(request.hasMore, privacy: .public) session=\(PickerLog.shortID(request.sessionIdentifier), privacy: .public)"
        )
        // 新一批进来意味着屏幕重新开始：上一轮的确认屏挂起状态不能带进来，
        // 否则计时器会被永久挂住，这一批就再也不会超时。
        isIdleSuspended = false
        // 上一轮刚收口、正要交还前台，而调用方已经又来了（续加载）：交还作废，
        // 否则用户会被送到快捷指令，下一刻又被拉回来。
        cancelHandback()
        if request.sessionIdentifier.isEmpty {
            return installFresh(request)
        }
        return resume(request)
    }

    private func installFresh(_ request: BatchRequest) -> InstallResult {
        guard !request.candidates.isEmpty else {
            let outcome = PickOutcome.cancelled(.emptyInitialBatch)
            PickerLog.logger(.session).notice("\(PickerLog.describe(outcome), privacy: .public)")
            return .immediate(outcome)
        }
        // 顺序不能反：先把旧会话收口成「被抢占」，再装新的。反了旧调用的句柄会泄漏，
        // 快捷指令就永久转圈。
        settleEverySession(reason: .superseded)
        // 换轮信号放在建会话之前：视图收到它就该把上一轮的位图清掉，而首帧此刻还读不到新会话。
        sessionGeneration += 1
        let key = UUID().uuidString
        var session = Session(
            key: key,
            candidates: request.candidates,
            batchStart: 0,
            focusedIndex: 0,
            isOnTailCard: false,
            hasMore: request.hasMore,
            title: request.title,
            pending: nil
        )
        let token = makePending(for: &session)
        sessions[key] = session
        present(session)
        return .presenting(token: token)
    }

    private func resume(_ request: BatchRequest) -> InstallResult {
        guard var session = sessions[request.sessionIdentifier] else {
            // 认不出的标识：静默取消，不重新弹窗、不从第 1 项重开（R13、AE11）。
            PickerLog.logger(.session).notice(
                "\(PickerLog.describe(.cancelled(.unknownSession)), privacy: .public) id=\(PickerLog.shortID(request.sessionIdentifier), privacy: .public)"
            )
            return .immediate(.cancelled(.unknownSession))
        }
        // 同一会话被再次调用，而上一轮还挂着：先恢复旧句柄，否则那个 perform() 永不返回。
        if session.pending != nil {
            resolvePending(&session, with: .cancelled(.superseded))
        }
        // 下一批到了：不再是「等」，回到有句柄的正常态（界面从转圈切回新卡）。
        session.isAwaitingNextBatch = false
        session.title = request.title ?? session.title
        if request.candidates.isEmpty {
            // 空批次即视为已无更多，已加载的卡片一律保留（R10a、AE10）。
            session.hasMore = false
        } else {
            let previousCount = session.candidates.count
            session.candidates.append(contentsOf: request.candidates.enumerated().map { offset, candidate in
                candidate.rebased(to: previousCount + offset + 1)
            })
            session.batchStart = previousCount
            session.hasMore = request.hasMore
            if session.isOnTailCard {
                // 用户是站在尾部状态卡上按的按钮：落回同一张卡会看不出加载发生过。
                session.focusedIndex = previousCount
                session.isOnTailCard = false
            }
        }
        let token = makePending(for: &session)
        sessions[session.key] = session
        present(session)
        return .presenting(token: token)
    }

    // MARK: - 等待与收口

    /// 挂起等待用户在视图上的决定。任何分支都恰好返回一次。
    func waitForSelection(token: UUID) async -> PickOutcome {
        guard let pending = pendingIndex[token] else {
            return .cancelled(.noPresenter)
        }
        PickerLog.logger(.session).info(
            "wait start id=\(PickerLog.shortID(pending.sessionKey), privacy: .public)"
        )
        // 收口可能早于挂接：转后台、重复调用、前台请求失败都会抢在 wait 之前。
        // 已收口的结果必须留给后来挂接的那一方，不能退化成「无呈现方」。
        if let settled = pending.settledOutcome {
            retirePending(token)
            return settled
        }
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending.attach(continuation)
            }
        } onCancel: {
            // intent 任务被取消（用户停掉快捷指令、系统掐断）：走同一条收口函数，
            // 否则句柄留在表里，点下去已经没人接收。
            //
            // 这条日志要和 `scene background` 分开看：两者都会收口成 systemCancelled，
            // 但一个是我们自己的 scenePhase 策略，另一个是系统收走了这条 Intent 的
            // 执行权——只有后者才意味着「一个调用活不了那么久」。
            Task { @MainActor [weak self] in
                PickerLog.logger(.session).notice(
                    "wait cancelled by task cancellation id=\(PickerLog.shortID(pending.sessionKey), privacy: .public)"
                )
                _ = self?.settleAsCancelled(token: token, reason: .systemCancelled)
            }
        }
        retirePending(token)
        return outcome
    }

    /// 选中第 `index` 项（0-based，全会话累计）。
    @discardableResult
    func settleAsPicked(token: UUID, index: Int) -> Bool {
        guard let session = session(for: token), session.candidates.indices.contains(index) else {
            return false
        }
        let selection = PickedSelection(
            candidate: session.candidates[index],
            index: index,
            batchStart: session.batchStart
        )
        return finish(token: token, with: .picked(selection), removeSession: true)
    }

    /// 取消收口。原因随结果一起带回去（KTD11）。
    @discardableResult
    func settleAsCancelled(token: UUID, reason: PickCancelReason) -> Bool {
        return finish(token: token, with: .cancelled(reason), removeSession: true)
    }

    /// 滑到尾部状态卡：返回会话标识，会话本身留着（候选、批次起点、停留位置），
    /// 只清挂起句柄、把屏幕留在「等下一批」——下一轮还能从原位续上。
    @discardableResult
    func settleAsNeedsMore(token: UUID) -> Bool {
        guard let session = session(for: token) else { return false }
        return finish(token: token, with: .needsMore(sessionID: session.key), removeSession: false)
    }

    // MARK: - 用户活动

    /// 选中第 `index` 项。视图只认「当前挂起的那个会话」，不必持有令牌。
    ///
    /// 连点两次天然只算一次：第一次已经把挂起句柄恢复掉，第二次找不到可恢复的句柄。
    @discardableResult
    func pick(candidateIndex: Int) -> Bool {
        guard let token = currentToken() else { return false }
        return settleAsPicked(token: token, index: candidateIndex)
    }

    /// 尾部续加载。与 `pick` 同一层保护：第二次触发无效。
    @discardableResult
    func requestMoreFromTail() -> Bool {
        guard let token = currentToken() else { return false }
        return settleAsNeedsMore(token: token)
    }

    /// 顶栏的取消。
    ///
    /// 两种时机的语义不同：有句柄时是「这次调用取消」；没有句柄（正在等下一批）时是
    /// 「这个会话不要了」——调用方稍后带着同一标识回来，会按未知会话被静默拒绝，
    /// 而不是把用户扔回一张转圈的卡上。
    func cancelByUser() {
        if let key = awaitingSessionKey() {
            PickerLog.logger(.session).notice(
                "cancel while awaiting next batch id=\(PickerLog.shortID(key), privacy: .public)"
            )
            dropSession(key)
            scheduleHandback()
            return
        }
        settleCurrent(reason: .userCancelled)
    }

    /// 用户在界面上有动作：重置无交互计时。
    func noteInteraction() {
        guard presented != nil else { return }
        restartInactivityTimer()
    }

    /// 焦点变化。视图在滚动落定时报上来，用于续加载后的落点与位置指示。
    func updateFocus(candidateIndex: Int?, isOnTailCard: Bool) {
        guard let key = presented?.sessionKey, var session = sessions[key] else { return }
        if let candidateIndex, session.candidates.indices.contains(candidateIndex) {
            session.focusedIndex = candidateIndex
            session.isOnTailCard = false
        } else if isOnTailCard {
            session.isOnTailCard = true
        }
        sessions[key] = session
        present(session)
        restartInactivityTimer()
    }

    /// App 转入后台即收口（R2a）。挂起的进程里定时器不会推进，等它没有意义。
    func applicationDidEnterBackground() {
        PickerLog.logger(.session).notice("scene background -> settle")
        isForegroundActive = false
        // 等下一批时退到后台：调用方那一侧多半已经断了，留着会话就是养一个僵尸选择器。
        // 这一路不排交还——用户已经自己离开，再打开快捷指令就是替用户做主了。
        if let key = awaitingSessionKey() {
            dropSession(key)
            return
        }
        settleCurrent(reason: .systemCancelled)
    }

    /// 上前台。**这才是「前台无交互」计时的起点**（KTD11）：安装发生在
    /// `continueInForeground` 之前，用户还停在系统确认弹窗上，那段时间不是无交互。
    func applicationDidBecomeActive() {
        PickerLog.logger(.session).notice("scene active")
        isForegroundActive = true
        restartInactivityTimer()
    }

    /// 离开前台。只停表，不收口——收口由 `applicationDidEnterBackground` 负责。
    func applicationWillResignActive() {
        isForegroundActive = false
        stopInactivityTimer()
    }

    /// 确认屏盖住卡片流时挂起计时：用户正在看放大的那一张，这不是「无交互」。
    func suspendIdleTimer() {
        isIdleSuspended = true
        stopInactivityTimer()
    }

    /// 确认屏退场：恢复计时。
    func resumeIdleTimer() {
        isIdleSuspended = false
        restartInactivityTimer()
    }

    /// 收口的统一出口。
    func settleCurrent(reason: PickCancelReason) {
        guard let token = currentToken() else { return }
        settleAsCancelled(token: token, reason: reason)
    }

    // MARK: - 内部

    private func session(for token: UUID) -> Session? {
        guard let key = pendingIndex[token]?.sessionKey else { return nil }
        return sessions[key]
    }

    private func currentToken() -> UUID? {
        pendingIndex.first(where: { !$0.value.isResolved })?.key
    }

    private func makePending(for session: inout Session) -> UUID {
        let pending = PendingSelection(sessionKey: session.key)
        session.pending = pending
        pendingIndex[pending.token] = pending
        pendingOrder.append(pending.token)
        prunePendingsIfNeeded()
        return pending.token
    }

    /// 等它的那一方已经拿到结果，这份记录才可以退场。
    private func retirePending(_ token: UUID) {
        pendingIndex.removeValue(forKey: token)
        pendingOrder.removeAll { $0 == token }
    }

    /// 已收口的句柄要留到被消费为止，所以按上限淘汰而不是立刻删：留一点余量，
    /// 既不会无界增长，也不会在「收口早于挂接」的竞态里把结果丢掉。
    private func prunePendingsIfNeeded(limit: Int = 16) {
        guard pendingOrder.count > limit else { return }
        var remaining = pendingOrder.count
        for token in pendingOrder where remaining > limit / 2 {
            guard let pending = pendingIndex[token], pending.isResolved else { continue }
            pendingIndex.removeValue(forKey: token)
            pendingOrder.removeAll { $0 == token }
            remaining -= 1
        }
    }

    private func resolvePending(_ session: inout Session, with outcome: PickOutcome) {
        guard let pending = session.pending else { return }
        _ = pending.resolve(outcome)
        session.pending = nil
    }

    /// 会话被收掉之后，屏幕必须立刻回到空态：`presented` 是「屏幕该归谁」的镜像。
    ///
    /// 两种收口分岔在这里，而且必须分：
    /// - **终态**（选中 / 取消）→ 这一轮彻底结束，屏幕交出，随后把前台还给快捷指令；
    /// - **需要下一批** → 会话留着，屏幕也留着：调用方正在取下一批，那几秒里用户
    ///   应该看着尾部那张「正在加载下一批…」，而不是看着整屏突然变白。
    private func finish(token: UUID, with outcome: PickOutcome, removeSession: Bool) -> Bool {
        guard let pending = pendingIndex[token],
              var session = sessions[pending.sessionKey] else { return false }
        guard pending.resolve(outcome) else { return false }
        PickerLog.logger(.session).notice(
            "\(PickerLog.describe(outcome), privacy: .public) id=\(PickerLog.shortID(session.key), privacy: .public)"
        )
        session.pending = nil
        if removeSession {
            sessions.removeValue(forKey: session.key)
            present(nil)
            scheduleHandback()
        } else {
            session.isAwaitingNextBatch = true
            sessions[session.key] = session
            present(session)
        }
        return true
    }

    private func settleEverySession(reason: PickCancelReason) {
        for key in Array(sessions.keys) {
            guard var session = sessions[key] else { continue }
            // 还在等下一批的那个会话没有句柄可恢复，但它同样属于「上一轮」，一并清掉：
            // 留下的后果是「等下一批」的判定命中了陈旧会话，退后台时扔掉的是错的会话。
            if let pending = session.pending {
                _ = pending.resolve(.cancelled(reason))
                session.pending = nil
            }
            sessions.removeValue(forKey: key)
        }
        present(nil)
    }

    private func present(_ session: Session?) {
        guard let session, session.pending != nil || session.isAwaitingNextBatch else {
            presented = nil
            stopInactivityTimer()
            return
        }
        presented = Presented(
            sessionKey: session.key,
            candidates: session.candidates,
            hasMore: session.hasMore,
            title: session.title,
            focusedIndex: session.focusedIndex,
            isOnTailCard: session.isOnTailCard,
            isAwaitingNextBatch: session.isAwaitingNextBatch
        )
        restartInactivityTimer()
    }

    /// 正在等下一批的那个会话（最多一个：它没有句柄，新的调用会把旧的一并收口）。
    private func awaitingSessionKey() -> String? {
        sessions.first(where: { $0.value.pending == nil && $0.value.isAwaitingNextBatch })?.key
    }

    private func dropSession(_ key: String) {
        sessions.removeValue(forKey: key)
        present(nil)
    }

    // MARK: - 交还前台

    /// 终态收口之后把前台还给快捷指令。
    ///
    /// 这一步系统不会替我们做：intent 被拉到前台之后，`perform()` 返回时系统交回的是
    /// **控制权**，屏幕仍留在本 App（快捷指令在后台继续跑）。不主动走，用户就停在
    /// 空态上，看起来像整个流程卡死——「选中了却没回快捷指令」真正的成因在这里，
    /// 不在返回结果上。
    private func scheduleHandback() {
        handbackTask?.cancel()
        isHandingBack = true
        let grace = handbackGrace
        handbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self else { return }
            self.handbackTask = nil
            guard let handBack = self.handBack else {
                self.isHandingBack = false
                return
            }
            // 先喊再落旗：落旗会立刻把空态切回「在快捷指令中调用…」，
            // 而这一帧正是用户看着屏幕等跳转的那一帧。
            handBack()
            self.isHandingBack = false
        }
    }

    private func cancelHandback() {
        guard handbackTask != nil || isHandingBack else { return }
        handbackTask?.cancel()
        handbackTask = nil
        isHandingBack = false
    }

    private func restartInactivityTimer() {
        stopInactivityTimer()
        // 三个前置条件缺一不可：已在台前、用户没停在确认屏上、这一轮有东西可等。
        // 最后一条：等下一批时有句柄已经没了，走表只会量一段时间后对着空会话收口。
        guard isForegroundActive, !isIdleSuspended, let presented, !presented.isAwaitingNextBatch else { return }
        let timeout = idleTimeout
        // 每次翻页都会重装，所以这条会跟着用户的手势刷屏；它存在的意义是与
        // `settle cancelled` 的时间戳相减，看超时到底是这张表还是系统预算。
        PickerLog.logger(.session).info(
            "idle timer armed timeout=\(timeout.components.seconds, privacy: .public)s"
        )
        inactivityTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            guard let self, self.presented != nil else { return }
            self.settleCurrent(reason: .timedOut)
        }
    }

    private func stopInactivityTimer() {
        inactivityTask?.cancel()
        inactivityTask = nil
    }
}

/// 一次性挂起句柄。恢复前先置空，所以双恢复不可能发生；
/// 结果可以被先设置、后挂接（resolve 早于 attach），两半都不丢。
@MainActor
final class PendingSelection {
    let token = UUID()
    let sessionKey: String

    private var continuation: CheckedContinuation<PickOutcome, Never>?
    private(set) var isResolved = false
    private(set) var settledOutcome: PickOutcome?

    init(sessionKey: String) {
        self.sessionKey = sessionKey
    }

    /// 返回 true 表示这次调用真的完成了恢复。
    func resolve(_ outcome: PickOutcome) -> Bool {
        guard !isResolved else { return false }
        isResolved = true
        settledOutcome = outcome
        if let continuation {
            self.continuation = nil
            continuation.resume(returning: outcome)
        }
        return true
    }

    func attach(_ continuation: CheckedContinuation<PickOutcome, Never>) {
        if let settledOutcome {
            continuation.resume(returning: settledOutcome)
        } else {
            self.continuation = continuation
        }
    }
}
