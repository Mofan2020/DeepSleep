//
//  ToolboxView.swift
//  Deep Sleep
//
//  工具箱页：把散在侧边栏的工具收进一张卡片网格，支持置顶。
//
//  设计约束（改动前先读）：
//  - 进入方式是**切换 detail 列的 selection**，不是 NavigationLink 推栈。
//    NavigationSplitView 的 detail 列没有 NavigationStack，要推就得把整个
//    detail 列包成 NavigationStack —— 那会影响应用里每一个页面的导航行为。
//    所以工具卡片只是换 selection，三个旧工具页一行都不用改。
//  - 工具箱页只读轻量状态（助手状态、保活引擎）。
//    **不触发任何重 IO**：进程快照要 4~5 秒，放在这一页会卡住整页。
//    「共 N 个进程」这种元信息因此不做 —— 详见 docs/notes.md。
//  - 置顶机制已解决「常用的放前面」，所以不提供拖拽排序。
//

import SwiftUI

// MARK: - 工具的界面属性

extension ToolboxTool {

    /// 目标页对应的侧边栏项。工具箱页通过切 selection 进入目标页。
    var sidebarItem: SidebarItem {
        switch self {
        case .nice:           return .nice
        case .hosts:          return .hosts
        case .quarantine:     return .quarantine
        case .aiKeepAlive:    return .aiKeepAlive
        case .audioControl:   return .audioControl
        case .imageUpscale:   return .imageUpscale
        case .chmod:          return .chmod
        case .codeSign:       return .codeSign
        case .lsof:           return .lsof
        case .shellConfig:    return .shellConfig
        case .deviceDiagnostics: return .deviceDiagnostics
        case .wakeOnLAN:      return .wakeOnLAN
        case .processScheduling: return .processScheduling
        case .plistEditor:    return .plistEditor
        case .hermesWeb:      return .hermesWeb
        case .miniUptime:     return .miniUptime
        case .networkTools:   return .networkTools
        case .ddns:           return .ddns
        case .certificates:   return .certificates
        case .trustMe:        return .trustMe
        case .photoManager:   return .photoManager
        }
    }
}

// MARK: - 工具箱页

/// 工具箱页。挂在 ContentView 的 detail 列（selection = .toolbox）。
struct ToolboxView: View {

    @EnvironmentObject private var controller: SleepController
    @ObservedObject private var keepAlive = KeepAliveEngine.shared
    @ObservedObject private var store = SchedulingStore.shared
    @ObservedObject private var uptime = MiniUptimeService.shared
    @ObservedObject private var ddns = DDNSService.shared
    @ObservedObject private var certificates = CertificateService.shared
    @ObservedObject private var photoImport = PhotoImportService.shared

    /// 选中某个工具。调用方（ContentView）负责切 selection。
    let onSelect: (ToolboxTool) -> Void

