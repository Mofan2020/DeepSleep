//
//  ToolboxLayout.swift
//  Deep Sleep
//
//  工具箱的排序状态：置顶组 + 未置顶组，以及它的持久化。
//
//  这个文件**不 import SwiftUI** —— 纯数据 + 纯规则。
// 这么做是为了让 scripts/test-toolbox-layout.swift 能直接编译**真实源码**
// 来测这套规则，而不是抄一份副本（副本会漂移）。
// 界面上用到的东西（SF Symbol、badge、对应哪个 SidebarItem）都在
// ToolboxView.swift 里，用 extension 补上。
//

import Foundation

// MARK: - 工具 ID

/// 工具箱里的一个工具。
///
/// rawValue 是持久化用的 ID（存进 `toolbox.layout.v1`），不要随便改。
/// 声明顺序 = canonical 顺序 = 「重置排序」的还原目标。
enum ToolboxTool: String, CaseIterable, Identifiable, Hashable {
    case nice
    case hosts
    case quarantine
    case aiKeepAlive
    /// 音频控制（实验性）：逐应用音量调节。
    case audioControl
    /// 图片超分：把图片放大 2–4 倍，多种算法可选。
    case imageUpscale
    /// 权限工具（chmod）：按需算出权限值，写到指定路径，可撤销。
    case chmod
    /// 代码签名：检查 app / 可执行文件的签名，或用证书重新签名。
    case codeSign
    /// lsof：查端口 / 文件被哪个进程占用。
    case lsof
    /// Shell 配置：读写 .zshrc / .zprofile 等启动文件。
    case shellConfig
    /// 设备诊断：对本机做一次全面体检，产出分组报告与处理建议。
    case deviceDiagnostics
    /// WOL：扫描局域网设备，向选定设备发送唤醒魔术包。
    case wakeOnLAN
    /// 智能进程调度：按三层规则自动调整进程优先级。
    case processScheduling
    /// Plist 编辑器：树形浏览、键解释、可视化编辑。
    case plistEditor
    /// Hermes Web 面板：执行 hermes webapp 打开工作台。
    case hermesWeb
    /// Mini Uptime：网站与端口的可用性监控，带本机 WebUI。
    case miniUptime
    /// 网络工具：图形化执行 Whois、DNS 查询与 Ping。
    case networkTools
    /// DDNS：把域名记录自动指向本机当前公网 IPv4 / IPv6。
    case ddns
    /// 证书中心：自签 CA、系统信任、签发与续期各类证书。从工具箱进入。
    case certificates
    /// TrustMe：DeepSleep 签名证书信任修复 + 钥匙串条目授权。从工具箱进入。
    case trustMe
    /// 照片管理：监听文件夹，把新放入的图片与视频静默导入系统「照片」。
    case photoManager

    var id: String { rawValue }

    /// 工具箱分组（按工具类型）。置顶工具不进分组。
    var category: ToolboxCategory {
        switch self {
        case .nice, .hosts, .quarantine, .audioControl, .chmod, .codeSign,
             .lsof, .shellConfig, .plistEditor, .certificates, .trustMe, .photoManager:
            return .system
        case .wakeOnLAN, .miniUptime, .networkTools, .ddns:
            return .network
        case .imageUpscale, .deviceDiagnostics, .processScheduling:
            return .optimize
        case .aiKeepAlive, .hermesWeb:
            return .automation
        }
    }

    var title: String {
        switch self {
        case .nice:           return L10n.t("进程优先级")
        case .hosts:          return L10n.t("Hosts 编辑")
        case .quarantine:     return "Quarantine"
        case .aiKeepAlive:    return L10n.t("AI 保活")
        case .audioControl:   return L10n.t("音频控制")
        case .imageUpscale:   return L10n.t("图片超分")
        case .chmod:          return L10n.t("权限工具")
        case .codeSign:       return L10n.t("签名管理")
        case .lsof:           return L10n.t("lsof 查询")
        case .shellConfig:    return L10n.t("Shell 配置")
        case .deviceDiagnostics: return L10n.t("设备诊断")
        case .wakeOnLAN:      return L10n.t("网络唤醒")
        case .processScheduling: return L10n.t("智能进程调度")
        case .plistEditor:    return L10n.t("Plist 编辑器")
        case .hermesWeb:      return L10n.t("Hermes Web 面板")
        case .miniUptime:     return "Mini Uptime"
        case .networkTools:   return L10n.t("网络工具")
        case .ddns:           return "DDNS"
        case .certificates:   return L10n.t("证书中心")
        case .trustMe:        return "TrustMe"
        case .photoManager:   return L10n.t("照片管理")
        }
    }

