//
//  DiagnosticFocus.swift
//  Deep Sleep
//
//  问题导向诊断的聚焦层：用户选一个症状 → 从现有报告里挑出相关条目 → 给一个结论。
//
//  三条边界（都很容易在后续改动里被破坏，所以写在最前面）：
//
//  1. **不采数据、不判阈值。** 采集在 DeviceDiagnostics.swift，判定在
//     Shared/DiagnosticModel.swift、DiagnosticsExtras.swift、DiagnosticsExtras2.swift。
//     这里只做「挑条目」与「聚合结论」。复制一份阈值就会有两份真相，
//     早晚对不上，而且对着报告看不出是哪一份错的。
//
//  2. **不新造 id。** 症状映射里的每个 id 都必须是上面三个文件真实产出的
//     `DiagnosticItem.id`。scripts/test-diagnostic-focus.swift 会回读那三个源文件，
//     把实际出现的 id 抽出来核对映射 —— 写错一个字、或者凭文案猜一个 id，
//     测试当场红。改映射时先想清楚那个 id 到底存不存在。
//
//  3. **读不到不等于正常。** 采集层读不到时会把条目写成
//     `无法读取（原因）`，严重度仍是 info（见 DiagnosticModel.unavailable）。
//     如果这里按「severity == info 就是正常」聚合，整块读不到的症状会被报成
//     「全部正常」—— 那是最糟的一种错：用户以为查过了，其实什么都没查到。
//     所以先按值的写法分出「读不到」，再只看能读到的部分下结论；
//     全部读不到、或者根本没用相关条目时，结论是「无法判断」。
//
//  数据流：DiagnosticReport（全量，已由现有采集与判定产出）
//          → DiagnosticFocus.focus(report, on: symptom)
//          → DiagnosticFocusResult（聚焦报告 + 结论 + 去重后的建议）
//

import Foundation

// MARK: - 症状

/// 用户能选的「哪里不舒服」。
///
/// rawValue 是稳定标识：存进存档、写进日志都用它，不进界面、不进翻译表。
/// 界面上显示的是 `title`，说明是 `scopeNote`。
public enum DiagnosticSymptom: String, CaseIterable, Identifiable, Codable {
    /// 机器卡顿或 CPU 忙。
    case slow
    /// 内存紧张。
    case memory
    /// 磁盘空间不足。
    case disk
    /// 网络或 DNS 异常。
    case network
    /// 睡眠或唤醒异常。
    case sleep
    /// 电池、温度或散热异常。
    case thermal
    /// 安全或隐私配置。
    case security
    /// 启动项或后台项目异常。
    case startup

    public var id: String { rawValue }

    /// 选择器上显示的名字。中文原文就是翻译 key。
    public var title: String {
        switch self {
        case .slow:     return L10n.t("机器卡顿或 CPU 忙")
        case .memory:   return L10n.t("内存紧张")
        case .disk:     return L10n.t("磁盘空间不足")
        case .network:  return L10n.t("网络或 DNS 异常")
        case .sleep:    return L10n.t("睡眠或唤醒异常")
        case .thermal:  return L10n.t("电池、温度或散热异常")
        case .security: return L10n.t("安全或隐私配置")
        case .startup:  return L10n.t("启动项或后台项目异常")
        }
    }

    /// 选中之后告诉用户「会看哪些东西」。
    ///
    /// 为什么要有这一句：用户选「内存紧张」时预期是看到内存相关的结论，
    /// 结果里忽然冒出交换空间和进程排行，没有这句会以为是别的问题混进来了。
    public var scopeNote: String {
        switch self {
        case .slow:
            return L10n.t("看系统负载、单进程 CPU 占用与内存占用前几名。")
        case .memory:
            return L10n.t("看内存使用率、交换空间与内存占用最高的进程。")
        case .disk:
            return L10n.t("看各卷剩余空间、APFS 本地快照、Time Machine 备份与磁盘健康。")
        case .network:
            return L10n.t("看 DNS 配置、网络服务、VPN、网络扩展与系统代理。")
        case .sleep:
            return L10n.t("看电源断言、节能设置与阻止睡眠的程序。")
        case .thermal:
            return L10n.t("看电池健康与最高传感器温度。")
        case .security:
            return L10n.t("看 SIP、Gatekeeper、FileVault、防火墙与现有安全检查项。")
        case .startup:
            return L10n.t("看开机自启项、登录项与没跑起来的后台项目。")
        }
    }

