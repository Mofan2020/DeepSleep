//
//  SleepController.swift
//  Deep Sleep
//
//  应用的核心状态机：把「用户手动选择」+「自动化规则」两种意图合并成
//  实际要持有的 assertion 集合，再分别通过本地 IOKit 或特权助手落实。
//

import Foundation
import IOKit.pwr_mgt
import Combine

/// 助手状态机。
enum HelperState: Equatable {
    case unknown
    case notInstalled
    case installedNotRunning(String)
    case ready(version: Int)
    case versionMismatch(helper: Int, app: Int)
    case failed(String)

    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }

    var title: String {
        switch self {
        case .unknown:                 return L10n.t("正在检测…")
        case .notInstalled:            return L10n.t("未安装")
        case .installedNotRunning:     return L10n.t("已安装但未运行")
        case .ready:                   return L10n.t("已启用")
        case .versionMismatch:         return L10n.t("版本不匹配")
        case .failed:                  return L10n.t("异常")
        }
    }

    var detail: String {
        switch self {
        case .unknown:
            return L10n.t("正在与特权助手握手")
        case .notInstalled:
            return L10n.t("完全控制功能尚未启用，安装后无需再次输入管理员密码")
        case .installedNotRunning(let reason):
            return L10n.f("助手文件已就位但进程未响应：{0}", reason)
        case .ready(let version):
            return L10n.f("特权助手运行中（协议 v{0}），提权操作只要求 {1} 确认", version, BiometricAuth.availableMethodDescription)
        case .versionMismatch(let helper, let app):
            return L10n.f("助手协议 v{0} 与应用协议 v{1} 不一致，请重新安装", helper, app)
        case .failed(let reason):
            return reason
        }
    }
}

/// 顶部横幅提示。
struct Banner: Identifiable, Equatable {
    enum Level { case success, error, info }
    let id = UUID()
    let level: Level
    let text: String
}

/// 一条运行日志。
struct LogEntry: Identifiable, Equatable {
    let id = UUID()
    let date: Date
    let text: String
    let isError: Bool
}

@MainActor
final class SleepController: ObservableObject {

    static let shared = SleepController()

    // MARK: - 已发布状态

    /// 用户手动打开的 assertion。
    @Published private(set) var manualAssertions: Set<AssertionKind> = []
    /// 由自动化规则推导出的 assertion。
    @Published private(set) var ruleAssertions: Set<AssertionKind> = []
    /// 当前实际持有的 assertion。
    @Published private(set) var activeAssertions: Set<AssertionKind> = []

    @Published private(set) var helperState: HelperState = .unknown
    /// `pmset disablesleep` 当前值：true 表示系统被完全禁止睡眠（含合盖）。
    @Published private(set) var sleepDisabled = false
    @Published private(set) var powerSettings: [String: String] = [:]
    @Published private(set) var batteryIsOnAC = false

    /// 倒计时（到点进入睡眠）。
    @Published private(set) var countdownDeadline: Date?
    /// 「保持 N 分钟后自动释放」的到期时间。与倒计时相反：到点释放而不是睡眠。
    /// Siri 说「保持清醒 1 小时」走的就是这条路径。
    @Published private(set) var holdDeadline: Date?
    /// 已排定的唤醒时间。
    @Published private(set) var scheduledWake: Date?

    @Published var banner: Banner?
    @Published private(set) var log: [LogEntry] = []

    /// 运行日志的磁盘副本（应用启动时由 AppDelegate 打开）。测试里不启用，日志只留在内存。
    private var logStore: AppLogStore?
    /// 被裁掉多少条之后才重写一次日志文件，避免每追加一条就整份重写。
    private var pendingLogRewrite = 0

    /// 日志文件位置，供界面显示。没启用落盘时为 nil。
    var logFilePath: String? { logStore?.fileURL.path }

    /// 打开运行日志落盘：先读回上次的日志，再让之后每条新日志同时写进文件。
    ///
    /// 只由应用本体调用（AppDelegate），测试不调用 —— 测试里的日志只在内存里。
    func enableLogPersistence(store: AppLogStore = .defaultStore(), now: Date = Date()) {
        logStore = store
        let stored = store.load(retentionCount: logRetentionCount,
                                retentionDays: logRetentionDays,
                                now: now)
        let restored = stored.map {
            LogEntry(date: $0.date, text: $0.m, isError: $0.e)
        }
        guard !restored.isEmpty else { return }
        // 启用之前可能已经有几条内存日志（启动早期的），按时间合在一起。
        let merged = (restored + log).sorted { $0.date < $1.date }
        log = merged
        pendingLogRewrite = 0
        trimLog()
    }

    /// 日志保留条数上限。超出后从最旧的开始丢弃。
    @Published var logRetentionCount: Int = 500 {
        didSet {
            let clamped = max(50, min(logRetentionCount, 5000))
            guard clamped == logRetentionCount else {
                // 回写会再次触发 didSet，那时值已收敛，不会无限递归。
                logRetentionCount = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.logCountKey)
            trimLog()
        }
    }

    /// 日志保留天数上限。0 表示不按时间清理。
    @Published var logRetentionDays: Int = 7 {
        didSet {
            let clamped = max(0, min(logRetentionDays, 365))
            guard clamped == logRetentionDays else {
                logRetentionDays = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.logDaysKey)
            trimLog()
        }
    }

    /// 已被自动清除的条数。让用户知道日志「被清理过」，
    /// 而不是某天发现记录莫名少了一截。
    @Published private(set) var trimmedLogCount = 0
    @Published private(set) var lastTrimAt: Date?

    /// 提权操作是否每次都要求本地授权确认。
    @Published var requireConfirmationPerAction: Bool {
        didSet {
            UserDefaults.standard.set(requireConfirmationPerAction, forKey: Self.confirmationKey)
        }
    }