    @State private var layout = ToolboxStore.load()

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            topBar
            if tools.isEmpty {
                EmptyStateView(
                    title: L10n.t("当前没有可用的工具"),
                    message: L10n.t("所有工具都已被移除。点右上角的恢复按钮把它们放回来。"),
                    systemImage: "wrench.and.screwdriver"
                )
                .frame(minHeight: 260)
            } else {
                groups
            }
        }
    }

    // MARK: - 顶部细行

    private var topBar: some View {
        HStack(spacing: DS.Space.md) {
            Text(L10n.f("{0} 个工具", tools.count))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Space.sm)
            Button {
                layout = .default
                ToolboxStore.save(layout)
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .controlSize(.small)
            .disabled(layout.isDefault)
            .help(L10n.t("恢复默认顺序并清空置顶"))
        }
        .frame(height: 24)
    }

    // MARK: - 网格

    private var groups: some View {
        VStack(alignment: .leading, spacing: DS.Space.xl) {
            if !layout.pinnedTools.isEmpty {
                groupSection(title: L10n.t("置顶"),
                             symbol: "pin.fill",
                             tools: layout.pinnedTools)
            }
            ForEach(layout.groupedRest) { group in
                groupSection(title: group.category.title,
                             symbol: group.category.symbol,
                             tools: group.tools)
            }
        }
        .animation(
            reduceMotion ? .easeOut(duration: 0.15) : DS.Animation.bouncy,
            value: layout
        )
    }

    private func groupSection(title: String, symbol: String, tools: [ToolboxTool]) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            HStack(spacing: DS.Space.sm) {
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.headline)
                Text("\(tools.count)")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer(minLength: DS.Space.sm)
            }
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 260), spacing: DS.Space.md)],
                spacing: DS.Space.md
            ) {
                ForEach(tools) { tool in
                    card(for: tool)
                }
            }
        }
    }

    private func card(for tool: ToolboxTool) -> some View {
        ToolCard(
            title: tool.title,
            desc: tool.desc,
            symbol: tool.symbol,
            status: status(for: tool),
            meta: meta(for: tool),
            isPinned: layout.isPinned(tool),
            onOpen: { onSelect(tool) },
            onTogglePin: {
                layout = layout.togglingPin(tool)
                ToolboxStore.save(layout)
            }
        )
    }

    // MARK: - 状态

    private var tools: [ToolboxTool] { layout.orderedTools }

    /// 状态行。数据源全部是只读、单次、廉价的。
    private func status(for tool: ToolboxTool) -> ToolCard.Status {
        switch tool {
        case .nice, .hosts:
            // 助手未就绪时卡片仍然可点（进页面后按钮置灰 + 副标题解释，
            // 这是 NiceView / HostsView 的既有约定），所以只改徽章不改可点性。
            return controller.helperState.isReady
                ? ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
                : ToolCard.Status(text: L10n.t("助手未就绪"), isActive: false, color: DS.Tone.caution)
        case .quarantine:
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .audioControl:
            return ToolCard.Status(text: L10n.t("实验性"), isActive: true, color: DS.Tone.info)
        case .imageUpscale, .shellConfig, .deviceDiagnostics, .plistEditor, .hermesWeb, .networkTools:
            // 纯本地能力：不依赖助手，也不依赖网络。
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .miniUptime:
            // 监控循环在应用内跑，不依赖助手；状态跟随服务的真实运行态。
            if uptime.monitors.isEmpty {
                return ToolCard.Status(text: L10n.t("未配置"), isActive: false, color: DS.Tone.idle)
            }
            if uptime.isPaused {
                return ToolCard.Status(text: L10n.t("已暂停"), isActive: false, color: DS.Tone.idle)
            }
            return uptime.isRunning
                ? ToolCard.Status(text: L10n.t("运行中"), isActive: true, color: DS.Tone.good)
                : ToolCard.Status(text: L10n.t("已停止"), isActive: false, color: DS.Tone.idle)
        case .ddns:
            if ddns.accounts.isEmpty {
                return ToolCard.Status(text: L10n.t("未配置"), isActive: false, color: DS.Tone.idle)
            }
            if ddns.rules.isEmpty {
                return ToolCard.Status(text: L10n.t("未配置规则"), isActive: false, color: DS.Tone.idle)
            }
            return ddns.isRunning
                ? ToolCard.Status(text: L10n.t("自动同步中"), isActive: true, color: DS.Tone.good)
                : ToolCard.Status(text: L10n.t("已停止"), isActive: false, color: DS.Tone.idle)
        case .certificates:
            if certificates.authorities.isEmpty {
                return ToolCard.Status(text: L10n.t("未创建"), isActive: false, color: DS.Tone.idle)
            }
            return certificates.isRunning
                ? ToolCard.Status(text: L10n.t("自动续期中"), isActive: true, color: DS.Tone.good)
                : ToolCard.Status(text: L10n.t("已停止"), isActive: false, color: DS.Tone.idle)
        case .chmod:
            // chmod 本地能改用户自己的文件；只有改不动时才问一次管理员授权，
            // 不依赖助手常驻。
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .codeSign:
            // 签名用钥匙串里的证书，不需要助手。
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .trustMe:
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .photoManager:
            if photoImport.isWatching {
                return ToolCard.Status(text: L10n.t("监听中"), isActive: true, color: DS.Tone.good)
            }
            return ToolCard.Status(text: L10n.t("未监听"), isActive: false, color: DS.Tone.idle)
        case .wakeOnLAN:
            // WOL 要往局域网广播，只在同一网段内有效。
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .processScheduling:
            // 调度裁决是本地算的，但改 nice 要 root。
            return controller.helperState.isReady
                ? ToolCard.Status(text: store.isEnabled ? L10n.t("运行中") : L10n.t("已关闭"),
                                  isActive: store.isEnabled,
                                  color: store.isEnabled ? DS.Tone.good : DS.Tone.idle)
                : ToolCard.Status(text: L10n.t("助手未就绪"), isActive: false, color: DS.Tone.caution)
        case .lsof:
            // lsof 本身任何权限都能跑，但非 root 只能看到自己进程的文件与端口。
            return ToolCard.Status(text: L10n.t("可用"), isActive: true, color: DS.Tone.good)
        case .aiKeepAlive:
            switch keepAlive.status {
            case .running:
                return ToolCard.Status(text: L10n.t("运行中"), isActive: true, color: DS.Tone.good)
            case .paused:
                return ToolCard.Status(text: L10n.t("已暂停"), isActive: false, color: DS.Tone.idle)
            case .notConfigured:
                return ToolCard.Status(text: L10n.t("未配置"), isActive: false, color: DS.Tone.idle)
            case .unavailable:
                return ToolCard.Status(text: L10n.t("引擎未就绪"), isActive: false, color: DS.Tone.caution)
            }
        }
    }

    /// 状态行右侧的元信息。只承载非关键预期信息。
    private func meta(for tool: ToolboxTool) -> String? {
        switch tool {
        case .nice:
            // 进程数只做 `proc_listpids`（0.1 毫秒级）。
            // **不跑** `ProcessInventory.snapshot()` —— 那个要对每个进程做
            // proc_pidinfo + proc_pidpath + 读 nice，历史要 4~5 秒，
            // 放在这一页会卡住整页。
            return L10n.f("共 {0} 个进程", ToolboxProcessCounter.count)
        case .hosts, .quarantine, .audioControl:
            return nil
        case .imageUpscale, .lsof, .shellConfig, .deviceDiagnostics, .wakeOnLAN, .plistEditor, .hermesWeb, .networkTools:
            // 这几个工具不做常驻采样，卡片上不放数字（工具箱页不触发任何重 IO）。
            return nil
        case .miniUptime:
            // 监控条数是纯内存读，不触发任何 IO。
            let count = uptime.monitors.count
            return count == 0 ? nil : L10n.f("{0} 个监控", count)
        case .ddns:
            // 规则条数是纯内存读，不触发任何 IO。
            let count = ddns.rules.count
            return count == 0 ? nil : L10n.f("{0} 条规则", count)
        case .certificates:
            guard !certificates.authorities.isEmpty else { return nil }
            return L10n.f("{0} 个 CA · {1} 张证书", certificates.authorities.count, certificates.certificates.count)
        case .chmod, .codeSign, .trustMe:
            // 同上：卡片上不显示任何数字，避免为了一个数字去跑重 IO。
            return nil
        case .photoManager:
            let count = photoImport.totalImported
            return count == 0 ? nil : L10n.f("{0} 个已导入", count)
        case .processScheduling:
            // 已存的用户规则条数是个纯内存读，不触发任何 IO。
            let count = store.userRules.count
            return count == 0 ? nil : L10n.f("{0} 条用户规则", count)
        case .aiKeepAlive:
            if case .unavailable = keepAlive.status { return nil }
            return L10n.f("{0} 个任务", keepAlive.tasks.count)
        }
    }
}

