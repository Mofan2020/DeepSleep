//
//  AutomationRule.swift
//  Deep Sleep
//
//  自动化规则模型。让「管理睡眠」从手动开关变成可配置的自动行为。
//

import Foundation

/// 规则的触发条件。
enum RuleTrigger: Codable, Equatable, Hashable {
    /// 在指定的时间段内（跨零点自动处理），可限定星期几。
    case timeWindow(startMinutes: Int, endMinutes: Int, weekdays: Set<Int>)
    /// 电源状态变化：接入电源 / 使用电池。
    case powerSource(onAC: Bool)
    /// 指定应用正在运行时。
    case appRunning(bundleIdentifier: String, displayName: String)
    /// 电池电量低于指定百分比（没有电池的机器上永不成立）。
    case batteryBelow(percent: Int)
    /// 低电量模式的状态。
    case lowPowerMode(enabled: Bool)
    /// 是否连接了外接显示器（屏幕数量大于 1）。
    case externalDisplay(connected: Bool)
    /// 指定应用在前台（当前获得焦点）时。
    case frontmostApp(bundleIdentifier: String, displayName: String)
    /// 1 分钟平均 CPU 负载超过指定百分比。
    case cpuLoadAbove(percent: Int)

    var displayName: String {
        switch self {
        case .timeWindow(let start, let end, let weekdays):
            let dayText = weekdays.isEmpty || weekdays.count == 7
                ? "每天"
                : weekdays.sorted().map { RuleTrigger.weekdayName($0) }.joined(separator: "、")
            return "\(dayText) \(RuleTrigger.timeText(start)) – \(RuleTrigger.timeText(end))"
        case .powerSource(let onAC):
            return onAC ? "接入电源时" : "使用电池时"
        case .appRunning(_, let displayName):
            return L10n.f("{0} 正在运行时", displayName)
        case .batteryBelow(let percent):
            return L10n.f("电池电量低于 {0}%", percent)
        case .lowPowerMode(let enabled):
            return enabled ? L10n.t("低电量模式已开启") : L10n.t("低电量模式已关闭")
        case .externalDisplay(let connected):
            return connected ? L10n.t("连接外接显示器时") : L10n.t("未连接外接显示器时")
        case .frontmostApp(_, let displayName):
            return L10n.f("{0} 在前台时", displayName)
        case .cpuLoadAbove(let percent):
            return L10n.f("CPU 负载高于 {0}%", percent)
        }
    }

    var symbolName: String {
        switch self {
        case .timeWindow:  return "clock"
        case .powerSource: return "powerplug"
        case .appRunning:  return "app.badge"
        case .batteryBelow: return "battery.25"
        case .lowPowerMode: return "battery.50"
        case .externalDisplay: return "display"
        case .frontmostApp: return "macwindow"
        case .cpuLoadAbove: return "cpu"
        }
    }

    /// 规则是否可持久化（应用监视规则在目标应用不存在时会被丢弃）。
    var isPersistable: Bool {
        switch self {
        case .appRunning(let bundleIdentifier, _):
            return !bundleIdentifier.isEmpty
        case .frontmostApp(let bundleIdentifier, _):
            return !bundleIdentifier.isEmpty
        default:
            return true
        }
    }

    static func timeText(_ minutes: Int) -> String {
        let clamped = max(0, min(24 * 60 - 1, minutes))
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    static func weekdayName(_ index: Int) -> String {
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        guard index >= 0, index < names.count else { return "?" }
        return L10n.t("周") + names[index]
    }
}

/// 一条自动化规则。
struct AutomationRule: Identifiable, Codable, Equatable {
    var id: UUID = UUID()
    var name: String
    var isEnabled: Bool = true
    var trigger: RuleTrigger
    /// 规则生效时要保持的 assertion 集合。
    var assertions: Set<AssertionKind>
    /// 规则从「未满足」变为「满足」时是否发一封邮件通知。
    /// 默认 false —— 「满足 / 触发」是高频率事件，不开邮件 = 不会被邮件轰炸。
    /// 只有用户主动勾选才会发，且与邮件告警的全局开关独立。
    var notifyOnSatisfied: Bool = false