    /// SF Symbol 名。模型层不 import SwiftUI，只放名字。
    public var symbolName: String {
        switch self {
        case .slow:     return "speedometer"
        case .memory:   return "memorychip"
        case .disk:     return "internaldrive"
        case .network:  return "network"
        case .sleep:    return "moon.zzz"
        case .thermal:  return "thermometer.medium"
        case .security: return "lock.shield"
        case .startup:  return "power"
        }
    }
}

// MARK: - 选择器

/// 一条「从报告里挑条目」的规则。
///
/// 为什么需要前缀：`storage.volume.0`、`storage.volume.1` 是按序号生成的 id
/// （见 DiagnosticModel.storageSection），卷的数量在每台机器上都不同，
/// 不可能逐个写死。
public enum DiagnosticItemSelector: Equatable {
    /// 精确匹配一个条目 id。
    case id(String)
    /// 按前缀匹配。只用于按序号生成的 id。
    case idPrefix(String)

    public func matches(_ itemID: String) -> Bool {
        switch self {
        case .id(let value):
            return itemID == value
        case .idPrefix(let value):
            return itemID.hasPrefix(value)
        }
    }

    /// 测试失败时打的字样。`*` 表示前缀。
    public var pattern: String {
        switch self {
        case .id(let value):      return value
        case .idPrefix(let value): return value + "*"
        }
    }
}

// MARK: - 结论

/// 聚焦之后的一句话结论。
///
/// 为什么不是一个 `DiagnosticSeverity`：读不到与正常是两件事，
/// 用严重度表达不了「能读到的都正常、但还有读不到的」这种状态 ——
/// 而那恰恰是最需要说清楚的一种。
public enum DiagnosticFocusVerdict: Equatable {

    /// 挑出来的条目里有需要处理的问题。
    /// - Parameters:
    ///   - highest: 最高严重度（标题结论用它）。
    ///   - criticalCount / warningCount: 只统计能读到的条目。
    ///   - unreadableCount: 另有几条读不到（不能忽略，否则结论看起来比实际完整）。
    case problems(highest: DiagnosticSeverity,
                  criticalCount: Int,
                  warningCount: Int,
                  unreadableCount: Int)

    /// 挑出来的条目全部能读到，且都没有问题。
    case normal(checkedCount: Int)

    /// 能读到的都正常，但还有读不到的 —— 不能报「全部正常」。
    case incomplete(checkedCount: Int, unreadableCount: Int)

    /// 无法判断：没有相关条目，或者相关条目全部读不到。`reason` 是给人看的原因。
    case undetermined(reason: String)

    /// 标题结论。界面上单独一行大字。
    public var headline: String {
        switch self {
        case .problems(let highest, let criticalCount, let warningCount, _):
            if highest == .critical {
                return L10n.f("发现 {0} 项严重问题", criticalCount)
            }
            return L10n.f("发现 {0} 项需要注意的问题", warningCount)
        case .normal(let checkedCount):
            return L10n.f("相关 {0} 项检查都正常", checkedCount)
        case .incomplete:
            return L10n.t("无法完整判断")
        case .undetermined:
            return L10n.t("无法判断")
        }
    }

    /// 标题下面的一行补充。正常时为空串。
    public var detail: String {
        switch self {
        case .problems(_, _, _, let unreadableCount):
            guard unreadableCount > 0 else { return "" }
            return L10n.f("另有 {0} 项无法读取，结论只覆盖能读到的部分。", unreadableCount)
        case .normal:
            return ""
        case .incomplete(let checkedCount, let unreadableCount):
            return L10n.f("能读到的 {0} 项都正常，另有 {1} 项读不到，不能当成全部正常。",
                          checkedCount, unreadableCount)
        case .undetermined(let reason):
            return reason
        }
    }

    /// 界面上配色用的严重度。`nil` 表示无法判断（用中性色）。
    public var severity: DiagnosticSeverity? {
        switch self {
        case .problems(let highest, _, _, _): return highest
        case .normal:                          return .info
        case .incomplete, .undetermined:       return nil
        }
    }

    /// 是不是「没有问题」。只有真正查全了才算。
    public var isHealthy: Bool {
        if case .normal = self { return true }
        return false
    }

    /// 能不能下结论。`false` 时界面上不要再出现「正常 / 全部正常」这类字样。
    public var isConclusive: Bool {
        switch self {
        case .problems, .normal: return true
        case .incomplete, .undetermined: return false
        }
    }
}

// MARK: - 结果

/// 聚焦结果：结论 + 只含相关条目的报告 + 去重后的建议。
public struct DiagnosticFocusResult: Equatable {

    public let symptom: DiagnosticSymptom
    public let verdict: DiagnosticFocusVerdict

    /// 只保留相关条目的报告。分组顺序、组内顺序、条目内容（含严重度、建议、
    /// 详情）全部沿用原报告 —— 聚焦只做减法，不改任何一条的内容。
    /// 空分组会被去掉。
    public let focusedReport: DiagnosticReport

