//
//  ContentView.swift
//  Deep Sleep
//
//  主窗口：侧边栏导航 + 详情页。
//
//  设计约束（改动前先读）：
//  - 侧边栏是**数据驱动**的：分组与顺序集中在 `sidebarGroups` 一处，
//    改导航只改这一个数组，不要在 List 里散着写 Section。
//  - 每组最多 4 项。塞不下的功能走工具箱（`ToolboxView`）或收进聚合页
//    （开发者工具的子页面在 `DevToolsHubView` 里，不在侧边栏逐项列出），
//    不要为了塞下把侧边栏撑成长到需要滚动。
//  - 搜索框自己实现（不用 `.searchable`）：`.searchable` 依赖 SwiftUI
//    自己的行过滤行为，遇到 Section + selection 行为不稳定；
//    自己过滤才能保证「搜到就一定点得到」。
//

import SwiftUI

enum SidebarItem: String, CaseIterable, Identifiable {
    case dashboard
    case control
    case power
    case automation
    case schedule
    /// 快速退出：一键结束选定应用及其子进程。
    case quickQuit
    /// 外部活动：谁在阻止休眠、谁在改电源设置。收在「活动」页的页签里。
    case external
    case log
    /// 活动：外部活动、开发者服务日志与应用运行日志的统一入口。
    case activity
    /// 更新：应用自身与特权助手的版本维护。
    case update
    /// 备份：备份 / 恢复应用设置、证书、开发者工具、网站与数据库。
    case backup
    /// 系统监控：CPU/RAM 过载检测 + 内存泄漏告警。
    case systemMonitor
    /// 温度监控：各传感器实时温度 + 90°C 安全兜底状态。
    case thermal
    /// 风扇控制：手动固定转速 / 交回系统 / 按规则调速。
    case fan
    /// 告警规则：用户自定义的告警条件与动作。
    case alertRules
    /// 卸载 Deep Sleep：二级确认 + 全流程清理。
    case uninstall
    /// 诊断与修复：设备体检与开发者工具诊断的合并入口，放在「维护」分组。
    case diagnostics
    /// 服务器模式：永不睡眠 + 定时关屏锁屏。
    case serverMode
    /// 进程优先级（nice）：查看 / 调整任何非系统进程的 nice。
    case nice
    /// Hosts 编辑：读写 /etc/hosts + 管理「谁能改 hosts」白名单。
    case hosts
    /// Quarantine 属性管理：扫描并清除 macOS 的 quarantine 扩展属性。
    case quarantine
    /// 音频控制（实验性）：逐应用音量调节。
    case audioControl
    /// 工具箱：nice / hosts / quarantine / AI 保活 / 音频控制 的卡片网格。
    ///
    /// 这几个 case 保留在枚举里，但**不从侧边栏渲染** —— 侧边栏「工具」段
    /// 只渲染工具箱一项。工具箱页点卡片时切 selection 到对应 case。
    case toolbox
    /// AI 保活：按计划给指定接口发一次请求。
    case aiKeepAlive
    /// 图片超分：把图片放大，算法可选。从工具箱进入。
    case imageUpscale
    /// 权限工具（chmod）：算权限值、改指定路径、可撤销。从工具箱进入。
    case chmod
    /// 代码签名：检查或重签 app / 可执行文件。从工具箱进入。
    case codeSign
    /// lsof：查端口 / 文件被哪个进程占用。从工具箱进入。
    case lsof
    /// Shell 配置：编辑 .zshrc 等启动文件。从工具箱进入。
    case shellConfig
    /// 设备诊断：全面体检本机硬件 / 系统 / 配置。从工具箱进入。
    case deviceDiagnostics
    /// 未响应应用检测：自动发现卡死的应用并给出处理选项。
    case hangDetection
    /// WOL：扫描局域网设备并发送唤醒魔术包。从工具箱进入。
    case wakeOnLAN
    /// 智能进程调度：三层规则自动调整优先级。从工具箱进入。
    case processScheduling
    /// Plist 编辑器：树形浏览与可视化编辑。从工具箱进入。
    case plistEditor
    /// Hermes Web 面板：执行 hermes webapp 打开工作台。
    case hermesWeb
    /// Mini Uptime：网站与端口的可用性监控。从工具箱进入。
    case miniUptime
    /// 网络工具：Whois / DNS / Ping。从工具箱进入。
    case networkTools
    /// DDNS：把域名记录自动指向本机公网 IPv4 / IPv6。从工具箱进入。
    case ddns
    /// 证书中心：自签 CA、系统信任、签发与续期各类证书。从工具箱进入。
    case certificates
    /// TrustMe：DeepSleep 签名证书信任修复 + 钥匙串条目授权。从工具箱进入。
    case trustMe
    /// 照片管理：监听文件夹，把新图片与视频静默导入系统「照片」。从工具箱进入。
    case photoManager
    /// 开发者工具：软件包、服务、网站、日志、端口、运行环境、部署、穿透、数据库、数据、诊断的聚合入口。
    /// 侧边栏只露出这一项，子页面在 `DevToolsHubView` 顶部用页签切换。
    case devTools
    /// MCP 服务：把 Deep Sleep 的 MCP 服务器接到各个 AI agent。
    case mcp
    /// 开发者工具：软件包、服务、站点、日志、端口、运行环境、部署与诊断。
    case devPackages
    case devServices
    case devSites
    case devLogs
    case devRuntime
    case devDeploy
    case devTunnel
    case devDiagnostics
    case devDatabases
    case devData

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dashboard:      return L10n.t("总览")
        case .control:        return L10n.t("完全控制")
        case .power:          return L10n.t("电源设置")
        case .automation:     return L10n.t("自动化")
        case .schedule:       return L10n.t("定时与唤醒")
        case .quickQuit:      return L10n.t("快速退出")
        case .external:       return L10n.t("外部活动")
        case .log:            return L10n.t("运行日志")
        case .activity:       return L10n.t("活动")
        case .update:         return L10n.t("更新")
        case .backup:         return L10n.t("备份")
        case .systemMonitor:  return L10n.t("系统监控")
        case .thermal:        return L10n.t("温度监控")
        case .fan:            return L10n.t("风扇控制")
        case .alertRules:     return L10n.t("告警规则")
        case .uninstall:      return L10n.t("卸载 Deep Sleep")
        case .diagnostics:    return L10n.t("诊断与修复")
        case .serverMode:     return L10n.t("服务器模式")
        case .nice:           return L10n.t("进程优先级")
        case .hosts:          return L10n.t("Hosts 编辑")
        case .quarantine:     return "Quarantine"
        case .audioControl:   return L10n.t("音频控制")
        case .toolbox:        return L10n.t("工具箱")
        case .aiKeepAlive:    return L10n.t("AI 保活")
        case .imageUpscale:   return L10n.t("图片超分")
        case .chmod:          return L10n.t("权限工具")
        case .codeSign:       return L10n.t("签名管理")
        case .lsof:           return L10n.t("lsof 查询")
        case .shellConfig:    return L10n.t("Shell 配置")
        case .deviceDiagnostics: return L10n.t("设备诊断")
        case .hangDetection:  return L10n.t("未响应应用")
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
        case .devTools:       return L10n.t("开发者工具")
        case .mcp:            return L10n.t("MCP 服务")
        case .devPackages:    return L10n.t("软件包")
        case .devServices:    return L10n.t("服务")
        case .devSites:       return L10n.t("网站")
        case .devLogs:        return L10n.t("服务日志")
        case .devRuntime:     return L10n.t("运行环境")
        case .devDeploy:      return L10n.t("部署")
        case .devTunnel:      return L10n.t("内网穿透")
        case .devDiagnostics: return L10n.t("诊断与修复")
        case .devDatabases:   return L10n.t("数据库管理")
        case .devData:        return L10n.t("数据与目录")
        }
    }

    var symbol: String {
        switch self {
        case .dashboard:      return "square.grid.2x2"
        case .control:        return "lock.shield"
        case .power:          return "bolt"
        case .automation:     return "gearshape.2"
        case .schedule:       return "clock"
        case .quickQuit:      return "bolt.slash"
        case .external:       return "person.2"
        case .log:            return "doc.text"
        case .activity:       return "clock.arrow.circlepath"
        case .update:         return "arrow.down.circle"
        case .backup:         return "archivebox"
        case .systemMonitor:  return "waveform.path.ecg"
        case .thermal:        return "thermometer.medium"
        case .fan:            return "fan"
        case .alertRules:     return "bell.badge"
        case .uninstall:      return "trash"
        case .diagnostics:    return "stethoscope"
        case .serverMode:     return "powersleep"
        case .nice:           return "gauge.with.dots.needle.bottom.50percent"
        case .hosts:          return "doc.text.fill"
        case .quarantine:     return "lock.shield"
        case .audioControl:   return "slider.horizontal.3"
        case .toolbox:        return "wrench.and.screwdriver.fill"
        case .aiKeepAlive:    return "bolt.heart.fill"
        case .imageUpscale:   return "arrow.up.left.and.arrow.down.right"
        case .chmod:          return "lock.rotation"
        case .codeSign:       return "signature"
        case .lsof:           return "network"
        case .shellConfig:    return "terminal"
        case .deviceDiagnostics: return "stethoscope"
        case .hangDetection:  return "app.badge"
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
        case .devTools:       return "hammer"
        case .mcp:            return "puzzlepiece.extension"
        case .devPackages:    return "shippingbox"
        case .devServices:    return "play.square.stack"
        case .devSites:       return "globe"
        case .devLogs:        return "doc.text.magnifyingglass"
        case .devRuntime:     return "cpu"
        case .devDeploy:      return "arrow.down.app"
        case .devTunnel:      return "network"
        case .devDiagnostics: return "stethoscope"
        case .devDatabases:   return "cylinder.split.1x2"
        case .devData:        return "folder"
        }
    }

    /// 搜索用的附加关键词。搜「内存」能搜到系统监控，搜「电源」能搜到电源设置。
    var searchKeywords: String {
        switch self {
        case .dashboard:      return L10n.t("状态 首页 概况 概览 overview")
        case .control:        return L10n.t("特权 助手 root 管理员 禁止睡眠")
        case .power:          return L10n.t("pmset 电池 电源 休眠")
        case .automation:     return L10n.t("规则 自动化 定时条件")
        case .schedule:       return L10n.t("定时 唤醒 倒计时 睡眠计划 wake")
        case .quickQuit:      return L10n.t("结束 强杀 退出 进程 kill")
        case .external:       return L10n.t("阻止 抢占 外部 活动 断言")
        case .log:            return L10n.t("日志 log 输出")
        case .activity:       return L10n.t("活动 日志 外部 运行日志 服务日志 构建日志 activity log")
        case .update:         return L10n.t("版本 升级 检查 更新")
        case .backup:         return L10n.t("备份 恢复 导入 导出 定时 自动清理 数据库 网页 设置 证书 开发者工具")
        case .systemMonitor:  return L10n.t("cpu 内存 ram 负载 进程 监控 温度")
        case .thermal:        return L10n.t("温度 传感器 过热 散热 温度监控")
        case .fan:            return L10n.t("风扇 转速 rpm 散热 降温")
        case .alertRules:     return L10n.t("告警 规则 阈值 提醒")
        case .uninstall:      return L10n.t("卸载 清理 移除")
        case .diagnostics:    return L10n.t("诊断 体检 修复 硬件 开发者 权限 端口 网络 hosts nginx 证书 日志")
        case .serverMode:     return L10n.t("服务器 常驻 永不睡眠 锁屏")
        case .nice:           return L10n.t("优先级 nice 进程 调度")
        case .hosts:          return L10n.t("hosts 域名 屏蔽 改写")
        case .quarantine:     return L10n.t("隔离 解除 隔离属性 下载")
        case .audioControl:   return L10n.t("音量 音频 应用 音量控制 静音")
        case .toolbox:        return L10n.t("工具 全部 实用")
        case .aiKeepAlive:    return L10n.t("保活 ai 模型 接口 心跳")
        case .imageUpscale:   return L10n.t("图片 放大 超分 清晰度 批量 队列")
        case .chmod:          return L10n.t("权限 chmod 所有者 用户组 其他人 可执行")
        case .codeSign:       return L10n.t("签名 codesign 证书 开发者身份 app 可执行文档 邮件 p7s p7m 验签")
        case .trustMe:        return L10n.t("信任 证书 系统信任 钥匙串 授权 权限 keychain trust")
        case .photoManager:   return L10n.t("照片 图片 视频 导入 监听 文件夹 图库 photos")
        case .lsof:           return L10n.t("端口 占用 文件 句柄")
        case .shellConfig:    return L10n.t("shell zshrc 终端 启动文件")
        case .deviceDiagnostics: return L10n.t("诊断 体检 硬件 检查")
        case .hangDetection:  return L10n.t("卡死 无响应 假死 应用")
        case .wakeOnLAN:      return L10n.t("网络唤醒 wol 局域网 魔术包")
        case .processScheduling: return L10n.t("智能 进程 调度 优先级 nice 自动")
        case .plistEditor:    return "plist 属性列表 编辑 解释 launchd info"
        case .hermesWeb:      return "hermes webapp dashboard 面板 打开"
        case .miniUptime:     return L10n.t("监控 可用性 网站 端口 服务器 uptime 状态")
        case .networkTools:   return L10n.t("whois dns ping 网络 查询 解析 域名")
        case .ddns:           return L10n.t("ddns 动态域名 dns ipv4 ipv6 自动更新 域名")
        case .certificates:   return L10n.t("证书 证书中心 ca 自签 根证书 ssl tls 电邮 文档 代码 签名 信任 续期 导出 备份 导入")
        case .devLogs:        return L10n.t("开发者 日志 构建日志 服务日志 输出 排错 调试")
        case .devRuntime:     return L10n.t("开发者 运行环境 运行时 路径 PHP 扩展 命令行 bin 入口")
        case .devData:        return L10n.t("开发者 数据 目录 空间 占用 文件 访达")
        case .devTools:       return L10n.t("开发者 工具 软件包 服务 网站 日志 端口 运行环境 部署 内网穿透 数据库 数据 诊断")
        case .mcp:            return L10n.t("mcp 模型上下文协议 agent claude codex cursor openclaw hermes 接入 工具")
        case .devPackages:    return L10n.t("开发者 软件包 下载 安装 卸载 版本 node go python php dotnet postgres mysql redis nginx caddy apache")
        case .devServices:    return L10n.t("开发者 服务 启动 停止 重启 配置 日志")
        case .devSites:       return L10n.t("开发者 网站 站点 域名 hosts https 证书 本地")
        case .devDeploy:      return L10n.t("部署 wordpress typecho hexo 博客 一键 安装")
        case .devTunnel:      return L10n.t("内网穿透 cloudflared cloudflare tunnel 隧道 公网 子域名")
        case .devDiagnostics: return L10n.t("开发者 诊断 修复 体检 权限 端口 网络 hosts nginx 证书 日志")
        case .devDatabases:   return L10n.t("数据库 adminer mysql postgres 管理 web")
        }
    }
}

