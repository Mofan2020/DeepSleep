//
//  DashboardLayout.swift
//  Deep Sleep
//
//  总览页卡片的显示顺序与显隐。纯数据 + UserDefaults 持久化，不依赖 SwiftUI。
//
//  为什么单独建模：
//  - 用户可自由排布卡片，同时要能恢复默认；默认顺序与「哪张卡叫什么」只写在这里一份。
//  - 新增卡片时旧存档自动补齐（缺的卡片追加到显示列表末尾），不需要迁移脚本。
//  - 单测可以脱离界面验证归一化、排序、显隐与恢复默认。
//

import Foundation

// MARK: - 卡片种类

/// 总览页可排布的功能卡片。`allCases` 的顺序就是默认布局顺序。
enum DashboardCardKind: String, CaseIterable, Identifiable, Hashable {
    case quickAccess
    case assertions
    case system
    case schedule
    case serverMode
    case automation
    case thermal
    case devServices
    case miniUptime
    case environment
    case recentEvents

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quickAccess:  return L10n.t("快速访问")
        case .assertions:   return L10n.t("保持清醒")
        case .system:       return L10n.t("系统监控")
        case .schedule:     return L10n.t("定时与唤醒")
        case .serverMode:   return L10n.t("服务器模式")
        case .automation:   return L10n.t("自动化")
        case .thermal:      return L10n.t("温度与风扇")
        case .devServices:  return L10n.t("开发者服务")
        case .miniUptime:   return L10n.t("Mini Uptime")
        case .environment:  return L10n.t("环境")
        case .recentEvents: return L10n.t("最近事件")
        }
    }

    /// 布局编辑器里的一句话说明。只描述这一块显示什么，不写原理。
    var subtitle: String {
        switch self {
        case .quickAccess:  return L10n.t("工具箱里置顶的工具")
        case .assertions:   return L10n.t("四项保持能力的开关")
        case .system:       return L10n.t("CPU、内存、磁盘与网络")
        case .schedule:     return L10n.t("睡眠倒计时、保持时长与预定唤醒")
        case .serverMode:   return L10n.t("永不睡眠与自动锁屏状态")
        case .automation:   return L10n.t("规则数量与触发情况")
        case .thermal:      return L10n.t("当前最高温与风扇转速")
        case .devServices:  return L10n.t("运行中的本地开发者服务")
        case .miniUptime:   return L10n.t("监控项在线状态")
        case .environment:  return L10n.t("电源、自动化与完全控制")
        case .recentEvents: return L10n.t("最近几条运行记录")
        }
    }

    var symbol: String {
        switch self {
        case .quickAccess:  return "pin.fill"
        case .assertions:   return "moon.zzz.fill"
        case .system:       return "gauge.with.dots.needle.50percent"
        case .schedule:     return "clock.badge.checkmark"
        case .serverMode:   return "server.rack"
        case .automation:   return "gearshape.2"
        case .thermal:      return "thermometer.medium"
        case .devServices:  return "hammer"
        case .miniUptime:   return "waveform.path.ecg"
        case .environment:  return "info.circle"
        case .recentEvents: return "clock.arrow.circlepath"
        }
    }
}

// MARK: - 布局

/// 总览布局：`visible` 是用户排好的显示顺序，`hidden` 是被隐藏的卡片。
struct DashboardLayout: Codable, Equatable {

    /// 显示中的卡片 ID，顺序就是仪表盘上的顺序。
    var visible: [String]
    /// 已隐藏的卡片 ID。恢复显示时接到 `visible` 末尾。
    var hidden: [String]

    /// 归一化构造：去掉未知 ID 与重复项；旧存档里缺少的新卡片按 canonical
    /// 顺序补到显示列表末尾 —— 新功能不会因为存档是旧版本就永远不出现。
    init(visible: [String], hidden: [String]) {
        var seen = Set<String>()
        var normalizedVisible: [String] = []
        for id in visible where DashboardCardKind(rawValue: id) != nil && !seen.contains(id) {
            seen.insert(id)
            normalizedVisible.append(id)
        }
        var normalizedHidden: [String] = []
        for id in hidden where DashboardCardKind(rawValue: id) != nil && !seen.contains(id) {
            seen.insert(id)
            normalizedHidden.append(id)
        }
        for card in DashboardCardKind.allCases where !seen.contains(card.rawValue) {
            seen.insert(card.rawValue)
            normalizedVisible.append(card.rawValue)
        }
        self.visible = normalizedVisible
        self.hidden = normalizedHidden
    }