    /// 退出 Deep Sleep 时是否保留 assertion 与 `pmset disablesleep` 状态。
    ///
    /// 用途：当本应用作为「驱动其他任务不进入睡眠」的临时前台时，
    /// 关闭它仍希望 assertion 继续生效（例如后台跑下载 / 编译 / 渲染任务）。
    /// 默认 false —— 与历史行为一致：退出即清理，避免后台默默耗电 / 阻止合盖睡眠。
    ///
    /// 风险：
    ///   - assertion 跟随本进程生命周期，进程退出后 IOKit 会自动释放
    ///     `localAssertionIDs` 持有的那些；但 helper 持有的不会自动释放
    ///     —— 它们会一直保留到手动停用「完全控制」或下次重启。
    ///   - `pmset disablesleep` 不会随进程退出，外部程序改回之前都会生效。
    ///   - 由于本进程已退出，被外部改回时 Deep Sleep 无法纠正。
    @Published var preservesStateOnExit: Bool {
        didSet {
            UserDefaults.standard.set(preservesStateOnExit, forKey: Self.preserveStateOnExitKey)
        }
    }

    /// 本应用是否开启了 `disablesleep`，用于退出时按需恢复。
    private var didEnableSleepDisabled = false

    /// 用户是否要求「完全禁止系统睡眠」。这是**期望态**：
    /// 外部程序改动 pmset 只会改变实际态，不会改变这里，对账时据此纠正。
    @Published private(set) var desiredSleepDisabled = false

    /// 是否因为「完全禁止系统睡眠」而额外持有 PreventSystemSleep 断言。
    /// disablesleep 是持久设置，但主动睡眠请求（合盖 / 菜单睡眠）不一定等它，
    /// 同时持有断言能让 powerd 在睡眠决策阶段就看到我们的意图。
    @Published private(set) var sleepDisabledBacking = false

    /// 对账失败的历史，用于在日志里说明「恢复失败」而不是静默失效。
    private var consecutiveAuditFailures = 0

    /// 对账统计。暴露出来是为了让「对账在跑」这件事可以被外部验证，
    /// 而不是只能相信代码。
    @Published private(set) var auditCount = 0
    @Published private(set) var lastRestoreAt: Date?

    /// 已进行的对账次数与最近一次自动恢复时间，供 CLI / 界面诊断。
    var auditSummary: String {
        let restore = lastRestoreAt.map {
            ISO8601DateFormatter().string(from: $0)
        } ?? "none"
        return "audits=\(auditCount) lastRestore=\(restore)"
    }

    /// 一行式状态摘要。
    ///
    /// CLI 的 `--status`、URL 的 `status` 命令、界面横幅三处共用这一份措辞 ——
    /// 之前这段拼装写在 AppDelegate 里，加一个字段就要在三处同步。
    /// AppKit 相关的字段（Dock 图标）由调用方自行追加，这里不引入 AppKit。
    var statusSummary: String {
        let active = activeAssertions
            .sorted { $0.rawValue < $1.rawValue }
            .map(\.cliName)
            .joined(separator: ",")
        let hold = holdDeadline.map { ISO8601DateFormatter().string(from: $0) } ?? "none"
        return """
        hold=\(active.isEmpty ? "none" : active) \
        count=\(activeAssertions.count) \
        fullControl=\(helperState.isReady ? "on" : "off") \
        sleepDisabled=\(sleepDisabled ? "1" : "0") \
        desiredSleepDisabled=\(desiredSleepDisabled ? "1" : "0") \
        backingAssertion=\(sleepDisabledBacking ? "1" : "0") \
        powerWatcher=\(PowerWatcher.shared.isRegistered ? "on" : "off") \
        holdUntil=\(hold) \
        \(auditSummary)
        """
    }

    /// 当前所有意图的并集。
    private var desiredAssertions: Set<AssertionKind> {
        var desired = manualAssertions.union(ruleAssertions)
        if sleepDisabledBacking { desired.insert(.preventSystemSleep) }
        return desired
    }

    /// 用户是否表达了「我要保持清醒」的意图。
    /// 睡前拦截时用它做同步判断（必须极快，不能有 IO）。
    private var wantsToStayAwake: Bool {
        desiredSleepDisabled || !desiredAssertions.isEmpty
    }

    let automation = AutomationEngine()

    private var localAssertionIDs: [AssertionKind: IOPMAssertionID] = [:]
    private var remoteHeld: Set<AssertionKind> = []
    private var refreshTimer: Timer?
    private var countdownTimer: Timer?
    private var holdTimer: Timer?
    private var isReconciling = false

    private static let confirmationKey = "com.skyc8266.deepsleep.confirmEachAction"
    private static let logCountKey = "com.skyc8266.deepsleep.logRetentionCount"
    private static let logDaysKey = "com.skyc8266.deepsleep.logRetentionDays"
    private static let preserveStateOnExitKey = "com.skyc8266.deepsleep.preserveStateOnExit"

    private init() {
        requireConfirmationPerAction = UserDefaults.standard.object(forKey: Self.confirmationKey) as? Bool ?? true
        logRetentionCount = UserDefaults.standard.object(forKey: Self.logCountKey) as? Int ?? 500
        logRetentionDays = UserDefaults.standard.object(forKey: Self.logDaysKey) as? Int ?? 7
        preservesStateOnExit = UserDefaults.standard.object(forKey: Self.preserveStateOnExitKey) as? Bool ?? false
        automation.onDesiredAssertionsChanged = { [weak self] desired in
            Task { @MainActor in
                guard let self else { return }
                self.ruleAssertions = desired
                await self.reconcile()
            }
        }

        // 睡前拦截：只读内存状态，必须同步返回。
        PowerWatcher.shared.shouldPreventSleep = { [weak self] in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.wantsToStayAwake }
        }

        // 睡前重建防护（可以做 IO）。
        PowerWatcher.shared.rebuildProtection = { [weak self] in
            guard let self else { return false }
            return await self.rebuildProtection()
        }

