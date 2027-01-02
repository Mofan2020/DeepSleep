//
//  AutomationEngine.swift
//  Deep Sleep
//
//  自动化规则求值引擎。
//
//  每 5 秒重新评估全部规则，把「当前应当保持的 assertion 集合」算出来，
//  通过回调交给 SleepController 去实际申请/释放。
//  规则只负责表达意图，不直接碰 IOKit。
//

import Foundation
import AppKit
import IOKit.ps
import UserNotifications

@MainActor
final class AutomationEngine: ObservableObject {

    /// 全部规则，改动后立即持久化。
    @Published var rules: [AutomationRule] = [] {
        didSet { persist() }
    }

    /// 当前条件成立的规则 id 集合。
    @Published private(set) var satisfiedRuleIDs: Set<UUID> = []

    /// 规则希望持有的 assertion 集合发生变化时回调。
    var onDesiredAssertionsChanged: ((Set<AssertionKind>) -> Void)?

    /// 引擎是否在运行。
    @Published private(set) var isRunning = false

    private var timer: Timer?
    private var lastDesired: Set<AssertionKind> = []
    private let evaluationInterval: TimeInterval = 5
    private let storageKey = "com.skyc8266.deepsleep.automationRules"

    init() {
        load()
    }

    // MARK: - 生命周期

