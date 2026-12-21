//
//  DashboardFeatureCards.swift
//  Deep Sleep
//
//  总览页新增的功能卡片：定时与唤醒、服务器模式、自动化、温度与风扇、
//  开发者服务、Mini Uptime。
//
//  这些卡片和原有卡片一样由用户排布（顺序 / 显隐），所以每张都是独立的
//  SectionCard，标题栏右侧只放一个「打开」入口，不在总览页里塞配置控件。
//

import SwiftUI

// MARK: - 共用小件

/// 总览特色卡片里的一个信息格。与原有环境卡片同样的视觉层级：
/// 小标题（带图标）、大数字/状态词、一行补充说明；颜色之外一定有文字。
struct DashboardInfoTile: View {

    let title: String
    let value: String
    var detail: String = ""
    var tint: Color = .primary
    var symbol: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            HStack(spacing: DS.Space.xs) {
                if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(value)
                .metricNumber(16)
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 卡片标题栏右侧的「打开」按钮。点它由 DashboardView 完成页面跳转。
struct DashboardOpenButton: View {

    var title: String = L10n.t("打开")
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: DS.Space.xxs) {
                Text(title)
                    .font(.caption.weight(.medium))
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(DS.Tone.info)
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
    }
}

/// 三列等宽信息格。总览页宽度变化时三列自己伸展，不固定像素。
private let dashboardThreeColumns = [
    GridItem(.flexible(), spacing: DS.Space.md),
    GridItem(.flexible(), spacing: DS.Space.md),
    GridItem(.flexible(), spacing: DS.Space.md)
]

private let dashboardTwoColumns = [
    GridItem(.flexible(), spacing: DS.Space.md),
    GridItem(.flexible(), spacing: DS.Space.md)
]

// MARK: - 定时与唤醒

struct DashboardScheduleCard: View {

    @EnvironmentObject private var controller: SleepController
    let onOpen: () -> Void

    var body: some View {
        SectionCard(
            title: L10n.t("定时与唤醒"),
            symbol: "clock.badge.checkmark",
            accent: DS.Tone.info,
            accessory: AnyView(DashboardOpenButton { onOpen() })
        ) {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let countdown = countdownText(until: controller.countdownDeadline, now: context.date)
                let hold = countdownText(until: controller.holdDeadline, now: context.date)
                LazyVGrid(columns: dashboardThreeColumns, alignment: .leading, spacing: DS.Space.md) {
                    DashboardInfoTile(
                        title: L10n.t("睡眠倒计时"),
                        value: controller.countdownDeadline == nil ? L10n.t("未设置") : countdown,
                        detail: controller.countdownDeadline == nil ? L10n.t("未启用") : L10n.t("进行中"),
                        tint: controller.countdownDeadline == nil ? DS.Tone.idle : DS.Tone.caution,
                        symbol: "timer"
                    )
                    DashboardInfoTile(
                        title: L10n.t("保持时长"),
                        value: controller.holdDeadline == nil ? L10n.t("未设置") : hold,
                        detail: controller.holdDeadline == nil ? L10n.t("未启用") : L10n.t("保持中"),
                        tint: controller.holdDeadline == nil ? DS.Tone.idle : DS.Tone.good,
                        symbol: "hourglass"
                    )
                    DashboardInfoTile(
                        title: L10n.t("预定唤醒"),
                        value: controller.scheduledWake?.formatted(
                            date: .abbreviated, time: .shortened
                        ) ?? L10n.t("未设置"),
                        detail: controller.scheduledWake == nil ? L10n.t("未启用") : L10n.t("已安排"),
                        tint: controller.scheduledWake == nil ? DS.Tone.idle : DS.Tone.info,
                        symbol: "sunrise"
                    )
                }
            }
        }
    }