// MARK: - 侧边栏分组

/// 侧边栏的一个分组。
struct SidebarGroup: Identifiable {
    let id: String
    let title: String
    let items: [SidebarItem]
}

extension ContentView {

    /// 不归入任何分组的入口。总览是应用首页，直接放在侧边栏最上方，
    /// 不挂在「保持清醒」之类的分组标题下面。
    static let standaloneItems: [SidebarItem] = [.dashboard]

    /// 侧边栏的分组与顺序。**导航的唯一来源。**
    ///
    /// 分组按「用户想做什么」排，不按「功能属于哪一层」排：
    /// 「保持清醒」是这台 App 的主用途，占第一组；「散热」是第二用途；
    /// 「维护」和「工具」放最后。
    static let sidebarGroups: [SidebarGroup] = [
        SidebarGroup(id: "awake", title: L10n.t("保持清醒"), items: [.control, .power]),
        SidebarGroup(id: "schedule", title: L10n.t("计划"), items: [.schedule, .automation, .serverMode]),
        SidebarGroup(id: "thermal", title: L10n.t("散热"), items: [.thermal, .fan, .alertRules]),
        SidebarGroup(id: "system", title: L10n.t("系统"), items: [.systemMonitor, .hangDetection, .quickQuit, .activity]),
        SidebarGroup(id: "tools", title: L10n.t("工具"), items: [.toolbox, .mcp, .devTools]),
        SidebarGroup(id: "maintenance", title: L10n.t("维护"), items: [.diagnostics, .backup, .update, .uninstall])
    ]
}