// MARK: - 进程计数

/// 只数进程个数，不取任何进程详情。
///
/// `proc_listpids` 本身是 0.1 毫秒级的系统调用，与 `ProcessInventory.snapshot()`
/// 完全不同 —— 后者要对每个进程跑 proc_pidinfo + proc_pidpath + 读 nice，
/// 历史上要 4~5 秒。工具箱页只需要一个数字，用后者会把整页拖死。
enum ToolboxProcessCounter {

    /// 当前进程数。读不到时返回 0。
    static var count: Int {
        var pids = [pid_t](repeating: 0, count: 8192)
        let bytes = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_ALL_PIDS), 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return 0 }
        return Int(bytes) / MemoryLayout<pid_t>.size
    }
}

// MARK: - 工具卡片

/// 工具箱里的一张卡。
///
/// 结构上的两个硬性要求：
///  - ZStack 的子视图顺序必须是 [卡片 Button, pin Button]。后画的在上层 →
///    pin 抢鼠标命中；VoiceOver 焦点按视图树顺序 → 卡片先、pin 后。
///  - pin 按钮不能放进卡片 Button 的 label 里（SwiftUI 里嵌套 Button 行为未定义，
///    VoiceOver 也会把两者合成一个元素）。
struct ToolCard: View {

    /// 状态行内容。
    struct Status {
        let text: String
        let isActive: Bool
        /// 颜色只作用于圆点与底色，文字始终是 primary。
        var color: Color?
    }