    /// 规则触发时是否顺便跑一轮智能进程调度评估。
    ///
    /// 为什么是 `Bool?` 而不是 `Bool`：`AutomationRule` 的 Codable 是合成的，
    /// 加一个非可选字段会让所有老存档解不出来（缺 key → decode 失败 →
    /// 用户的全部自动化规则静默消失）。可选字段走 `decodeIfPresent`，
    /// 老存档照常读，缺失时按 false 处理。
    var triggerScheduling: Bool?

    /// 以下动作同样是可选字段：老规则缺少这些 key 时照常解码。
    /// 触发时发一条系统通知。
    var actionNotify: Bool?
    /// 触发时立刻让 Mac 进入睡眠（会先释放断言，再由助手执行睡眠）。
    var actionSleepNow: Bool?
    /// 触发时打开一个链接或应用路径。
    var actionOpenURL: String?
    /// 触发时立即执行一条已配置的定时命令。
    var actionScheduledCommandID: UUID?
    /// 触发时启动或停止一个开发者工具服务实例。
    var actionDevToolServiceID: UUID?
    /// 开发者工具服务动作："start" 或 "stop"。
    var actionDevToolServiceOperation: String?

    /// 便于读的封装。
    var runsScheduling: Bool { triggerScheduling ?? false }
    var runsNotify: Bool { actionNotify ?? false }
    var runsSleepNow: Bool { actionSleepNow ?? false }
    var openURLString: String { (actionOpenURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    var devToolServiceOperation: String {
        actionDevToolServiceOperation == "stop" ? "stop" : "start"
    }

    /// 至少有一个动作（断言、邮件、调度或一次性动作）。
    var hasAnyAction: Bool {
        !assertions.isEmpty
            || runsScheduling
            || notifyOnSatisfied
            || runsNotify
            || runsSleepNow
            || !openURLString.isEmpty
            || actionScheduledCommandID != nil
            || actionDevToolServiceID != nil
    }

    var summary: String {
        var parts: [String] = []
        if !assertions.isEmpty {
            parts.append(assertions
                .sorted { $0.rawValue < $1.rawValue }
                .map(\.title)
                .joined(separator: " + "))
        }
        if runsScheduling {
            parts.append(L10n.t("跑一次智能调度"))
        }
        if runsNotify {
            parts.append(L10n.t("发系统通知"))
        }
        if actionScheduledCommandID != nil {
            parts.append(L10n.t("执行定时命令"))
        }
        if actionDevToolServiceID != nil {
            parts.append(devToolServiceOperation == "stop" ? L10n.t("停止开发者工具服务") : L10n.t("启动开发者工具服务"))
        }
        if runsSleepNow {
            parts.append(L10n.t("立即睡眠"))
        }
        if !openURLString.isEmpty {
            parts.append(L10n.t("打开链接"))
        }
        return parts.isEmpty ? L10n.t("未选择动作") : parts.joined(separator: " + ")
    }
}

/// 内置规则模板，让用户不必从零配置。
enum RuleTemplate {
    static func all() -> [AutomationRule] {
        [
            AutomationRule(
                name: "工作时间保持在线",
                trigger: .timeWindow(startMinutes: 9 * 60, endMinutes: 18 * 60, weekdays: [2, 3, 4, 5, 6]),
                assertions: [.preventIdleSystemSleep]
            ),
            AutomationRule(
                name: "接电源时不合盖睡眠",
                trigger: .powerSource(onAC: true),
                assertions: [.preventIdleSystemSleep, .preventIdleDisplaySleep]
            ),
            AutomationRule(
                name: "演示时屏幕常亮",
                trigger: .powerSource(onAC: true),
                assertions: [.preventIdleDisplaySleep]
            ),
            AutomationRule(
                name: "外接显示器时保持常亮",
                trigger: .externalDisplay(connected: true),
                assertions: [.preventIdleDisplaySleep]
            ),
            AutomationRule(
                name: "低电量时提醒",
                trigger: .batteryBelow(percent: 20),
                assertions: [],
                actionNotify: true
            ),
            AutomationRule(
                name: "高负载时调整优先级",
                trigger: .cpuLoadAbove(percent: 80),
                assertions: [],
                triggerScheduling: true
            ),
            AutomationRule(
                name: "接入电源时阻止磁盘休眠",
                trigger: .powerSource(onAC: true),
                assertions: [.preventDiskIdle]
            )
        ]
    }
}