    /// 默认布局：全部显示，按枚举顺序。
    static let `default` = DashboardLayout(
        visible: DashboardCardKind.allCases.map(\.rawValue),
        hidden: []
    )

    /// 当前是否就是默认布局（全部显示且顺序为默认顺序）。
    var isDefault: Bool { self == DashboardLayout.default }

    /// 显示中的卡片（按用户顺序）。
    var visibleCards: [DashboardCardKind] {
        visible.compactMap { DashboardCardKind(rawValue: $0) }
    }

    /// 已隐藏的卡片（按隐藏顺序）。
    var hiddenCards: [DashboardCardKind] {
        hidden.compactMap { DashboardCardKind(rawValue: $0) }
    }

    /// 某张卡当前是否显示。
    func isVisible(_ card: DashboardCardKind) -> Bool {
        visible.contains(card.rawValue)
    }

    /// 隐藏一张卡：从显示列表移除，追加到隐藏列表。
    func hiding(_ card: DashboardCardKind) -> DashboardLayout {
        guard isVisible(card) else { return self }
        let newVisible = visible.filter { $0 != card.rawValue }
        var newHidden = hidden.filter { $0 != card.rawValue }
        newHidden.append(card.rawValue)
        return DashboardLayout(visible: newVisible, hidden: newHidden)
    }

    /// 重新显示一张卡：从隐藏列表移除，接到显示列表末尾。
    func showing(_ card: DashboardCardKind) -> DashboardLayout {
        guard !isVisible(card) else { return self }
        let newHidden = hidden.filter { $0 != card.rawValue }
        let newVisible = visible + [card.rawValue]
        return DashboardLayout(visible: newVisible, hidden: newHidden)
    }

    /// 拖动排序：语义与 SwiftUI `ForEach.onMove` 一致。
    func movingVisible(fromOffsets source: IndexSet, toOffset destination: Int) -> DashboardLayout {
        var cards = visible
        let moving = source.sorted().compactMap { $0 < cards.count ? cards[$0] : nil }
        guard !moving.isEmpty else { return self }
        var remaining = cards.enumerated()
            .filter { !source.contains($0.offset) }
            .map(\.element)
        let removedBeforeDestination = source.filter { $0 < destination }.count
        let insertionIndex = max(0, min(remaining.count, destination - removedBeforeDestination))
        remaining.insert(contentsOf: moving, at: insertionIndex)
        cards = remaining
        return DashboardLayout(visible: cards, hidden: hidden)
    }

    /// 上移 / 下移一张卡（`offset` 为 -1 / +1）。到头时原样返回。
    func movingVisible(_ card: DashboardCardKind, by offset: Int) -> DashboardLayout {
        guard let index = visible.firstIndex(of: card.rawValue) else { return self }
        let target = index + offset
        guard target >= 0, target < visible.count else { return self }
        var cards = visible
        cards.swapAt(index, target)
        return DashboardLayout(visible: cards, hidden: hidden)
    }
}

// MARK: - 持久化

/// UserDefaults 读写。键名带 `.v1` 方便以后改结构并存。
enum DashboardLayoutStore {

    static let storageKey = "com.skyc8266.deepsleep.dashboardLayout.v1"

    static func load(defaults: UserDefaults = .standard) -> DashboardLayout {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(DashboardLayout.self, from: data) else {
            return .default
        }
        // 解码后重新归一化：手改过、或新版本加了卡片。
        return DashboardLayout(visible: decoded.visible, hidden: decoded.hidden)
    }

    static func save(_ layout: DashboardLayout, defaults: UserDefaults = .standard) {
        guard let data = encode(layout) else { return }
        defaults.set(data, forKey: storageKey)
    }

    /// 固定键序输出，同样内容永远得到同一份字节。
    private static func encode(_ layout: DashboardLayout) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(layout)
    }
}