    /// 副标题。最多两行（卡片高度固定两行，见 ToolCard）。
    var desc: String {
        switch self {
        case .nice:           return L10n.t("查看并调整任意用户进程的优先级（nice）。")
        case .hosts:          return L10n.t("读写 /etc/hosts，并管理「谁能改 hosts」白名单。")
        case .quarantine:     return L10n.t("扫描并清除 macOS 的 quarantine 扩展属性。")
        case .aiKeepAlive:    return L10n.t("按计划给指定接口发一次请求，避免会话闲置失效。")
        case .audioControl:   return L10n.t("实验性：独立调节不同应用的音量（不改系统主音量）。")
        case .imageUpscale:   return L10n.t("放大图片，可选神经网络超分、Lanczos、双三次、最近邻。")
        case .chmod:          return L10n.t("按需算出权限值，写到指定路径，每一步都能撤销。")
        case .codeSign:       return L10n.t("检查代码签名并用证书重签；同时支持文档签名、邮件签名与验签。")
        case .lsof:           return L10n.t("查端口或文件被哪个进程占用，支持按端口、PID、路径查询。")
        case .shellConfig:    return L10n.t("编辑 .zshrc / .zprofile 等启动文件，保存前语法检查并自动备份。")
        case .deviceDiagnostics: return L10n.t("按症状做针对性排查，也能一键全量体检，每项都有结论和处理建议。")
        case .wakeOnLAN:      return L10n.t("扫描局域网设备，向选定设备发送 WOL 魔术包（需对方开启网络唤醒）。")
        case .processScheduling: return L10n.t("三层规则自动调整进程优先级：持续负载才降权，空闲恢复基准值。")
        case .plistEditor:    return L10n.t("树形浏览 plist，逐键解释含义，可可视化修改与保存。")
        case .hermesWeb:      return L10n.t("自动定位 hermes 并执行 webapp，打开工作台面板。")
        case .miniUptime:     return L10n.t("监控网站与端口的可用性，本机 WebUI 看状态与历史。")
        case .networkTools:   return L10n.t("图形化执行 Whois、DNS 查询与 Ping。")
        case .ddns:           return L10n.t("保存 DNS 服务商 API Key，列出条目并自动把公网 IPv4/IPv6 绑定到域名。")
        case .certificates:   return L10n.t("一键生成自签 CA 并写入系统信任，签发电邮、文档、代码与 SSL 证书，支持自动续期与导出备份。")
        case .trustMe:        return L10n.t("把 DeepSleep 的签名证书与本地 CA 加进系统信任；检查并一键授权所有 DeepSleep 钥匙串条目。")
        case .photoManager:   return L10n.t("监听指定文件夹，把新放入的图片与视频静默导入系统「照片」，导入成功后可移到废纸篓。")
        }
    }

    /// SF Symbol。都是 macOS 26 实测存在的名字。
    var symbol: String {
        switch self {
        case .nice:           return "gauge.with.dots.needle.bottom.50percent"
        case .hosts:          return "doc.text.fill"
        case .quarantine:     return "lock.shield.fill"
        case .aiKeepAlive:    return "bolt.heart.fill"
        case .audioControl:   return "slider.horizontal.3"
        case .imageUpscale:   return "arrow.up.left.and.arrow.down.right"
        case .chmod:          return "lock.rotation"
        case .codeSign:       return "checkmark.seal"
        case .lsof:           return "network"
        case .shellConfig:    return "terminal"
        case .deviceDiagnostics: return "stethoscope"
        case .wakeOnLAN:      return "bolt.horizontal.circle"
        case .processScheduling: return "speedometer"
        case .plistEditor:    return "list.bullet.rectangle"
        case .hermesWeb:      return "safari"
        case .miniUptime:     return "server.rack"
        case .networkTools:   return "globe"
        case .ddns:           return "arrow.triangle.2.circlepath"
        case .certificates:   return "checkmark.seal.fill"
        case .trustMe:        return "checkmark.shield"
        case .photoManager:   return "photo.on.rectangle.angled"
        }
    }
}

// MARK: - 工具箱分组

/// 非置顶工具按类型分组。顺序即显示顺序。
enum ToolboxCategory: String, CaseIterable, Identifiable, Hashable {
    case system
    case network
    case optimize
    case automation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system:     return L10n.t("系统工具")
        case .network:    return L10n.t("网络与监控")
        case .optimize:   return L10n.t("优化与诊断")
        case .automation: return L10n.t("AI 与自动化")
        }
    }

    var symbol: String {
        switch self {
        case .system:     return "gearshape"
        case .network:    return "network"
        case .optimize:   return "wrench.and.screwdriver"
        case .automation: return "sparkles"
        }
    }
}

struct ToolboxGroup: Identifiable, Equatable {
    let category: ToolboxCategory
    let tools: [ToolboxTool]
    var id: ToolboxCategory { category }
}

// MARK: - 布局与置顶

/// 工具箱的排序状态：置顶组 + 未置顶组。
///
/// 规则：
///  - 置顶：从 rest 移除 → 追加到 pinned 末尾；
///  - 取消置顶：从 pinned 移除 → 追加到 rest 末尾；
///  - 显示顺序 = pinned ++ rest（组内按操作顺序）；
///  - 读入时丢掉不认识的 ID，缺失的 ID 按 canonical 顺序补到 rest 末尾。
struct ToolboxLayout: Codable, Equatable {