    private func countdownText(until deadline: Date?, now: Date) -> String {
        guard let deadline else { return "" }
        let remaining = max(0, Int(deadline.timeIntervalSince(now)))
        let hours = remaining / 3600
        let minutes = (remaining % 3600) / 60
        let seconds = remaining % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

// MARK: - 服务器模式

struct DashboardServerModeCard: View {

    @ObservedObject private var mode = ServerModeController.shared
    let onOpen: () -> Void

    private var isActive: Bool { mode.phase != .off }

    private var statusTitle: String {
        switch mode.phase {
        case .off:            return L10n.t("未开启")
        case .starting:       return L10n.t("开启中…")
        case .locked:         return L10n.t("已熄屏锁定")
        case .waitingForIdle: return L10n.t("空闲倒计时中")
        }
    }

    private var idleMinutes: Int {
        max(1, Int(mode.idleThresholdSeconds / 60))
    }

    var body: some View {
        SectionCard(
            title: L10n.t("服务器模式"),
            symbol: "server.rack",
            accent: DS.Tone.info,
            accessory: AnyView(DashboardOpenButton { onOpen() })
        ) {
            LazyVGrid(columns: dashboardTwoColumns, alignment: .leading, spacing: DS.Space.md) {
                DashboardInfoTile(
                    title: L10n.t("当前状态"),
                    value: statusTitle,
                    detail: isActive && !mode.lastEventDescription.isEmpty
                        ? mode.lastEventDescription
                        : mode.idleDetectionMode.displayName,
                    tint: isActive ? DS.Tone.good : DS.Tone.idle,
                    symbol: "server.rack"
                )
                DashboardInfoTile(
                    title: L10n.t("空闲后关屏"),
                    value: L10n.f("{0} 分钟", idleMinutes),
                    detail: mode.idleDetectionMode.displayName,
                    tint: isActive ? DS.Tone.info : DS.Tone.idle,
                    symbol: "clock"
                )
            }
        }
    }
}

// MARK: - 自动化

struct DashboardAutomationCard: View {

    @ObservedObject var automation: AutomationEngine
    let onOpen: () -> Void

    private var enabledRules: [AutomationRule] {
        automation.rules.filter { $0.isEnabled }
    }

    private var satisfiedCount: Int {
        automation.satisfiedRuleIDs.count
    }

    private var ruleNames: String {
        let names = enabledRules.map(\.name)
        if names.isEmpty { return L10n.t("还没有启用的规则") }
        return names.joined(separator: "、")
    }

    var body: some View {
        SectionCard(
            title: L10n.t("自动化"),
            symbol: "gearshape.2",
            accent: DS.Tone.info,
            accessory: AnyView(DashboardOpenButton { onOpen() })
        ) {
            LazyVGrid(columns: dashboardThreeColumns, alignment: .leading, spacing: DS.Space.md) {
                DashboardInfoTile(
                    title: L10n.t("已启用规则"),
                    value: L10n.f("{0} 条", enabledRules.count),
                    detail: ruleNames,
                    tint: enabledRules.isEmpty ? DS.Tone.idle : DS.Tone.info,
                    symbol: "checklist"
                )
                DashboardInfoTile(
                    title: L10n.t("已触发规则"),
                    value: L10n.f("{0} 条", satisfiedCount),
                    detail: L10n.t("条件满足中"),
                    tint: satisfiedCount > 0 ? DS.Tone.good : DS.Tone.idle,
                    symbol: "bolt.fill"
                )
                DashboardInfoTile(
                    title: L10n.t("引擎状态"),
                    value: automation.isRunning ? L10n.t("运行中") : L10n.t("未运行"),
                    detail: automation.isRunning ? L10n.t("自动求值") : L10n.t("已停止"),
                    tint: automation.isRunning ? DS.Tone.good : DS.Tone.idle,
                    symbol: "gearshape.2"
                )
            }
        }
    }
}

// MARK: - 温度与风扇

struct DashboardThermalCard: View {

    @ObservedObject private var thermal = ThermalMonitor.shared
    @ObservedObject private var fans = FanController.shared
    let onOpen: () -> Void

    private var temperatureText: String {
        guard thermal.isAvailable, let hottest = thermal.hottestCelsius else {
            return L10n.t("不可用")
        }
        return String(format: "%.1f °C", hottest)
    }

    private var fanRPMText: String {
        guard !fans.fans.isEmpty else { return L10n.t("不可用") }
        let rpms = fans.fans.map(\.currentRPM)
        if let low = rpms.min(), let high = rpms.max(), low != high {
            return "\(low)-\(high) RPM"
        }
        return "\(rpms.first ?? 0) RPM"
    }

    private var fanDetail: String {
        if fans.fans.isEmpty { return L10n.t("未读取到风扇") }
        return fans.fans.map(\.name).joined(separator: "、")
    }

    var body: some View {
        SectionCard(
            title: L10n.t("温度与风扇"),
            symbol: "thermometer.medium",
            accent: DS.Tone.caution,
            accessory: AnyView(DashboardOpenButton { onOpen() })
        ) {
            LazyVGrid(columns: dashboardThreeColumns, alignment: .leading, spacing: DS.Space.md) {
                DashboardInfoTile(
                    title: L10n.t("最高温度"),
                    value: temperatureText,
                    detail: thermal.isOverEmergencyThreshold
                        ? L10n.t("过高")
                        : (thermal.isAvailable ? L10n.t("实时") : L10n.t("等待数据")),
                    tint: thermal.isOverEmergencyThreshold
                        ? DS.Tone.critical
                        : (thermal.isAvailable ? DS.Tone.info : DS.Tone.idle),
                    symbol: "thermometer.medium"
                )
                DashboardInfoTile(
                    title: L10n.t("风扇控制"),
                    value: fans.isEnabled ? L10n.t("已开启") : L10n.t("未开启"),
                    detail: fans.isEmergencyActive
                        ? L10n.t("紧急散热")
                        : L10n.f("{0} 个风扇", fans.fans.count),
                    tint: fans.isEmergencyActive
                        ? DS.Tone.critical
                        : (fans.isEnabled ? DS.Tone.good : DS.Tone.idle),
                    symbol: "fanblades.fill"
                )
                DashboardInfoTile(
                    title: L10n.t("风扇转速"),
                    value: fanRPMText,
                    detail: fanDetail,
                    tint: DS.Tone.info,
                    symbol: "wind"
                )
            }
        }
    }
}

// MARK: - 开发者服务

struct DashboardDevServicesCard: View {

    @ObservedObject private var service = DevToolsService.shared
    let onOpen: () -> Void

    private var adminerRunning: Bool {
        service.adminerState.status == .running || service.adminerState.status == .starting
    }

    private var runningNames: [String] {
        var names = service.runningInstallations().map(\.displayName)
        if adminerRunning { names.append("Adminer") }
        return names
    }

    var body: some View {
        SectionCard(
            title: L10n.t("开发者服务"),
            symbol: "hammer",
            accent: DS.Tone.info,
            accessory: AnyView(DashboardOpenButton { onOpen() })
        ) {
            LazyVGrid(columns: dashboardThreeColumns, alignment: .leading, spacing: DS.Space.md) {
                DashboardInfoTile(
                    title: L10n.t("运行中的服务"),
                    value: L10n.f("{0} 个", runningNames.count),
                    detail: runningNames.isEmpty
                        ? L10n.t("未运行任何服务")
                        : runningNames.joined(separator: "、"),
                    tint: runningNames.isEmpty ? DS.Tone.idle : DS.Tone.good,
                    symbol: "bolt.horizontal"
                )
                DashboardInfoTile(
                    title: "Adminer",
                    value: adminerRunning ? L10n.t("运行中") : L10n.t("未运行"),
                    detail: service.adminerVersion ?? L10n.t("未安装"),
                    tint: adminerRunning ? DS.Tone.good : DS.Tone.idle,
                    symbol: "tablecells"
                )
                DashboardInfoTile(
                    title: L10n.t("网站"),
                    value: L10n.f("{0} 个", service.sites.count),
                    detail: L10n.t("已配置站点"),
                    tint: service.sites.isEmpty ? DS.Tone.idle : DS.Tone.info,
                    symbol: "globe"
                )
            }
        }
    }
}

// MARK: - Mini Uptime

struct DashboardMiniUptimeCard: View {

    @ObservedObject private var service = MiniUptimeService.shared
    let onOpen: () -> Void

    private var enabledMonitors: [MiniUptimeMonitor] {
        service.monitors.filter { $0.config.isEnabled }
    }

    private var upCount: Int {
        enabledMonitors.filter { $0.status == .up }.count
    }

    private var downCount: Int {
        enabledMonitors.filter { $0.status == .down }.count
    }

    private var pendingCount: Int {
        enabledMonitors.filter { $0.status == .pending }.count
    }

    private var pausedCount: Int {
        service.monitors.filter { !$0.config.isEnabled }.count
    }

    /// 故障卡片的说明文字。没有任何启用的监控、或者都还没探测过时，
    /// 不能显示成「全部正常」——那是绿灯谎报。按真实状态分情况写。
    private var healthDetail: String {
        if downCount > 0 { return L10n.t("需要检查") }
        if enabledMonitors.isEmpty { return L10n.t("没有启用的监控") }
        if pendingCount > 0 { return L10n.f("{0} 项等待首次探测", pendingCount) }
        if pausedCount > 0 { return L10n.f("另有 {0} 项已暂停", pausedCount) }
        return L10n.t("全部正常")
    }

    private var healthTint: Color {
        if downCount > 0 { return DS.Tone.critical }
        if enabledMonitors.isEmpty || pendingCount > 0 { return DS.Tone.idle }
        return DS.Tone.good
    }

    private var runningDetail: String {
        if !service.isRunning { return L10n.t("未运行") }
        return service.isPaused ? L10n.t("已暂停") : L10n.t("监测中")
    }

    var body: some View {
        SectionCard(
            title: "Mini Uptime",
            symbol: "waveform.path.ecg",
            accent: DS.Tone.info,
            accessory: AnyView(DashboardOpenButton { onOpen() })
        ) {
            LazyVGrid(columns: dashboardThreeColumns, alignment: .leading, spacing: DS.Space.md) {
                DashboardInfoTile(
                    title: L10n.t("监控项"),
                    value: L10n.f("{0} 项", service.monitors.count),
                    detail: runningDetail,
                    tint: service.isRunning && !service.isPaused ? DS.Tone.info : DS.Tone.idle,
                    symbol: "list.bullet"
                )
                DashboardInfoTile(
                    title: L10n.t("正常"),
                    value: L10n.f("{0} 项", upCount),
                    detail: enabledMonitors.isEmpty ? L10n.t("没有启用的监控") : L10n.t("已启用监控"),
                    tint: upCount > 0 ? DS.Tone.good : DS.Tone.idle,
                    symbol: "checkmark.circle.fill"
                )
                DashboardInfoTile(
                    title: L10n.t("故障"),
                    value: L10n.f("{0} 项", downCount),
                    detail: healthDetail,
                    tint: healthTint,
                    symbol: "exclamationmark.triangle.fill"
                )
            }
        }
    }
}