        // 唤醒后立刻对账：睡眠期间设置可能被外部改动。
        PowerWatcher.shared.didWake = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.appendLog("系统已唤醒，正在核对电源设置")
                await self.auditExternalState()
            }
        }
    }

    // MARK: - 生命周期

    /// 启动流程的句柄。
    ///
    /// 存在的理由：Siri / 快捷指令 / `deepsleep://` 都可能在应用刚被系统拉起、
    /// `bootstrap()` 还没跑完时就到达。没有这道闸门，那些请求会读到「助手尚未
    /// 就绪、断言为空」的中间状态，然后据此做出错误的决定。
    private var bootstrapTask: Task<Void, Never>?
    private var didBootstrap = false

    /// 由 AppDelegate 在 `applicationDidFinishLaunching` 里调用。
    func beginBootstrap() {
        guard bootstrapTask == nil else { return }
        bootstrapTask = Task { @MainActor [weak self] in
            await self?.bootstrap()
        }
    }

    /// 等启动流程跑完。重复调用是安全的；没人启动过就自己启动。
    func ensureReady() async {
        if bootstrapTask == nil { beginBootstrap() }
        await bootstrapTask?.value
    }

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        appendLog("Deep Sleep 启动，协议 v\(HelperConstants.protocolVersion)")
        await refreshHelperState()
        await refreshPowerSettings()
        await refreshScheduledWake()
        automation.start()
        AppRestartWatcher.shared.start()
        ScheduledCommand.shared.start()
        KeepAliveEngine.shared.start()
        PowerWatcher.shared.start()
        ScheduledWakeManager.shared.start()
        startRefreshLoop()
        if !PowerWatcher.shared.isRegistered {
            appendLog("电源事件监听未注册，睡前拦截与唤醒对账不可用", isError: true)
        }

        // 应用更新检查延后执行：启动那几秒要留给助手状态与初始断言，
        // 不让一个网络请求跟它们抢时间。
        Task {
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            await UpdateManager.shared.autoCheckIfDue()
            // 应用常驻时也要定期检查：nightly 渠道半小时一次，稳定渠道一天一次
            // （间隔判断在 autoCheckIfDue 里，这里每 15 分钟醒来一次足够）。
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15 * 60 * 1_000_000_000)
                await UpdateManager.shared.autoCheckIfDue()
            }
        }
    }

    func shutdown() async {
        // 风扇控制权**无条件**交回系统，不受「保留退出态」影响。
        //
        // 理由：assertion 与 disablesleep 是「便利性」状态，保留它们是用户的本意；
        // 而手动风扇模式是把散热钉在一个固定转速上 —— 应用不在了，转速却不变，
        // 这属于散热风险。留着 15 秒让租约到期也能兜底，但主动交回更干净。
        //
        // 紧急态（≥90°C）下助手会拒绝释放并继续维持最大转速 —— 那是兜底在起作用，
        // 不是失败。
        await FanController.shared.releaseOnShutdown()

        // v1.7.2：保留退出态开关。开启时 assertion 与 disablesleep 都不释放，
        // 进程退出后 helper 侧的 assertion 会保留到下次停用「完全控制」或重启；
        // disablesleep 会一直生效到外部程序或系统重启改回 —— 那时 Deep Sleep 已无能为力。
        if preservesStateOnExit {
            appendLog("已启用「保留退出态」，跳过释放 assertion 与禁用 disablesleep（应用退出后 Deep Sleep 无法再纠正外部改动）", isError: true)
            refreshTimer?.invalidate()
            refreshTimer = nil
            countdownTimer?.invalidate()
            countdownTimer = nil
            holdTimer?.invalidate()
            holdTimer = nil
            automation.stop()
            // 保活不属于「保留退出态」的语义范围：它靠本进程发请求，
            // 进程退出后必然失效，留着 Timer 只是让人误以为还在保活。
            // 保留态是针对 assertion 与 disablesleep 这两样「进程外仍生效」的状态。
            KeepAliveEngine.shared.stop()
            PowerWatcher.shared.stop()
            return
        }

        refreshTimer?.invalidate()
        refreshTimer = nil
        countdownTimer?.invalidate()
        countdownTimer = nil
        holdTimer?.invalidate()
        holdTimer = nil
        automation.stop()
        AppRestartWatcher.shared.stop()
        ScheduledCommand.shared.stop()
        KeepAliveEngine.shared.stop()
        PowerWatcher.shared.stop()

        // 释放助手侧的 assertion，避免 app 退出后残留占用。
        for kind in remoteHeld {
            _ = try? await HelperClient.shared.send(.init(
                command: .releaseAssertion,
                arguments: ["kind": privilegeKind(for: kind).rawValue]
            ))
        }
        remoteHeld.removeAll()
        releaseLocalAssertions()
        // v1.6.2：服务器模式若开着，释放 CGEvent tap + 关闭对账层。
        // 退出收尾：不写存档，下次启动要把服务器模式接回来。
        await ServerModeController.shared.setEnabled(false, controller: self, source: .shutdown)
        await setSleepDisabled(false, source: .shutdown)
        appendLog("Deep Sleep 退出，已释放全部 assertion")
    }

    /// 对账周期。3 秒是为了把「外部改动 → 恢复」的窗口压到最小：
    /// 空闲睡眠通常以分钟计，3 秒足够赶在计时到点之前纠正；
    /// 主动睡眠请求则由 PowerWatcher 的睡前拦截兜底。
    private func startRefreshLoop() {
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let onAC = AutomationEngine.isOnACPower()
                if self.batteryIsOnAC != onAC { self.batteryIsOnAC = onAC }
                await self.auditExternalState()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        batteryIsOnAC = AutomationEngine.isOnACPower()
    }

    // MARK: - 助手状态

    func refreshHelperState() async {
        guard HelperInstaller.isInstalled else {
            if helperState != .notInstalled { helperState = .notInstalled }
            return
        }
        let probe = await HelperClient.shared.probe()
        let next: HelperState
        if probe.reachable {
            if let version = probe.protocolVersion, version != HelperConstants.protocolVersion {
                next = .versionMismatch(helper: version, app: HelperConstants.protocolVersion)
            } else {
                next = .ready(version: probe.protocolVersion ?? HelperConstants.protocolVersion)
            }
        } else {
            next = .installedNotRunning(probe.detail)
        }
        // 3 秒一次对账会反复调用本方法，只有真正变化时才发布，避免无谓的界面重绘。
        if helperState != next { helperState = next }
    }

    /// 一次性安装助手。这是全流程中**唯一**需要管理员授权的一步。
    func installHelper() async {
        do {
            banner = Banner(level: .info, text: L10n.t("正在请求管理员授权以安装特权助手…"))
            try await HelperInstaller.install()
            appendLog("特权助手安装脚本执行完成")

            // 等 launchd 把进程拉起来，最多重试 10 次。
            for attempt in 1...10 {
                await refreshHelperState()
                if helperState.isReady { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
                if attempt == 10 {
                    appendLog("助手安装后未能就绪，请查看 /var/log/com.skyc8266.deepsleep.helper.log", isError: true)
                }
            }

            if helperState.isReady {
                banner = Banner(level: .success, text: L10n.f("完全控制已启用，后续操作只需 {0} 确认", BiometricAuth.availableMethodDescription))
            } else {
                banner = Banner(level: .error, text: L10n.f("助手已写入但未能就绪：{0}", helperState.detail))
            }
        } catch {
            appendLog("安装助手失败：\(error.localizedDescription)", isError: true)
            banner = Banner(level: .error, text: error.localizedDescription)
        }
    }

    func uninstallHelper() async {
        await releaseAllAssertions()
        do {
            try await HelperInstaller.uninstall()
            appendLog("特权助手已卸载")
            banner = Banner(level: .success, text: L10n.t("完全控制已停用，系统文件已清理"))
        } catch {
            appendLog("卸载助手失败：\(error.localizedDescription)", isError: true)
            banner = Banner(level: .error, text: error.localizedDescription)
        }
        await refreshHelperState()
    }

    // MARK: - assertion 操作

    func isManual(_ kind: AssertionKind) -> Bool { manualAssertions.contains(kind) }

    /// 明确设置某个 assertion 的开关状态（供 UI 的 Toggle 使用）。
    func setAssertion(_ kind: AssertionKind, enabled: Bool) async {
        await setAssertion(kind, enabled: enabled, source: .user)
    }

    /// - Parameter source: 用户操作 / 启动恢复 / 退出收尾。只有用户操作写存档。
    func setAssertion(_ kind: AssertionKind,
                      enabled: Bool,
                      source: StateChangeSource) async {
        if enabled {
            guard !manualAssertions.contains(kind) else { return }
            if kind.requiresPrivilege && !helperState.isReady {
                if source == .restore {
                    appendLog("恢复「\(kind.title)」失败：需要先启用完全控制", isError: true)
                } else {
                    banner = Banner(level: .error, text: L10n.f("「{0}」需要先启用完全控制", kind.title))
                }
                return
            }
            manualAssertions.insert(kind)
        } else {
            guard manualAssertions.contains(kind) else {
                if source == .user {
                    if sleepDisabledBacking && kind == .preventSystemSleep {
                        banner = Banner(level: .info, text: L10n.f("「{0}」由「完全禁止系统睡眠」加固维持，请在「完全控制」页关闭该功能", kind.title))
                    } else if ruleAssertions.contains(kind) {
                        banner = Banner(level: .info, text: L10n.f("「{0}」正由自动化规则维持，请到「自动化」页调整对应规则", kind.title))
                    }
                }
                return
            }
            manualAssertions.remove(kind)
        }
        await reconcile(requireConfirmation: source.requiresPrompt)
        persistManualAssertionsIfNeeded(source)
    }

    /// 切换一个手动 assertion。
    func toggleManual(_ kind: AssertionKind) async {
        await setAssertion(kind, enabled: !manualAssertions.contains(kind))
    }

    /// 一次性释放所有 assertion。
    /// 用户主动释放时连「保持 N 分钟」的约定一起取消 —— 手动意图优先。
    func releaseAllAssertions() async {
        cancelHoldDeadline()
        manualAssertions.removeAll()
        ruleAssertions.removeAll()
        await reconcile()
        // 用户点了「全部释放」：存档跟着清空，下次启动不该把它们捡回来。
        RunStateStore.update { state in
            state.manualAssertions = []
            state.holdUntil = nil
        }
    }

    /// 把「用户手动打开的保持」写进存档。
    private func persistManualAssertionsIfNeeded(_ source: StateChangeSource) {
        guard source.writesArchive else { return }
        let raws = manualAssertions.map(\.rawValue).sorted()
        RunStateStore.update { $0.manualAssertions = raws }
    }

    // MARK: - 定时保持（Siri / 快捷指令 / URL 用）

    /// 打开一组保持，可选「N 分钟后自动释放」。
    ///
    /// 与 `setAssertion` 的关系：这里不绕过任何检查，逐个调用它，
    /// 因此「需要完全控制」「提权要确认」等既有规则原样适用。
    /// 返回实际生效与被拒绝的类型，供调用方如实回报（Siri 的回复就是这么来的）。
    func hold(assertions: Set<AssertionKind>,
              minutes: Int?) async -> (applied: [AssertionKind], rejected: [AssertionKind]) {
        for kind in assertions.sorted(by: { $0.rawValue < $1.rawValue }) {
            await setAssertion(kind, enabled: true)
        }

        let applied = assertions.filter { activeAssertions.contains($0) }
        let rejected = assertions.subtracting(applied)
        scheduleHoldDeadline(minutes: minutes)
        return (applied.sorted { $0.rawValue < $1.rawValue },
                rejected.sorted { $0.rawValue < $1.rawValue })
    }

    /// 安排自动释放。`minutes` 为 nil 或 ≤0 表示不限时。
    private func scheduleHoldDeadline(minutes: Int?) {
        cancelHoldDeadline()
        guard let minutes, minutes > 0 else { return }

        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        armHoldDeadline(deadline)
        appendLog("已设定 \(minutes) 分钟后自动释放保持")
    }

    /// 把「到点自动释放」的约定记下来并起定时器。
    ///
    /// 与 `scheduleHoldDeadline(minutes:)` 分开：启动恢复时要按存档里的
    /// **绝对时刻**接着数剩下的时间，而不是从「现在」重新数满一轮。
    private func armHoldDeadline(_ deadline: Date) {
        holdDeadline = deadline
        RunStateStore.update { $0.holdUntil = deadline }

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let deadline = self.holdDeadline else { return }
                guard Date() >= deadline else { return }
                self.appendLog("保持时间到，自动释放全部保持")
                await self.releaseAllAssertions()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        holdTimer = timer
    }

    /// 取消「N 分钟后自动释放」的约定，但不释放现有保持。
    func cancelHoldDeadline() {
        holdTimer?.invalidate()
        holdTimer = nil
        holdDeadline = nil
        RunStateStore.update { $0.holdUntil = nil }
    }

    /// 恢复「N 分钟后自动释放」的约定。
    ///
    /// 按存档里的绝对时刻接着数：用户关了 20 分钟应用再打开，剩下的是原来
    /// 那一轮剩下的时间，不是重新数满一轮。
    func restoreHoldDeadline(until deadline: Date) {
        guard deadline > Date() else { return }
        holdTimer?.invalidate()
        holdTimer = nil
        armHoldDeadline(deadline)
    }

    /// 合并意图并落实差异。
    /// - Parameter requireConfirmation: 自动恢复场景传 false —— 见 `acquire`。
    private func reconcile(requireConfirmation: Bool = true) async {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        let desired = desiredAssertions

        // 先释放多余的，再申请缺少的，避免「先申请后释放」造成短暂冲突。
        for kind in activeAssertions.subtracting(desired) {
            await release(kind)
        }
        for kind in desired.subtracting(activeAssertions) {
            await acquire(kind, requireConfirmation: requireConfirmation)
        }
    }

    /// - Parameter requireConfirmation: 自动恢复场景传 false。
    ///   用户此前已经就同一意图授权过，恢复是延续该意图，不该反复弹指纹。
    private func acquire(_ kind: AssertionKind, requireConfirmation: Bool = true) async {
        if kind.requiresPrivilege {
            guard helperState.isReady else { return }
            if requireConfirmation {
                guard await confirmPrivilegedAction(reason: "允许 Deep Sleep \(kind.title)") else {
                    manualAssertions.remove(kind)
                    return
                }
            }
            do {
                let response = try await HelperClient.shared.send(.init(
                    command: .acquireAssertion,
                    arguments: ["kind": privilegeKind(for: kind).rawValue, "name": kind.assertionName]
                ))
                if response.success {
                    remoteHeld.insert(kind)
                    activeAssertions.insert(kind)
                    appendLog("已获取「\(kind.title)」（经特权助手）")
                } else {
                    appendLog("获取「\(kind.title)」失败：\(response.message)", isError: true)
                    banner = Banner(level: .error, text: response.message)
                    manualAssertions.remove(kind)
                }
            } catch {
                appendLog("获取「\(kind.title)」失败：\(error.localizedDescription)", isError: true)
                banner = Banner(level: .error, text: error.localizedDescription)
                manualAssertions.remove(kind)
            }
            return
        }

        var identifier = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kind.iokitType as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            kind.assertionName as CFString,
            &identifier
        )
        if result == kIOReturnSuccess {
            localAssertionIDs[kind] = identifier
            activeAssertions.insert(kind)
            // 记录 assertion ID：排查时可用 IOPMAssertionRelease 反证断言归属。
            appendLog("已获取「\(kind.title)」（assertion id \(identifier)）")
        } else {
            appendLog("获取「\(kind.title)」失败，IOReturn 0x\(String(result, radix: 16))", isError: true)
            banner = Banner(level: .error, text: L10n.f("无法获取「{0}」，系统拒绝了该请求", kind.title))
        }
    }

    private func release(_ kind: AssertionKind) async {
        if kind.requiresPrivilege {
            // 不依赖 remoteHeld 判断：对账时可能发现助手持有了我们记录之外的断言，
            // 那种情况同样需要发释放命令。
            _ = try? await HelperClient.shared.send(.init(
                command: .releaseAssertion,
                arguments: ["kind": privilegeKind(for: kind).rawValue]
            ))
            remoteHeld.remove(kind)
            activeAssertions.remove(kind)
            appendLog("已释放「\(kind.title)」")
            return
        }

        if let identifier = localAssertionIDs.removeValue(forKey: kind) {
            IOPMAssertionRelease(identifier)
            activeAssertions.remove(kind)
            appendLog("已释放「\(kind.title)」")
        } else {
            activeAssertions.remove(kind)
        }
    }

    private func releaseLocalAssertions() {
        for (_, identifier) in localAssertionIDs {
            IOPMAssertionRelease(identifier)
        }
        localAssertionIDs.removeAll()
        activeAssertions.removeAll()
    }

    private func privilegeKind(for kind: AssertionKind) -> PrivilegedAssertionKind {
        switch kind {
        case .preventSystemSleep:      return .preventSystemSleep
        case .preventIdleSystemSleep:  return .preventIdleSystemSleep
        case .preventIdleDisplaySleep: return .preventIdleDisplaySleep
        case .preventDiskIdle:
            // preventDiskIdle 的 requiresPrivilege 是 false，普通进程用
            // IOPMAssertionCreateWithName 就能拿到，永远不该走到这里。
            // 真走进来说明调用点漏了 requiresPrivilege 判断，这是代码错误，
            // 不是运行时状况 —— 所以用 assertionFailure 让它显式可见，
            // 而不是静静返回一个语义不对的枚举值。
            assertionFailure("preventDiskIdle 不需要特权，不该调用 privilegeKind(for:)")
            return .preventIdleSystemSleep
        }
    }

    /// 提权操作前的本地授权确认。
    ///
    /// - Parameter requiresPrompt: 启动恢复传 false —— 恢复的是用户此前已经
    ///   授权过的同一件事，不该在他们没看着屏幕的时候弹指纹框。
    func confirmPrivilegedAction(reason: String, requiresPrompt: Bool = true) async -> Bool {
        guard requiresPrompt else { return true }
        guard requireConfirmationPerAction else { return true }
        let allowed = await BiometricAuth.authenticate(reason: reason)
        if !allowed {
            appendLog("提权操作被拒绝：\(reason)", isError: true)
        }
        return allowed
    }

    // MARK: - 完全禁用睡眠（disablesleep）

    /// 设置 `pmset disablesleep`。这是「合盖也不休眠」的开关。
    ///
    /// - Parameter source: 用户操作 / 启动恢复 / 退出收尾。
    ///   退出收尾那次会把系统设置改回 0，但**不写存档** ——
    ///   退出不是用户改主意，下次启动还要恢复成用户当时的样子。
    func setSleepDisabled(_ disabled: Bool, source: StateChangeSource = .user) async {
        guard helperState.isReady else {
            if source != .restore {
                banner = Banner(level: .error, text: L10n.t("该功能需要先启用完全控制"))
            }
            return
        }
        guard await confirmPrivilegedAction(
            reason: disabled ? "允许 Deep Sleep 完全禁止系统睡眠" : "允许 Deep Sleep 恢复系统睡眠",
            requiresPrompt: source.requiresPrompt
        ) else {
            return
        }

        // 先落期望态：即使这一次写入失败，后续对账也会持续把它纠回来。
        desiredSleepDisabled = disabled
        // 加固：同时持有一个 PreventSystemSleep 断言。
        // disablesleep 只在 powerd 评估空闲睡眠时起作用，而合盖 / 菜单睡眠是
        // 主动请求，断言才能让 powerd 在决策阶段就挡下来。
        sleepDisabledBacking = disabled
        await reconcile(requireConfirmation: source.requiresPrompt)

        await applySleepDisabled(disabled, announce: source == .user)
        await refreshPowerSettings()

        if source.writesArchive {
            RunStateStore.update { $0.sleepDisabled = disabled }
        } else if source == .derived && !disabled {
            // 服务器模式关闭时会把 disablesleep 交回系统，界面上那个开关
            // 跟着变暗。存档要跟界面一致：不然用户看到的是「关着」，
            // 重启后却被恢复成「完全禁止系统睡眠」，白耗电还找不到原因。
            // 反向（服务器模式开启顺带打开）不记 —— 那一项只跟用户自己按的开关走。
            RunStateStore.update { $0.sleepDisabled = false }
        }
    }

    /// 真正把 disablesleep 写进系统。
    /// - Parameter announce: 自动恢复时不打扰用户，只写日志。
    @discardableResult
    private func applySleepDisabled(_ enabled: Bool, announce: Bool) async -> Bool {
        do {
            let response = try await HelperClient.shared.send(.init(
                command: .setSleepDisabled,
                arguments: ["enabled": enabled ? "1" : "0"]
            ))
            guard response.success else {
                appendLog("设置 disablesleep 失败：\(response.message)", isError: true)
                if announce { banner = Banner(level: .error, text: response.message) }
                return false
            }
            didEnableSleepDisabled = enabled
            sleepDisabled = enabled
            // 告诉监控器这是自己写的，下一轮 diff 别把它当成外部干预。
            PowerActivityMonitor.shared.noteSelfWrite(
                key: "SleepDisabled", value: enabled ? "1" : "0"
            )
            appendLog(announce ? response.message : "已自动恢复系统睡眠设置：\(response.message)")
            if announce { banner = Banner(level: .success, text: response.message) }
            return true
        } catch {
            appendLog("设置 disablesleep 失败：\(error.localizedDescription)", isError: true)
            if announce { banner = Banner(level: .error, text: error.localizedDescription) }
            return false
        }
    }

    /// 退出时若本应用开启过 disablesleep，则恢复系统默认行为。
    ///
    /// v1.7.2：保留退出态开关开启时直接跳过，让 disablesleep 在进程退出后继续生效。
    /// 调用方（AppDelegate）必须先调 `shutdown()`，所以这里独立判断一次即可。
    func restoreSleepDisabledIfNeeded() async {
        if preservesStateOnExit { return }
        guard didEnableSleepDisabled, helperState.isReady else { return }
        _ = try? await HelperClient.shared.send(.init(
            command: .setSleepDisabled,
            arguments: ["enabled": "0"]
        ))
        didEnableSleepDisabled = false
        appendLog("退出前已恢复系统睡眠设置")
    }

    // MARK: - 外部改动对账

    /// 核对「我们依赖的系统状态」是否被外部改动，并纠正。
    ///
    /// 与 `reconcile()` 的分工：
    ///   `reconcile()`         让实际持有对齐用户意图（内部一致性）
    ///   `auditExternalState()` 让系统状态对齐我们的期望（对抗外部干扰）
    func auditExternalState() async {
        await auditHelperProcess()
        await auditRemoteAssertions()
        await auditLocalAssertions()
        await auditSleepDisabled()
        auditCount += 1

        // 外部活动扫描不跟 3 秒节奏：枚举断言很便宜，但读一次设置要 spawn
        // 一个 pmset 进程，6 秒一次足够看清变化。
        if auditCount % 2 == 0 {
            PowerActivityMonitor.shared.scan()
        }

        // 助手版本检查不跟 3 秒节奏：自我更新会重启助手、翻动 socket。
        // `% 20 == 1` 让首次检查落在启动后几秒内，之后约每分钟一次。
        if auditCount % 20 == 1 {
            await HelperVersionManager.shared.checkAndUpdateIfNeeded()
        }
    }

    /// 助手进程可能被重启（崩溃、被 bootout、系统更新），
    /// 新进程不持有任何断言，而旧断言已随旧进程消失。
    private func auditHelperProcess() async {
        guard HelperInstaller.isInstalled else { return }
        let wasReady = helperState.isReady
        await refreshHelperState()
        if wasReady && !helperState.isReady {
            appendLog("特权助手已失去响应，待其恢复后将重建断言", isError: true)
        }
    }

    /// 核心：核对助手实际持有的断言是否与我们的期望一致。
    private func auditRemoteAssertions() async {
        guard HelperInstaller.isInstalled, helperState.isReady else { return }
        let expected = desiredAssertions.filter { $0.requiresPrivilege }

        guard let response = try? await HelperClient.shared.send(.init(command: .status), timeout: 5),
              response.success else {
            return
        }

        let held = Set(
            (response.payload["assertions"] ?? "")
                .split(separator: ",")
                .compactMap { PrivilegedAssertionKind(rawValue: String($0)) }
                .map(assertionKind(for:))
        )

        // 1) 助手丢了我们以为还在的断言 —— 最典型的场景是助手进程被重启。
        let lost = remoteHeld.subtracting(held)
        if !lost.isEmpty {
            remoteHeld.subtract(lost)
            activeAssertions.subtract(lost)
            appendLog("助手已丢失「\(lost.map(\.title).sorted().joined(separator: "、"))」，正在重建", isError: true)
        }

        // 2) 助手持有我们不再需要的（此前释放未成功），补一次释放。
        let surplus = held.subtracting(expected)
        for kind in surplus {
            await release(kind)
        }

        // 3) 重建缺失的。这里是自动恢复，不再要求授权确认。
        for kind in expected.subtracting(held) {
            appendLog("重建「\(kind.title)」")
            await acquire(kind, requireConfirmation: false)
        }
    }

    /// 本地断言归本进程所有，外部无法释放，这里只防御内部状态漂移。
    private func auditLocalAssertions() async {
        let drifted = activeAssertions.filter { !$0.requiresPrivilege && localAssertionIDs[$0] == nil }
        for kind in drifted {
            activeAssertions.remove(kind)
            appendLog("本地断言「\(kind.title)」状态异常，正在重新申请", isError: true)
            await acquire(kind, requireConfirmation: false)
        }

        let orphans = localAssertionIDs.keys.filter { !activeAssertions.contains($0) }
        for kind in orphans {
            if let identifier = localAssertionIDs.removeValue(forKey: kind) {
                IOPMAssertionRelease(identifier)
            }
        }
    }

    /// 回应「别的程序把 pmset 改回去了」的核心逻辑。
    private func auditSleepDisabled() async {
        guard desiredSleepDisabled, helperState.isReady else { return }

        if Self.readPowerSettingsLocally()["SleepDisabled"] == "1" {
            consecutiveAuditFailures = 0
            return
        }

        appendLog("检测到 disablesleep 被外部改回，立即恢复以防系统进入睡眠", isError: true)
        let restored = await applySleepDisabled(true, announce: false)
        if restored {
            consecutiveAuditFailures = 0
            lastRestoreAt = Date()
            return
        }
        consecutiveAuditFailures += 1
        if consecutiveAuditFailures >= 3 {
            banner = Banner(
                level: .error,
                text: L10n.t("系统睡眠设置反复被外部改回且恢复失败，请检查是否有其他电源管理工具在同时运行。")
            )
        }
    }

    /// 睡前拦截调用的重建流程。返回防护是否已恢复。
    private func rebuildProtection() async -> Bool {
        await auditExternalState()
        if desiredSleepDisabled {
            return Self.readPowerSettingsLocally()["SleepDisabled"] == "1"
        }
        return desiredAssertions.subtracting(activeAssertions).isEmpty
    }

    private func assertionKind(for privilegeKind: PrivilegedAssertionKind) -> AssertionKind {
        switch privilegeKind {
        case .preventSystemSleep:      return .preventSystemSleep
        case .preventIdleSystemSleep:  return .preventIdleSystemSleep
        case .preventIdleDisplaySleep: return .preventIdleDisplaySleep
        }
    }

    // MARK: - 电源设置读写

    func refreshPowerSettings() async {
        if helperState.isReady,
           let response = try? await HelperClient.shared.send(.init(command: .readPowerSettings)),
           response.success,
           // 助手读不到 SleepDisabled 时不要把它当成「值为 0」。
           // 旧版助手的解析不认 TAB 分隔就会这样，而「读不到」被当成 0
           // 会让「完全禁止睡眠」看起来根本没生效。这种情况下回退到本地读取
           // （`pmset -g` 不需要 root），以本进程的读数为准。
           response.payload["SleepDisabled"] != nil {
            powerSettings = response.payload
            sleepDisabled = response.payload["SleepDisabled"] == "1"
            return
        }
        // 助手不可用或读数不完整时退回本地只读方式。
        powerSettings = Self.readPowerSettingsLocally()
        sleepDisabled = powerSettings["SleepDisabled"] == "1"
    }

    /// 读取系统电源设置。
    /// 解析逻辑在 Shared/PMSetOutput.swift，与特权助手共用同一份实现 ——
    /// 这里原本有一份自己的解析代码，因为只按空格切而读不到 TAB 分隔的
    /// `SleepDisabled`，导致对账永远误判「设置被外部改回」。
    static func readPowerSettingsLocally() -> [String: String] {
        PMSetOutput.readCurrent()
    }

    func writePowerSetting(key: String, value: String) async {
        guard helperState.isReady else {
            banner = Banner(level: .error, text: L10n.t("修改电源设置需要先启用完全控制"))
            return
        }
        guard await confirmPrivilegedAction(reason: "允许 Deep Sleep 修改电源设置 \(key)") else { return }
        do {
            let response = try await HelperClient.shared.send(.init(
                command: .writePowerSetting,
                arguments: ["key": key, "value": value]
            ))
            banner = Banner(level: response.success ? .success : .error, text: response.message)
            appendLog(response.message, isError: !response.success)
            if response.success {
                // 同上：自己写的改动要标记来源，否则会被当成外部干预。
                PowerActivityMonitor.shared.noteSelfWrite(key: key, value: value)
            }
        } catch {
            appendLog("修改电源设置失败：\(error.localizedDescription)", isError: true)
            banner = Banner(level: .error, text: error.localizedDescription)
        }
        await refreshPowerSettings()
    }

    // MARK: - 立即睡眠 / 倒计时

    func sleepNow() async {
        deleteCountdown()
        appendLog("请求立即睡眠")
        // 先释放自身的 assertion，否则请求会被自己挡住。
        await releaseAllAssertions()
        if helperState.isReady {
            if let response = try? await HelperClient.shared.send(.init(command: .sleepNow)) {
                appendLog(response.message, isError: !response.success)
                return
            }
        }
        // 没有助手时用 `pmset sleepnow`，普通用户即可执行。
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["sleepnow"]
        do {
            try process.run()
            appendLog("已请求系统睡眠")
        } catch {
            appendLog("请求睡眠失败：\(error.localizedDescription)", isError: true)
            banner = Banner(level: .error, text: error.localizedDescription)
        }
    }

    /// 开始倒计时，结束后进入睡眠。
    func startCountdown(minutes: Int) {
        deleteCountdown()
        let deadline = Date().addingTimeInterval(TimeInterval(minutes * 60))
        countdownDeadline = deadline
        appendLog("已设定 \(minutes) 分钟后进入睡眠")
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let deadline = self.countdownDeadline else { return }
                if Date() >= deadline {
                    self.deleteCountdown()
                    await self.sleepNow()
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    func cancelCountdown() {
        guard countdownDeadline != nil else { return }
        deleteCountdown()
        appendLog("已取消睡眠倒计时")
    }

    private func deleteCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
        countdownDeadline = nil
    }

    // MARK: - 计划唤醒

    func refreshScheduledWake() async {
        // v1.9：排定状态改由 ScheduledWakeManager 统一管理（多条 + 循环 + 对账）。
        // 这里只把「最近的一次性排定」同步到 scheduledWake ——
        // Siri intent 用它判断「有没有排定唤醒」，不关心有几条。
        await ScheduledWakeManager.shared.refresh()
        scheduledWake = ScheduledWakeManager.shared.pendingEntries()
            .compactMap(\.date)
            .filter { $0 > Date() }
            .min()
    }

    func scheduleWake(at date: Date) async {
        guard helperState.isReady else {
            banner = Banner(level: .error, text: L10n.t("排定唤醒需要先启用完全控制"))
            return
        }
        guard await confirmPrivilegedAction(reason: "允许 Deep Sleep 排定一次唤醒") else { return }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MM/dd/yy HH:mm:ss"
        let text = formatter.string(from: date)

        do {
            let response = try await HelperClient.shared.send(.init(
                command: .scheduleWake,
                arguments: ["date": text]
            ))
            banner = Banner(level: response.success ? .success : .error, text: response.message)
            appendLog(response.message, isError: !response.success)
        } catch {
            appendLog("排定唤醒失败：\(error.localizedDescription)", isError: true)
            banner = Banner(level: .error, text: error.localizedDescription)
        }
        await refreshScheduledWake()
    }

    func cancelScheduledWake() async {
        guard helperState.isReady else {
            banner = Banner(level: .error, text: L10n.t("取消唤醒需要先启用完全控制"))
            return
        }
        do {
            let response = try await HelperClient.shared.send(.init(command: .cancelScheduledWake))
            banner = Banner(level: response.success ? .success : .error, text: response.message)
            appendLog(response.message, isError: !response.success)
        } catch {
            appendLog("取消唤醒失败：\(error.localizedDescription)", isError: true)
            banner = Banner(level: .error, text: error.localizedDescription)
        }
        await refreshScheduledWake()
    }

    // MARK: - 服务器模式（v1.6 起）

    /// 服务器模式开关。仅作为 `ServerModeController` 的钩入点；
    /// 实际的状态机、用户活动监听、空闲倒计时都在那里。
    ///
    /// 这里只做一件事：把请求转给 controller，并把对账层
    /// （disablesleep）按需打开 / 关闭。
    func setServerMode(_ enabled: Bool) async {
        if enabled {
            await ServerModeController.shared.setEnabled(true, controller: self)
        } else {
            await ServerModeController.shared.setEnabled(false, controller: self)
            // 退出时恢复 disablesleep = 0（让系统回到正常睡眠行为）。
            // 用户在「完全控制」页主动开的 disablesleep 会被这条一并
            // 撤销 —— 这是 server mode 的语义：「开了 server 就关系统睡眠」
            //
            // 按 `.derived` 记：这次关的是服务器模式，用户并没有去按
            // 「完全禁止系统睡眠」那个开关，存档里他自己那份选择要留着，
            // 下次启动才恢复成他当时设的样子。
            await setSleepDisabled(false, source: .derived)
        }
    }

    /// 当前是否处于服务器模式。UI 用来决定要不要展示状态徽章。
    var isServerModeActive: Bool {
        ServerModeController.shared.phase != .off
    }

    // MARK: - 日志

    func appendLog(_ text: String, isError: Bool = false) {
        let entry = LogEntry(date: Date(), text: text, isError: isError)
        log.append(entry)
        if let logStore {
            let stored = AppLogStoredEntry(date: entry.date, text: entry.text, isError: entry.isError)
            if !logStore.append(stored) {
                // 文件到了上限，按内存里这份（已经裁剪过的）重写一遍。
                logStore.rewrite(log.map {
                    AppLogStoredEntry(date: $0.date, text: $0.text, isError: $0.isError)
                })
            }
        }
        trimLog()
        NSLog("[DeepSleep] %@", text)
    }

    /// 按条数与天数两个维度裁剪日志。
    ///
    /// 两个维度都要，因为失效方式不同：只限条数时，一台安静运行的机器会把
    /// 几个月前的日志一直留着；只限天数时，一个话痨循环能在几小时内把内存
    /// 撑爆 —— 对账循环正是后者，判断一错就是每 3 秒一条。
    private func trimLog() {
        var removed = 0

        if log.count > logRetentionCount {
            removed += log.count - logRetentionCount
            log.removeFirst(log.count - logRetentionCount)
        }

        if logRetentionDays > 0,
           let cutoff = Calendar.current.date(byAdding: .day, value: -logRetentionDays, to: Date()),
           let oldest = log.first?.date,
           oldest < cutoff {
            let kept = log.filter { $0.date >= cutoff }
            removed += log.count - kept.count
            log = kept
        }

        guard removed > 0 else { return }
        trimmedLogCount += removed
        lastTrimAt = Date()
        // 磁盘副本跟着裁剪。每裁一条就重写会让日志刷屏时磁盘 IO 跟着刷屏，
        // 所以攒够一批再重写；读回来时 load() 也会按保留策略再裁一遍。
        pendingLogRewrite += removed
        if log.isEmpty || pendingLogRewrite >= 100 {
            rewriteLogFile()
        }
    }

    /// 把内存里这份日志写回磁盘（裁剪后的同步）。
    private func rewriteLogFile() {
        pendingLogRewrite = 0
        guard let logStore else { return }
        logStore.rewrite(log.map {
            AppLogStoredEntry(date: $0.date, text: $0.text, isError: $0.isError)
        })
    }

    func clearLog() {
        log.removeAll()
        trimmedLogCount = 0
        lastTrimAt = nil
        pendingLogRewrite = 0
        logStore?.removeAll()
    }
}