    /// 置顶的工具 ID。
    var pinned: [String]
    /// 未置顶的工具 ID。
    var rest: [String]

    /// 归一化构造：去重、丢弃未知 ID、补齐缺失 ID。
    init(pinned: [String], rest: [String]) {
        var seen = Set<String>()
        var normalizedPinned: [String] = []
        for id in pinned where ToolboxTool(rawValue: id) != nil && !seen.contains(id) {
            seen.insert(id)
            normalizedPinned.append(id)
        }
        var normalizedRest: [String] = []
        for id in rest where ToolboxTool(rawValue: id) != nil && !seen.contains(id) {
            seen.insert(id)
            normalizedRest.append(id)
        }
        // 存储里缺的工具（新加的工具）按 canonical 顺序补到未置顶组末尾。
        for tool in ToolboxTool.allCases where !seen.contains(tool.rawValue) {
            seen.insert(tool.rawValue)
            normalizedRest.append(tool.rawValue)
        }
        self.pinned = normalizedPinned
        self.rest = normalizedRest
    }

    /// 默认布局：无置顶，canonical 顺序。
    static let `default` = ToolboxLayout(
        pinned: [],
        rest: ToolboxTool.allCases.map(\.rawValue)
    )

    /// 是否已经是默认布局（「重置排序」按钮据此置灰）。
    var isDefault: Bool { self == ToolboxLayout.default }

    /// 显示顺序。
    var orderedTools: [ToolboxTool] {
        (pinned + rest).compactMap { ToolboxTool(rawValue: $0) }
    }

    /// 置顶工具，按置顶顺序。
    var pinnedTools: [ToolboxTool] {
        pinned.compactMap { ToolboxTool(rawValue: $0) }
    }

    /// 非置顶工具按类型分组。组按 `ToolboxCategory.allCases` 排序，
    /// 组内保持 rest 里的顺序（用户调整过的顺序不被分组打乱）；空组不返回。
    var groupedRest: [ToolboxGroup] {
        let restTools = rest.compactMap { ToolboxTool(rawValue: $0) }
        return ToolboxCategory.allCases.compactMap { category in
            let tools = restTools.filter { $0.category == category }
            return tools.isEmpty ? nil : ToolboxGroup(category: category, tools: tools)
        }
    }

    func isPinned(_ tool: ToolboxTool) -> Bool {
        pinned.contains(tool.rawValue)
    }

    /// 切换置顶状态，返回新的布局。
    func togglingPin(_ tool: ToolboxTool) -> ToolboxLayout {
        let id = tool.rawValue
        if pinned.contains(id) {
            var newPinned = pinned
            newPinned.removeAll { $0 == id }
            var newRest = rest
            newRest.removeAll { $0 == id }
            newRest.append(id)
            return ToolboxLayout(pinned: newPinned, rest: newRest)
        }
        var newPinned = pinned
        newPinned.append(id)
        var newRest = rest
        newRest.removeAll { $0 == id }
        return ToolboxLayout(pinned: newPinned, rest: newRest)
    }

    // MARK: - Codable

    /// 自定义解码：**解码后必须过一遍归一化**。
    ///
    /// 合成的 `init(from:)` 不会调用 `init(pinned:rest:)` —— 它直接把
    /// 磁盘上的两个数组塞进成员。存储被手改过（未知 ID、重复 ID）、
    /// 或者版本升级后新增了工具，解出来的就是脏数据。
    ///
    /// 这条路径不能只靠 `ToolboxStore.load()` 里显式重建来兜底 ——
    /// 那是「调用方恰好记得重建」，不是「类型本身自洽」。
    /// 任何人对 ToolboxLayout 解码都该拿到归一化后的结果。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let pinned = try container.decode([String].self, forKey: .pinned)
        let rest = try container.decode([String].self, forKey: .rest)
        self.init(pinned: pinned, rest: rest)
    }
}

// MARK: - 持久化

/// 工具箱布局的持久化：UserDefaults 存 JSON Data。
///
/// 做法与 `appRestartTargets.v1` / `weeklyRestartConfig.v1` 同一路子。
enum ToolboxStore {

    /// UserDefaults key。带 `.v1` 后缀是为了以后改结构时可以并存两版。
    static let storageKey = "toolbox.layout.v1"

    static func load() -> ToolboxLayout {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(ToolboxLayout.self, from: data) else {
            return .default
        }
        // 解码出来的内容要重新过一遍归一化：手改过、或新增过工具。
        return ToolboxLayout(pinned: decoded.pinned, rest: decoded.rest)
    }

    static func save(_ layout: ToolboxLayout) {
        guard let data = encode(layout) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
    }

    /// 编码器。**必须用 `.sortedKeys`**。
    ///
    /// `JSONEncoder` 对 struct 的键序不固定 —— 同一个值多次编码能产出
    /// 好几种字节。键序不定的话，每次置顶操作写进 UserDefaults 的
    /// 字节都不同，内容却等价，白白多占磁盘也没法 diff。
    private static func encode(_ layout: ToolboxLayout) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(layout)
    }
}