    func start() {
        guard !isRunning else { return }
        isRunning = true
        evaluate()
        let timer = Timer(timeInterval: evaluationInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isRunning = false
        satisfiedRuleIDs = []
        publishDesired([])
    }

    // MARK: - 求值

    /// 立即求值一次，同时把结果通过回调传出。
    func evaluate() {
        guard isRunning else { return }
        var satisfied: Set<UUID> = []
        var desired: Set<AssertionKind> = []

        for rule in rules where rule.isEnabled {
            if isTriggered(rule.trigger) {
                satisfied.insert(rule.id)
                desired.formUnion(rule.assertions)
            }
        }

        // 检测「未满足 → 满足」的边沿：仅在 notifyOnSatisfied=true 的规则上触发邮件。
        let newlySatisfied = satisfied.subtracting(satisfiedRuleIDs)
        if !newlySatisfied.isEmpty {
            sendSatisfiedEmails(for: newlySatisfied)
            runSchedulingIfRequested(for: newlySatisfied)
            performEdgeActions(for: newlySatisfied)
        }

        if satisfied != satisfiedRuleIDs {
            satisfiedRuleIDs = satisfied
        }
        publishDesired(desired)
    }

    /// 规则触发时顺带跑一轮智能进程调度。
    ///
    /// 只在「规则刚被满足」这一个边沿上跑 —— 不是每次求值都跑。
    /// 求值每 5 秒一次，每轮都抓进程快照（4~5 秒）会把机器拖住；
    /// 而用户的意图是「这个条件出现时调整一下」，条件持续存在不等于要反复调整。
    private func runSchedulingIfRequested(for ids: Set<UUID>) {
        let matched = rules.filter { ids.contains($0.id) && $0.runsScheduling }
        guard !matched.isEmpty else { return }
        // 调度器自己带总开关：用户在调度页关掉自动调度时，
        // 自动化规则不应该把它偷偷打开。
        guard SchedulingStore.shared.isEnabled else {
            SleepController.shared.appendLog(
                "自动化规则要求触发智能调度，但智能调度总开关是关的，已跳过"
            )
            return
        }
        Task { @MainActor in
            SleepController.shared.appendLog(
                "自动化规则触发智能调度：\(matched.map(\.name).joined(separator: "、"))"
            )
            await ProcessScheduler.shared.runOnce()
        }
    }

    /// 规则从「未满足」变为「满足」时执行一次性动作：通知、定时命令、开发者工具服务、
    /// 立即睡眠、打开链接。与邮件和智能调度一样只在边沿上跑一次。
    private func performEdgeActions(for ids: Set<UUID>) {
        let matched = rules.filter { ids.contains($0.id) }
        guard !matched.isEmpty else { return }
        for rule in matched {
            if rule.runsNotify {
                postNotification(for: rule)
            }
            if let commandID = rule.actionScheduledCommandID {
                let exists = ScheduledCommand.shared.allEntries.contains { $0.id == commandID }
                if exists {
                    SleepController.shared.appendLog("自动化规则触发定时命令：\(rule.name)")
                    ScheduledCommand.shared.runNow(id: commandID)
                } else {
                    SleepController.shared.appendLog(
                        "自动化规则「\(rule.name)」要执行的定时命令已不存在，已跳过", isError: true
                    )
                }
            }
            if let serviceID = rule.actionDevToolServiceID {
                let operation = rule.devToolServiceOperation
                let ruleName = rule.name
                Task { @MainActor in
                    SleepController.shared.appendLog(
                        "自动化规则「\(ruleName)」请求\(operation == "stop" ? "停止" : "启动")开发者工具服务"
                    )
                    if operation == "stop" {
                        await DevToolsService.shared.stop(serviceID)
                    } else {
                        await DevToolsService.shared.start(serviceID)
                    }
                }
            }
            if rule.runsSleepNow {
                let ruleName = rule.name
                Task { @MainActor in
                    SleepController.shared.appendLog("自动化规则「\(ruleName)」触发立即睡眠")
                    await SleepController.shared.sleepNow()
                }
            }
            let urlString = rule.openURLString
            if !urlString.isEmpty {
                let url: URL?
                if urlString.hasPrefix("/") {
                    url = URL(fileURLWithPath: urlString)
                } else {
                    url = URL(string: urlString)
                }
                if let url {
                    NSWorkspace.shared.open(url)
                    SleepController.shared.appendLog("自动化规则「\(rule.name)」打开：\(urlString)")
                } else {
                    SleepController.shared.appendLog(
                        "自动化规则「\(rule.name)」的链接无效：\(urlString)", isError: true
                    )
                }
            }
        }
    }

    private func postNotification(for rule: AutomationRule) {
        let content = UNMutableNotificationContent()
        content.title = L10n.f("自动化规则：{0}", rule.name)
        content.body = "\(rule.trigger.displayName) → \(rule.summary)"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "deepsleep.automation.\(rule.id.uuidString).\(UUID().uuidString)",
                                            content: content, trigger: nil)
        SystemNotifier.shared.requestAuthorization()
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                Task { @MainActor in
                    SleepController.shared.appendLog(
                        "自动化规则系统通知发送失败（\(rule.name)）：\(error.localizedDescription)", isError: true
                    )
                }
            }
        }
    }

    /// 给一组「刚被满足」的规则发邮件。失败只记日志。
    private func sendSatisfiedEmails(for ids: Set<UUID>) {
        let matched = rules.filter { ids.contains($0.id) && $0.notifyOnSatisfied }
        guard !matched.isEmpty else { return }
        Task { @MainActor in
            for rule in matched {
                let subject = "自动化规则触发：\(rule.name)"
                let body = """
                Deep Sleep 的自动化规则刚刚被触发：

                • 名称：\(rule.name)
                • 触发条件：\(rule.trigger.displayName)
                • 动作：\(rule.summary)

                时间：\(ISO8601DateFormatter().string(from: Date()))
                """
                let result = await EmailChannel.shared.send(subject: subject, body: body)
                switch result {
                case .success:
                    SleepController.shared.appendLog("自动化触发邮件已发：\(rule.name)")
                case .failure(let reason):
                    SleepController.shared.appendLog(
                        "自动化触发邮件发送失败（\(rule.name)）：\(reason)", isError: true
                    )
                }
            }
        }
    }

    private func publishDesired(_ desired: Set<AssertionKind>) {
        guard desired != lastDesired else { return }
        lastDesired = desired
        onDesiredAssertionsChanged?(desired)
    }

    // MARK: - 触发条件判定

    private func isTriggered(_ trigger: RuleTrigger) -> Bool {
        switch trigger {
        case .timeWindow(let start, let end, let weekdays):
            return Self.isWithinTimeWindow(
                now: Date(),
                startMinutes: start,
                endMinutes: end,
                weekdays: weekdays
            )

        case .powerSource(let onAC):
            return Self.isOnACPower() == onAC

        case .appRunning(let bundleIdentifier, _):
            guard !bundleIdentifier.isEmpty else { return false }
            return NSWorkspace.shared.runningApplications.contains {
                $0.bundleIdentifier == bundleIdentifier && !$0.isTerminated
            }

        case .batteryBelow(let percent):
            guard let current = Self.batteryPercent() else { return false }
            return current < percent

        case .lowPowerMode(let enabled):
            return ProcessInfo.processInfo.isLowPowerModeEnabled == enabled

        case .externalDisplay(let connected):
            return (NSScreen.screens.count > 1) == connected

        case .frontmostApp(let bundleIdentifier, _):
            guard !bundleIdentifier.isEmpty else { return false }
            return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleIdentifier

        case .cpuLoadAbove(let percent):
            return Self.cpuLoadPercent() >= Double(max(1, percent))
        }
    }

    /// 判定当前时间是否落在时间窗口内。支持跨零点（如 22:00–06:00）。
    static func isWithinTimeWindow(
        now: Date,
        startMinutes: Int,
        endMinutes: Int,
        weekdays: Set<Int>,
        calendar: Calendar = .current
    ) -> Bool {
        let components = calendar.dateComponents([.weekday, .hour, .minute], from: now)
        guard let weekday = components.weekday, let hour = components.hour, let minute = components.minute else {
            return false
        }
        // Calendar 的 weekday 是 1=周日…7=周六，转成 0=周日…6=周六。
        let dayIndex = weekday - 1
        let currentMinutes = hour * 60 + minute

        if startMinutes == endMinutes { return false }

        if startMinutes < endMinutes {
            // 同日区间：需要所在的这一天被选中。
            guard weekdays.isEmpty || weekdays.contains(dayIndex) else { return false }
            return currentMinutes >= startMinutes && currentMinutes < endMinutes
        } else {
            // 跨零点区间：前半段属于「当天」，后半段属于「次日」。
            let previousDay = (dayIndex + 6) % 7
            if currentMinutes >= startMinutes {
                return weekdays.isEmpty || weekdays.contains(dayIndex)
            }
            if currentMinutes < endMinutes {
                return weekdays.isEmpty || weekdays.contains(previousDay)
            }
            return false
        }
    }

    /// 当前电池电量百分比；没有电池（台式机或读不到）时返回 nil。
    static func batteryPercent() -> Int? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any] else { continue }
            if let type = description[kIOPSTypeKey] as? String,
               type != kIOPSInternalBatteryType { continue }
            guard let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int,
                  maximum > 0 else { continue }
            return Int((Double(current) / Double(maximum) * 100).rounded())
        }
        return nil
    }

    /// 1 分钟平均负载折算成 CPU 百分比（按活动核心数归一化）。
    static func cpuLoadPercent() -> Double {
        var loads = [Double](repeating: 0, count: 3)
        let count = getloadavg(&loads, 3)
        guard count > 0 else { return 0 }
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        return loads[0] / Double(cores) * 100
    }

    static func isOnACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return false
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?
                .takeUnretainedValue() as? [String: Any] else { continue }
            if let state = description[kIOPSPowerSourceStateKey] as? String,
               state == kIOPSACPowerValue {
                return true
            }
        }
        return false
    }

    // MARK: - 持久化

    private func persist() {
        do {
            let encodable = rules.filter { $0.trigger.isPersistable }
            let data = try JSONEncoder().encode(encodable)
            UserDefaults.standard.set(data, forKey: storageKey)
        } catch {
            NSLog("[DeepSleep] 规则持久化失败：\(error.localizedDescription)")
        }
    }

    private func load() {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else {
            rules = []
            return
        }
        do {
            rules = try JSONDecoder().decode([AutomationRule].self, from: data)
        } catch {
            NSLog("[DeepSleep] 规则读取失败，已忽略：\(error.localizedDescription)")
            rules = []
        }
    }

    // MARK: - 编辑操作

    func add(_ rule: AutomationRule) {
        rules.append(rule)
    }

    func remove(_ rule: AutomationRule) {
        rules.removeAll { $0.id == rule.id }
        evaluate()
    }

    func update(_ rule: AutomationRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index] = rule
        evaluate()
    }

    func toggleEnabled(_ rule: AutomationRule) {
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[index].isEnabled.toggle()
        evaluate()
    }

    /// 把当前正在运行、且具有 bundle id 的应用列出来，供规则选择。
    static func runningApplications() -> [(bundleIdentifier: String, name: String)] {
        var seen: Set<String> = []
        var result: [(String, String)] = []
        for app in NSWorkspace.shared.runningApplications {
            guard let identifier = app.bundleIdentifier, !identifier.isEmpty else { continue }
            guard app.activationPolicy == .regular else { continue }
            guard !seen.contains(identifier) else { continue }
            seen.insert(identifier)
            result.append((identifier, app.localizedName ?? identifier))
        }
        return result.sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
    }
}