extension SidebarItem {
    /// 开发者工具的各个子页面。侧边栏只露出「开发者工具」一项，
    /// 选中任意子页面时侧边栏高亮的都是「开发者工具」那一行。
    static let devToolPages: [SidebarItem] = [
        .devPackages, .devServices, .devSites, .devRuntime,
        .devDeploy, .devTunnel, .devDatabases, .devData
    ]

    var isDevToolPage: Bool { Self.devToolPages.contains(self) }

    /// 活动页（含旧的「外部活动」「运行日志」「服务日志」路由）在详情列里自带
    /// 滚动容器与页签外壳，不再由 ContentView 在外面套 ScrollView。
    var isActivityPage: Bool {
        switch self {
        case .activity, .external, .log, .devLogs: return true
        default: return false
        }
    }
}

// MARK: - 主窗口

struct ContentView: View {

    @EnvironmentObject private var controller: SleepController
    @State private var selection: SidebarItem = .dashboard
    @State private var searchText: String = ""
    /// 开发者工具最近打开的子页面。侧边栏点「开发者工具」时回到这一页。
    @State private var lastDevToolPage: SidebarItem = .devPackages

    /// 页面路由。菜单栏在视图之外，切页只能靠它中转。
    ///
    /// 订阅 `revision` 而不是 `page`：连续两次请求同一个页面时
    /// 目标值没变，订阅 `page` 不会被唤醒。
    @ObservedObject private var router = PageRouter.shared
    @ObservedObject private var updates = UpdateManager.shared
    /// 语言设置。切语言时整个界面重建（见 body 上的 `.id`）。
    @ObservedObject private var l10n = L10n.shared

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        // 语言切换：
        //
        //   - `environment(\.locale)` 决定 SwiftUI 字面量查哪个 .lproj，
        //     实测运行中改它，界面文字立刻跟着变，不用重启。
        //   - `.id(language)` 强制重建整棵视图树，让 `L10n.t` / `L10n.f`
        //     这些自己查表的地方也重新求值 —— 它们不读 environment，
        //     没有这一步就还是旧语言的字符串。
        .environment(\.locale, l10n.language.locale)
        .id(l10n.language)
        .onAppear {
            // 窗口被 SwiftUI 销毁重建时，新建的视图要回到用户最后看的那一页。
            selection = router.page
        }
        .onChange(of: router.revision) { _, _ in
            selection = router.page
        }
        .onChange(of: selection) { _, newValue in
            // 界面内部换页同步回路由：菜单栏下次「快速跳转」要知道当前在哪。
            router.noteLocalNavigation(newValue)
            if newValue.isDevToolPage { lastDevToolPage = newValue }
        }
    }

    // MARK: 侧边栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            SidebarSearchField(text: $searchText)

            List(selection: sidebarSelection) {
                ForEach(filteredStandaloneItems) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
                ForEach(filteredGroups) { group in
                    Section(group.title) {
                        ForEach(group.items) { item in
                            sidebarRow(item)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom) {
                SidebarFooter()
                    .environmentObject(controller)
            }
        }
        .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
    }

    /// 侧边栏当前高亮的行。开发者工具的子页面共用「开发者工具」一行；
    /// 点这一行时保持当前子页面（从别的页面进来则回到上次打开的子页面）。
    private var sidebarSelection: Binding<SidebarItem> {
        Binding(
            get: { selection.isDevToolPage ? .devTools : selection },
            set: { newValue in
                if newValue == .devTools {
                    if !selection.isDevToolPage { selection = lastDevToolPage }
                } else {
                    selection = newValue
                }
            }
        )
    }

    /// 侧边栏的一行。发现新版本时只在「更新」这一行右侧放一个红点。
    @ViewBuilder
    private func sidebarRow(_ item: SidebarItem) -> some View {
        HStack(spacing: 6) {
            Label(item.title, systemImage: item.symbol)
            if item == .update && updates.hasAvailableUpdate {
                Spacer(minLength: 0)
                Circle()
                    .fill(Color.red)
                    .frame(width: 7, height: 7)
                    .accessibilityLabel(L10n.t("有新版本可用"))
            }
        }
        .tag(item)
    }

    /// 独立入口（总览）按搜索词过滤。
    private var filteredStandaloneItems: [SidebarItem] {
        let keyword = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !keyword.isEmpty else { return Self.standaloneItems }
        return Self.standaloneItems.filter { item in
            item.title.lowercased().contains(keyword)
                || item.searchKeywords.lowercased().contains(keyword)
        }
    }

    /// 按搜索词过滤分组。
    ///
    /// 命中的分组如果全被过滤掉就整组不显示；搜不到东西时显示一行提示，
    /// 而不是给一个空白的侧边栏。
    private var filteredGroups: [SidebarGroup] {
        let keyword = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        guard !keyword.isEmpty else { return Self.sidebarGroups }
        return Self.sidebarGroups.compactMap { group in
            let hits = group.items.filter { item in
                item.title.lowercased().contains(keyword)
                    || item.searchKeywords.lowercased().contains(keyword)
            }
            guard !hits.isEmpty else { return nil }
            // 分组标题本身也命中时，整组都留着。
            if group.title.lowercased().contains(keyword) {
                return group
            }
            return SidebarGroup(id: group.id, title: group.title, items: hits)
        }
    }

    // MARK: 详情列

    private var detail: some View {
        Group {
            if selection == .devTools || selection.isDevToolPage {
                DevToolsHubView(page: devToolsPage)
            } else if selection.isActivityPage {
                ActivityView(initialTab: activityTab)
                    .id(selection)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: DS.Space.lg) {
                        if let banner = controller.banner {
                            BannerView(banner: banner) { controller.banner = nil }
                        }
                        detailContent
                    }
                    .pageLayout()
                }
            }
        }
        .navigationTitle(selection.title)
        .frame(minWidth: 620)
        .toolbar {
            // 从工具箱进入某个工具后，标题栏左侧给一个返回按钮 ——
            // 否则用户会以为走丢了（侧边栏里已经看不到那个条目了）。
            if showsBackToToolbox {
                ToolbarItem(placement: .navigation) {
                    Button {
                        selection = .toolbox
                    } label: {
                        Label("工具箱", systemImage: "chevron.left")
                    }
                    .help("返回工具箱")
                }
            }
        }
    }

    /// 开发者工具当前子页面。`selection` 停在 `.devTools` 本身时用最近打开的子页面。
    private var devToolsPage: Binding<SidebarItem> {
        Binding(
            get: { selection.isDevToolPage ? selection : lastDevToolPage },
            set: { selection = $0 }
        )
    }

    /// 活动页当前页签。旧路由落到对应页签，从侧边栏进默认看外部活动。
    private var activityTab: ActivityTab {
        switch selection {
        case .log: return .appLog
        case .devLogs: return .devLogs
        default: return .external
        }
    }

    /// 当前页是不是「从工具箱进来的工具页」。
    private var showsBackToToolbox: Bool {
        switch selection {
        case .nice, .hosts, .quarantine, .aiKeepAlive, .audioControl,
             .imageUpscale, .chmod, .codeSign, .lsof, .shellConfig,
             .deviceDiagnostics, .wakeOnLAN, .processScheduling, .plistEditor,
             .miniUptime, .networkTools, .ddns, .certificates, .trustMe, .photoManager:
            return true
        default:
            return false
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch selection {
        case .dashboard:      DashboardView(
            onOpenTool: { tool in selection = tool.sidebarItem },
            onOpenPage: { item in selection = item }
        )
        case .control:        ControlView()
        case .power:          PowerSettingsView()
        case .automation:     AutomationView()
        case .schedule:       ScheduleView()
        case .quickQuit:      QuickQuitView()
        case .external:       ExternalActivityView()
        case .log:            LogView()
        case .activity:       ActivityView(initialTab: .external)
        case .update:         UpdateView()
        case .backup:         BackupView()
        case .systemMonitor:  MonitoringView()
        case .thermal:        ThermalView(monitor: ThermalMonitor.shared)
        case .fan:            FanControlView(controller: FanController.shared)
        case .alertRules:     AlertRulesView(engine: AlertRuleEngine.shared)
        case .uninstall:      UninstallView()
        case .diagnostics:    DiagnosticsHubView()
        case .serverMode:     ServerModeView()
        case .nice:           NiceView()
        case .hosts:          HostsView()
        case .quarantine:     QuarantineView()
        case .audioControl:   AudioControlView()
        case .toolbox:
            ToolboxView { tool in
                selection = tool.sidebarItem
            }
        case .aiKeepAlive:    KeepAliveView()
        case .imageUpscale:   ImageUpscaleView()
        case .chmod:          ChmodView()
        case .codeSign:       SignatureManagementView()
        case .lsof:           LsofView()
        case .shellConfig:    ShellConfigView()
        case .deviceDiagnostics: DiagnosticsView()
        case .hangDetection:  HangDetectionView()
        case .wakeOnLAN:      WakeOnLANView()
        case .processScheduling: ProcessSchedulingView()
        case .plistEditor:    PlistView()
        case .hermesWeb:      HermesWebView()
        case .miniUptime:     MiniUptimeView()
        case .networkTools:   NetworkToolsView()
        case .ddns:           DDNSView()
        case .certificates:   CertificateView()
        case .trustMe:        TrustMeView()
        case .photoManager:   PhotoManagerView()
        case .devTools:       DevToolsHubView(page: devToolsPage)
        case .mcp:            MCPView()
        case .devPackages:    DevToolsPackagesView()
        case .devServices:    DevToolsServicesView()
        case .devSites:       DevToolsSitesView()
        case .devDeploy:      DevDeployView()
        case .devTunnel:      CloudflareTunnelView()
        case .devLogs:        DevLogsView()
        case .devRuntime:     DevRuntimeView()
        case .devDiagnostics: DevToolsDiagnosticsView()
        case .devDatabases:   DevToolsDatabaseView()
        case .devData:        DevDataView()
        }
    }
}