    /// 命中条目的 id，按报告里的顺序。
    public let matchedItemIDs: [String]

    /// 命中条目里读不到的 id。
    public let unreadableItemIDs: [String]

    /// 命中条目里能读到的 id。
    public let readableItemIDs: [String]

    /// 问题项（能读到的部分）的处理建议，已去重、保持报告顺序。
    /// 为什么会重复：同一个建议常挂在一组条目上（内存使用率与交换空间都指向
    /// 「关掉占用最大的应用」），原样列出来会把建议区刷成同一句话。
    public let suggestions: [String]

    /// 命中条目总数。
    public var matchedCount: Int { matchedItemIDs.count }

    /// 一句话摘要（写进聚焦报告的 `summary`，也用于复制文本）。
    public var summary: String { focusedReport.summary }
}

// MARK: - 聚焦

public enum DiagnosticFocus {

    /// 「读不到」的唯一约定。
    ///
    /// 采集层与判定层把读不到的条目写成 `无法读取（原因）`、严重度留在 info
    /// （DiagnosticModel.unavailable / DiagnosticsExtras.unavailableItem /
    /// DiagnosticsExtras2.unavailableItem 三处都是这个写法）。
    /// 这个前缀是**原文**，不走 L10n：报告里的值本身就是固定中文字样，
    /// 翻译表里也有这一条，但判断依据必须是生产者的字面写法。
    public static let unreadableValuePrefix = "无法读取"

    /// 这条是不是「读不到」。
    public static func isUnreadable(_ item: DiagnosticItem) -> Bool {
        item.value.hasPrefix(unreadableValuePrefix)
    }

    // MARK: 症状 → 现有条目

    /// 症状到现有报告条目的映射。
    ///
    /// 每个 id 都有出处（写在这里是为了以后改的人不用翻三个文件）：
    ///
    /// - `hw.*` / `storage.*` / `sw.*` / `sec.*` / `proc.*`
    ///   → Shared/DiagnosticModel.swift 的判定层
    /// - `dg.*` → DeepSleep/Core/DiagnosticsExtras.swift
    /// - `dg2.*` → DeepSleep/Core/DiagnosticsExtras2.swift
    public static func selectors(for symptom: DiagnosticSymptom) -> [DiagnosticItemSelector] {
        switch symptom {
        case .slow:
            // 负载、CPU 占用排行、内存占用排行（卡顿常见的另一半原因）、CPU 拓扑（判断负载够不够高）。
            return [
                .id("proc.load"),
                .id("proc.top"),
                .id("dg.top_cpu"),
                .id("dg.cpu_cores")
            ]

        case .memory:
            // 内存使用率、交换空间、内存容量、内存占用排行、交换空间容量。
            return [
                .id("hw.memory_usage"),
                .id("hw.swap"),
                .id("hw.memory"),
                .id("proc.top"),
                .id("dg2.swap_capacity")
            ]

        case .disk:
            // storage.volume.N 是按卷序号生成的，用前缀同时覆盖 storage.volumes
            // （一个卷都没读到时的那条）与每个卷。
            return [
                .idPrefix("storage.volume"),
                .id("dg.smart"),
                .id("dg.inode"),
                .id("dg2.snapshots"),
                .id("dg2.timemachine"),
                .id("dg2.spotlight")
            ]

        case .network:
            // DNS、网络服务与接口、VPN、网络扩展、TCP 缓冲区、系统代理。
            return [
                .id("dg2.dns"),
                .id("dg2.network_services"),
                .id("dg2.vpn"),
                .id("dg2.network_extensions"),
                .id("dg2.tcp_buffers"),
                .id("sec.proxy")
            ]

        case .sleep:
            // 电源断言、节能设置、阻止睡眠的程序、定时唤醒、电源来源。
            return [
                .id("sec.assertions"),
                .id("sec.energy"),
                .id("dg.sleep_blockers"),
                .id("dg.scheduled_wake"),
                .id("dg.power_source")
            ]

        case .thermal:
            // 电池健康、ioreg 电池读数、最高传感器温度、SMC 在位情况。
            return [
                .id("storage.battery"),
                .id("dg2.battery_ioreg"),
                .id("hw.temperature"),
                .id("dg.smc")
            ]

        case .security:
            // 四个开关型安全配置 + 隔离文件、安全虚拟内存、激活锁、XProtect、
            // 描述文件、安全代理。
            return [
                .id("sec.sip"),
                .id("sec.gatekeeper"),
                .id("sec.filevault"),
                .id("sec.firewall"),
                .id("sec.quarantine"),
                .id("dg.secure_memory"),
                .id("dg.activation_lock"),
                .id("dg2.xprotect"),
                .id("dg2.profiles"),
                .id("dg2.security_agents")
            ]

        case .startup:
            // 自启项计数、第三方开机项、登录项、后台项目、没跑起来的自启项。
            return [
                .id("sec.launch"),
                .id("dg.launch_items"),
                .id("dg2.login_items"),
                .id("dg2.background_items"),
                .id("dg2.launch_failures")
            ]
        }
    }