    let title: String
    let desc: String
    let symbol: String
    var status: Status
    var meta: String?
    var isPinned: Bool
    /// 视觉降级（图标变灰）。**不等于禁用**。
    var isInactive: Bool = false

    let onOpen: () -> Void
    let onTogglePin: () -> Void

    @State private var isHovering = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button {
                onOpen()
            } label: {
                cardBody
            }
            .buttonStyle(ToolCardButtonStyle())
            .accessibilityLabel(title)
            .accessibilityValue(status.text)
            .accessibilityHint(L10n.f("打开{0}工具", title))

            Button {
                onTogglePin()
            } label: {
                pinIcon
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPinned ? L10n.f("取消置顶「{0}」", title) : L10n.f("置顶「{0}」", title))
            .accessibilityHint(L10n.t("置顶后这张卡会排在工具箱最前面"))
            .opacity(isPinned || isHovering ? 1 : 0)
            // 看不见的按钮不该出现在 VoiceOver 焦点序列里。
            .accessibilityHidden(!(isPinned || isHovering))
        }
        .accessibilityElement(children: .contain)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button {
                onTogglePin()
            } label: {
                Label(
                    isPinned ? "取消置顶" : L10n.t("置顶"),
                    systemImage: isPinned ? "pin.slash" : "pin"
                )
            }
        }
    }

    // MARK: - 卡片本体

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: DS.Space.md) {
                iconContainer

                VStack(alignment: .leading, spacing: DS.Space.xxs) {
                    Text(title)
                        .font(.headline)
                        .lineLimit(1)
                    Text(desc)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .lineSpacing(2)
                        .frame(minHeight: 32, alignment: .top)
                        .help(desc)
                }

                Spacer(minLength: 28)
            }

            Divider().padding(.vertical, DS.Space.md)

            HStack(spacing: DS.Space.sm) {
                StatusPill(
                    text: status.text,
                    isActive: status.isActive,
                    color: status.color
                )
                if let meta {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: DS.Space.sm)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(DS.Space.lg)
        .frame(maxWidth: .infinity, minHeight: 132, alignment: .topLeading)
        .glassCard(cornerRadius: DS.Radius.card)
        .overlay(
            RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                .strokeBorder(Color.primary.opacity(isHovering ? 0.18 : 0))
        )
    }

    /// 工具图标。
    ///
    /// 徽板本身画 30pt，但**热区**抬到 44pt（DS.Metric.minimumTouchTarget）：
    /// 图标小一点没关系，手不用瞄那么准 —— 触控板上 30pt 的目标很难点中。
    ///
    /// 用 minHeight + top 对齐而不是直接给 44×44：徽板还是原来那么大，
    /// 只是热区变高，不会把标题挤下去。
    private var iconContainer: some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(isInactive ? Color.secondary : Color.accentColor)
            .frame(width: DS.Metric.toolIconSize, height: DS.Metric.toolIconSize)
            .background(
                (isInactive ? Color.secondary : Color.accentColor).opacity(0.14),
                in: RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            )
            .frame(minHeight: DS.Metric.minimumTouchTarget, alignment: .top)
            .contentShape(Rectangle())
    }

    private var pinIcon: some View {
        Image(systemName: isPinned ? "pin.fill" : "pin")
            .font(.system(size: 14))
            .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
            .frame(width: DS.Metric.iconButtonSize, height: DS.Metric.iconButtonSize)
            .contentShape(Rectangle())
            .help(isPinned ? L10n.t("取消置顶") : L10n.t("置顶"))
    }
}

// MARK: - 卡片按钮样式

/// 卡片按钮的按下反馈：轻微缩放 + 背景压一层 primary。
///
/// 用普通 ButtonStyle（不是 PrimitiveButtonStyle）—— 后者的 Configuration
/// 只有 `trigger`，拿不到 `isPressed`，按压反馈就没法自己做。
struct ToolCardButtonStyle: ButtonStyle {

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.985 : 1))
            .background(
                RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous)
                    .fill(Color.primary.opacity(configuration.isPressed ? 0.06 : 0))
            )
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