// MARK: - 搜索框

/// 侧边栏顶部的搜索框。
struct SidebarSearchField: View {

    @Binding var text: String
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: DS.Space.xs) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("搜索功能", text: $text)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("清除")
            }
        }
        .padding(.horizontal, DS.Space.sm)
        .padding(.vertical, DS.Space.xs)
        .insetPanel(cornerRadius: DS.Radius.control)
        .padding(.horizontal, DS.Space.md)
        .padding(.top, DS.Space.sm)
        .padding(.bottom, DS.Space.xs)
    }
}

// MARK: - 侧边栏底部摘要

/// 侧边栏底部的状态摘要。
///
/// 只保留一眼要判断的那件事：现在是否在阻止睡眠、助手是否就绪。
/// 其余状态（完全禁止睡眠、服务器模式、语言）用小图标 + 悬浮提示收在同一行里；
/// 底部整块带材质底，滚到下面的列表条目不会和这里的状态字叠在一起。
struct SidebarFooter: View {
    @EnvironmentObject private var controller: SleepController
    @ObservedObject private var l10n = L10n.shared

    private var isHolding: Bool { !controller.activeAssertions.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: DS.Space.sm) {
                Circle()
                    .fill(isHolding ? DS.Tone.good : Color.secondary.opacity(0.45))
                    .frame(width: 7, height: 7)
                Text(isHolding ? L10n.t("保持清醒中") : L10n.t("允许正常睡眠"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: DS.Space.xs)
                if controller.sleepDisabled {
                    Image(systemName: "exclamationmark.octagon.fill")
                        .font(.caption2)
                        .foregroundStyle(DS.Tone.caution)
                        .help(L10n.t("已完全禁止睡眠"))
                }
                if controller.isServerModeActive {
                    Image(systemName: "powersleep")
                        .font(.caption2)
                        .foregroundStyle(DS.Tone.caution)
                        .help(L10n.t("服务器模式运行中"))
                }
                Image(systemName: controller.helperState.isReady ? "lock.shield.fill" : "lock.shield")
                    .font(.caption2)
                    .foregroundStyle(controller.helperState.isReady ? DS.Tone.good : Color.secondary)
                    .help(L10n.f("完全控制：{0}", controller.helperState.title))
                // 语言切换放在侧边栏底部：它是个「全局设置」，不属于任何一页，
                // 而用户找它的时候多半是「整个界面看不懂了」，得随手够得着。
                languagePicker
            }
            .padding(.horizontal, DS.Space.md)
            .padding(.vertical, DS.Space.sm)
        }
        .frame(maxWidth: .infinity)
        .background(.bar)
    }

    /// 语言选择。只显示地球图标，点开是语言列表；当前语言打勾，提示里写出当前语言。
    private var languagePicker: some View {
        Menu {
            ForEach(AppLanguage.allCases) { language in
                Button {
                    l10n.setLanguage(language)
                } label: {
                    if l10n.language == language {
                        Label(language.selfName, systemImage: "checkmark")
                    } else {
                        Text(language.selfName)
                    }
                }
            }
        } label: {
            Image(systemName: "globe")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L10n.f("界面语言：{0}", l10n.language.selfName))
    }
}