    // MARK: 聚焦

    /// 从一份全量报告里挑出与症状相关的条目并下结论。
    ///
    /// 纯函数：同一份报告 + 同一个症状，永远得到同样的结果。
    public static func focus(_ report: DiagnosticReport,
                             on symptom: DiagnosticSymptom) -> DiagnosticFocusResult {
        let selectors = selectors(for: symptom)

        var focusedSections: [DiagnosticSection] = []
        var matched: [DiagnosticItem] = []

        for section in report.sections {
            let items = section.items.filter { item in
                selectors.contains { $0.matches(item.id) }
            }
            guard !items.isEmpty else { continue }
            // 分组 id / 标题 / 图标沿用原样，只换条目集合。
            focusedSections.append(DiagnosticSection(id: section.id,
                                                     title: section.title,
                                                     icon: section.icon,
                                                     items: items))
            matched.append(contentsOf: items)
        }

        let unreadable = matched.filter(isUnreadable)
        let readable = matched.filter { !isUnreadable($0) }
        // 读不到的条目一律不参与「有没有问题」的统计 —— 它的严重度是 info，
        // 但那表示「不知道」，不表示「正常」。
        let problems = readable.filter { $0.severity != .info }
        let criticalCount = problems.filter { $0.severity == .critical }.count
        let warningCount = problems.filter { $0.severity == .warning }.count

        let verdict: DiagnosticFocusVerdict
        if matched.isEmpty {
            verdict = .undetermined(reason: L10n.t("现有报告里没有与这个问题相关的检查项。"))
        } else if readable.isEmpty {
            verdict = .undetermined(reason: L10n.f("相关 {0} 项检查都读不到，无法判断。",
                                                  unreadable.count))
        } else if !problems.isEmpty {
            verdict = .problems(highest: criticalCount > 0 ? .critical : .warning,
                                criticalCount: criticalCount,
                                warningCount: warningCount,
                                unreadableCount: unreadable.count)
        } else if unreadable.isEmpty {
            verdict = .normal(checkedCount: readable.count)
        } else {
            verdict = .incomplete(checkedCount: readable.count, unreadableCount: unreadable.count)
        }

        let focusedReport = DiagnosticReport(
            generatedAt: report.generatedAt,
            sections: focusedSections,
            summary: summaryText(verdict: verdict,
                                 matchedCount: matched.count,
                                 problemCount: problems.count,
                                 unreadableCount: unreadable.count))

        return DiagnosticFocusResult(
            symptom: symptom,
            verdict: verdict,
            focusedReport: focusedReport,
            matchedItemIDs: matched.map(\.id),
            unreadableItemIDs: unreadable.map(\.id),
            readableItemIDs: readable.map(\.id),
            suggestions: deduplicatedSuggestions(from: problems))
    }

    // MARK: 内部

    /// 建议去重：按出现顺序保留第一次出现的那条。
    ///
    /// 比较用去掉首尾空白后的文本（同一句话有时带上不同的换行缩进），
    /// 输出也用去掉空白后的文本 —— 界面上不该出现只剩空格的建议。
    static func deduplicatedSuggestions(from items: [DiagnosticItem]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            guard let raw = item.suggestion else { continue }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }

    /// 聚焦报告的摘要句。
    ///
    /// 注意不能复用 `DiagnosticReport.summaryText(for:)`：那句话在零问题时写
    /// 「全部正常」，而这里零问题也可能是「没查到」或「只查到一部分」。
    static func summaryText(verdict: DiagnosticFocusVerdict,
                            matchedCount: Int,
                            problemCount: Int,
                            unreadableCount: Int) -> String {
        switch verdict {
        case .problems:
            return L10n.f("相关检查 {0} 项，其中 {1} 项需要处理。", matchedCount, problemCount)
        case .normal:
            return L10n.f("相关检查 {0} 项，没有发现问题。", matchedCount)
        case .incomplete:
            return L10n.f("相关检查 {0} 项，能读到的都正常，另有 {1} 项读不到。",
                          matchedCount, unreadableCount)
        case .undetermined(let reason):
            return reason
        }
    }
}
