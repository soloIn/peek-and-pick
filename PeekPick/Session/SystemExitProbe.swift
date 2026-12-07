#if DEBUG
import Foundation

/// 真机实验：终态之后我们一个像素都不占，看系统会不会替我们把前台还给发起方。
///
/// 为什么只能靠试：`AppIntents` 公开的只有「进前台」那半边（`continueInForeground`），
/// 没有「还回去」的 API，所以「退场」如果会发生，动手的只能是系统——`perform()` 返回后
/// 把它拉起来的那块界面收掉。文档没写这件事，模拟器也复现不了（没有进程来接手），
/// 只能上真机量一次。
///
/// 探针自己不下结论，只记两个事实：屏幕腾空之后，app 是在 2 秒内被转入后台（系统接管了），
/// 还是原地留在台前（没接管）。判定写成一行 `probe verdict=...`，看日志就能读到。
///
/// 开关存 `UserDefaults` 而不是只认启动参数：从快捷指令发起时 app 由系统拉起，
/// 进程参数里根本没有我们的 flag，只认参数会让这个开关在真机上永远读成 false。
/// 所以用 Xcode 带参数 Run 一次把开关写进盘，之后系统怎么拉起都读得到。
@MainActor
enum SystemExitProbe {

    private static let defaultsKey = "com.peekpick.debug.systemExitProbe"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: defaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// 把启动参数转成持久开关。只能在 `App.init` 里调一次。
    static func syncLaunchArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-exitProbeSystem") { isEnabled = true }
        if arguments.contains("-exitProbeSystemOff") { isEnabled = false }
    }

    private static var watchdog: Task<Void, Never>?
    private static var armed = false

    /// 等系统动作的窗口。默认 2 秒：短到用户不会在这段时间里自己上滑离开，
    /// 长到系统收界面的那一下一定落在里面。可改是为了让单测不必真等两秒。
    static var waitTimeout: Duration = .seconds(2)

    /// 最近一次判定。探针只把它写进日志，留着这份是为了让单测能验证
    /// 「判定真的会发生」——一条永远不出现的结论等于没做实验。
    private(set) static var lastVerdict: String?

    /// 界面已经腾空、一个像素都不占，开始等系统动作。
    static func arm() {
        watchdog?.cancel()
        armed = true
        lastVerdict = nil
        PickerLog.logger(.session).notice("probe armed: ui released, waiting for system")
        watchdog = Task { @MainActor in
            try? await Task.sleep(for: waitTimeout)
            guard !Task.isCancelled, armed else { return }
            finish(with: "systemDidNotTakeOver")
        }
    }

    /// 探针期间转入后台 = 系统把我们收走了。用户刚点完第二下卡片，两秒内自己上滑的可能性很小，
    /// 所以这条日志基本可以直接当结论读。
    static func noteBackgrounded() {
        guard armed else { return }
        finish(with: "systemTookOver")
    }

    /// 新一轮调用到来：这一轮谈不上「被接管」——调用方还在等我们，是我们又被用了。
    static func noteNewRound() {
        guard armed else { return }
        finish(with: "systemReused")
    }

    /// 单测与开关切换时复位，避免上一条表的看门狗把结论写进下一条表。
    static func reset() {
        armed = false
        watchdog?.cancel()
        watchdog = nil
    }

    private static func finish(with verdict: String) {
        armed = false
        watchdog?.cancel()
        watchdog = nil
        lastVerdict = verdict
        PickerLog.logger(.session).notice(
            "probe verdict=\(verdict, privacy: .public)"
        )
    }
}
#endif
