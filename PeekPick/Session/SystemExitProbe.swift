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
/// 侧载 ipa 更是连一次带参数的 Run 都没有，所以**未设置时默认开着**（DEBUG 且不是
/// UI 测试启动）——否则这个探针在它唯一有意义的场合里永远读不到。
@MainActor
enum SystemExitProbe {

    private static let defaultsKey = "com.peekpick.debug.systemExitProbe"

    static var isEnabled: Bool {
        get {
            if let stored = UserDefaults.standard.object(forKey: defaultsKey) as? Bool {
                return stored
            }
            // 没设置过：DEBUG 版默认开，但 UI 测试那一路必须保持原样——
            // 「两次点按要看到收尾话」这条断言在探针模式下必然不成立。
            return !ProcessInfo.processInfo.arguments.contains {
                $0.hasPrefix("-uiTestSeed")
            }
        }
        set { UserDefaults.standard.set(newValue, forKey: defaultsKey) }
    }

    /// 把启动参数转成持久开关。只能在 `App.init` 里调一次。
    static func syncLaunchArguments() {
        let arguments = ProcessInfo.processInfo.arguments
        let isSeededUITest = arguments.contains { $0.hasPrefix("-uiTestSeed") }
        if arguments.contains("-exitProbeSystem") {
            isEnabled = true
        } else if arguments.contains("-exitProbeSystemOff") || isSeededUITest {
            // seed 启动一律关掉探针：上一条 UI 测试可能把开关留在盘上，
            // 而「两次点按要看到收尾话」那条断言在探针模式下必然不成立。
            isEnabled = false
        }
    }

    private static var watchdog: Task<Void, Never>?
    private static var armed = false
    /// 判定出来时通知一次，让手机屏幕上直接出现结论——侧载的包看不了 Console，
    /// 「把判定读出来」这件事只能落在界面上。
    private static var onVerdict: ((String) -> Void)?

    /// 等系统动作的窗口。默认 2 秒：短到用户不会在这段时间里自己上滑离开，
    /// 长到系统收界面的那一下一定落在里面。可改是为了让单测不必真等两秒。
    static var waitTimeout: Duration = .seconds(2)

    /// 最近一次判定。探针只把它写进日志，留着这份是为了让单测能验证
    /// 「判定真的会发生」——一条永远不出现的结论等于没做实验。
    private(set) static var lastVerdict: String?

    /// 界面已经腾空、一个像素都不占，开始等系统动作。
    static func arm(onVerdict handler: ((String) -> Void)? = nil) {
        watchdog?.cancel()
        armed = true
        lastVerdict = nil
        onVerdict = handler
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
        onVerdict = nil
    }

    /// 屏幕上那一句。日志留英文 verdict，界面说人话——结论是拿在手上读的。
    static func displayText(for verdict: String) -> String {
        switch verdict {
        case "systemTookOver": "探针：系统接管了，已退回发起方"
        case "systemDidNotTakeOver": "探针：2 秒内没被收走，接管的不是系统"
        case "systemReused": "探针：调用方又调了一轮，这一轮不算结论"
        default: "探针：\(verdict)"
        }
    }

    private static func finish(with verdict: String) {
        armed = false
        watchdog?.cancel()
        watchdog = nil
        lastVerdict = verdict
        let handler = onVerdict
        onVerdict = nil
        PickerLog.logger(.session).notice(
            "probe verdict=\(verdict, privacy: .public)"
        )
        handler?(verdict)
    }
}
#endif
