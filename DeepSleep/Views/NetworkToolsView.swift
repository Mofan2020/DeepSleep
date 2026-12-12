//
//  NetworkToolsView.swift
//  Deep Sleep
//
//  「网络工具」页：Whois / DNS Lookup / Ping 三个查询，结果原文与摘要并排显示。
//
//  ## 这一页只做表单与展示
//
//  命令构造、校验、执行、解析都在 Core 里：
//
//    NetworkToolCommandBuilder（N1）→ NetworkToolService（N2）→ ExternalCommand
//
//  视图这一层不启动进程、不做 I/O。按钮点下去只是发起一个 Task，
//  结果回来之后渲染 ——— `body` 里没有任何命令执行。
//
//  ## 状态约定
//
//    - 三个工具各自独立：运行中、结果、错误互不影响；
//    - 输入校验在启动子进程**之前**完成：校验不过只显示一行内联提示，
//      一个 Task 都不起；
//    - 新查询取消同类旧查询：每个工具各有一个 runID，旧 Task 的迟到结果
//      按 runID 丢掉，不会盖掉新查询的状态；
//    - 取消走 Task.cancel()，子进程由 ExternalCommand 真正终止；
//    - 结果与错误都是内联的，不弹窗。
//

import SwiftUI
// NSPasteboard 在 AppKit 里。SwiftUI 不保证把它带进来，显式导入。
import AppKit

// MARK: - 页面

struct NetworkToolsView: View {

    /// 三个工具。
    private enum Tab: String, CaseIterable, Identifiable {
        case whois
        case dns
        case ping

        var id: String { rawValue }

        var title: String {
            switch self {
            case .whois: return "Whois"
            case .dns:   return L10n.t("DNS 查询")
            case .ping:  return "Ping"
            }
        }

        var symbol: String {
            switch self {
            case .whois: return "doc.text.magnifyingglass"
            case .dns:   return "magnifyingglass"
            case .ping:  return "dot.radiowaves.left.and.right"
            }
        }
    }

    /// 一个工具的运行状态。三个工具各一份。
    private struct ToolRunState {
        var isRunning = false
        var result: NetworkToolRunResult?
        var validationMessage: String?
        var task: Task<Void, Never>?
        /// 每次重跑换一个。旧 Task 的迟到结果按它丢弃。
        var runID = UUID()
    }

    /// 服务是结构体（无状态），一份就够。执行器默认转给 ExternalCommand。
    private static let service = NetworkToolService()

    @State private var tab: Tab = .whois
    @State private var copiedTab: Tab?

    // Whois
    @State private var whoisTarget = ""
    @State private var whois = ToolRunState()

    // DNS
    @State private var dnsHost = ""
    @State private var dnsType: DNSRecordType = .a
    @State private var dnsServer = ""
    @State private var dns = ToolRunState()

    // Ping
    @State private var pingHost = ""
    @State private var ping = ToolRunState()

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            headerCard

            switch tab {
            case .whois: whoisCard
            case .dns:   dnsCard
            case .ping:  pingCard
            }

            Spacer(minLength: 0)
        }
        .pageLayout()
        .onDisappear {
            // 切走页面时把还在跑的查询停掉 —— 子进程会真被终止，不是只把
            // 进度条藏起来。
            cancelAll()
        }
    }

    // MARK: 顶部

    private var headerCard: some View {
        SectionCard(
            title: L10n.t("网络工具"),
            subtitle: L10n.t("用系统自带的 whois、dig 与 ping 查询域名、DNS 记录和连通性。只启动系统命令，不经过 shell。"),
            symbol: "network"
        ) {
            Picker("", selection: $tab) {
                ForEach(Tab.allCases) { tab in
                    Label(tab.title, systemImage: tab.symbol).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    // MARK: Whois

    private var whoisCard: some View {
        SectionCard(
            title: L10n.t("Whois 查询"),
            subtitle: L10n.t("查询域名或 IP 的注册信息。结果原文完整保留，摘要只是附加的一层。"),
            symbol: Tab.whois.symbol
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("域名或 IP，例如 example.com"), text: $whoisTarget)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { startWhois() }
                    runButtons(isRunning: whois.isRunning,
                               run: { startWhois() },
                               cancel: { whois.task?.cancel() })
                }

                resultBlock(state: whois, tab: .whois)
            }
        }
    }

    // MARK: DNS

    private var dnsCard: some View {
        SectionCard(
            title: L10n.t("DNS 查询"),
            subtitle: L10n.t("查询指定域名的 DNS 记录，可以指定使用的 DNS 服务器。"),
            symbol: Tab.dns.symbol
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("域名，例如 example.com"), text: $dnsHost)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { startDNS() }

                    Picker(L10n.t("记录类型"), selection: $dnsType) {
                        ForEach(DNSRecordType.allCases) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 100)

                    TextField(L10n.t("DNS 服务器 IP（可选）"), text: $dnsServer)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 200)
                        .onSubmit { startDNS() }
                }

                HStack(spacing: DS.Space.sm) {
                    Text(L10n.t("DNS 服务器留空时使用系统默认。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: DS.Space.sm)
                    runButtons(isRunning: dns.isRunning,
                               run: { startDNS() },
                               cancel: { dns.task?.cancel() })
                }

                resultBlock(state: dns, tab: .dns)
            }
        }
    }

    // MARK: Ping

    private var pingCard: some View {
        SectionCard(
            title: "Ping",
            subtitle: L10n.t("向目标发送 4 个 ICMP 包并统计往返时间。IPv6 地址自动使用 ping6。"),
            symbol: Tab.ping.symbol
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("域名或 IP，例如 1.1.1.1"), text: $pingHost)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { startPing() }
                    runButtons(isRunning: ping.isRunning,
                               run: { startPing() },
                               cancel: { ping.task?.cancel() })
                }

                resultBlock(state: ping, tab: .ping)
            }
        }
    }

    // MARK: 运行 / 取消按钮

    @ViewBuilder
    private func runButtons(isRunning: Bool,
                            run: @escaping () -> Void,
                            cancel: @escaping () -> Void) -> some View {
        Button(L10n.t("查询"), action: run)
        if isRunning {
            Button(L10n.t("取消"), action: cancel)
        }
    }

    // MARK: 结果

    @ViewBuilder
    private func resultBlock(state: ToolRunState, tab: Tab) -> some View {
        if let message = state.validationMessage {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(DS.Tone.critical)
                .fixedSize(horizontal: false, vertical: true)
        }

        if state.isRunning {
            HStack(spacing: DS.Space.sm) {
                ProgressView()
                    .controlSize(.small)
                Text(L10n.t("正在执行查询……"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }

        if let result = state.result {
            statusRow(result.status)

            if let command = result.command {
                Text(L10n.f("命令：{0}", command.preview))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let summary = result.summary, !summary.fields.isEmpty {
                summaryBlock(summary)
            }

            if let note = result.summary?.note {
                Label(note, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if result.hasRawOutput {
                rawOutputBlock(result, tab: tab)
            } else if case .succeeded = result.status {
                Text(L10n.t("命令没有输出。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func statusRow(_ status: NetworkToolRunStatus) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
            Image(systemName: statusSymbol(status))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(statusColor(status))
            Text(status.message)
                .font(.callout)
                .foregroundStyle(statusColor(status))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DS.Space.sm)
        }
    }

    private func statusSymbol(_ status: NetworkToolRunStatus) -> String {
        switch status {
        case .succeeded:   return "checkmark.circle.fill"
        case .cancelled:   return "xmark.circle"
        case .timedOut:    return "clock.badge.exclamationmark"
        case .unavailable: return "questionmark.circle.fill"
        case .launchFailed: return "exclamationmark.triangle.fill"
        case .exited:      return "exclamationmark.circle.fill"
        }
    }

    private func statusColor(_ status: NetworkToolRunStatus) -> Color {
        switch status {
        case .succeeded:
            return DS.Tone.good
        case .cancelled:
            return DS.Tone.idle
        case .timedOut, .exited:
            return DS.Tone.caution
        case .unavailable, .launchFailed:
            return DS.Tone.critical
        }
    }

    /// 摘要：标签 + 值。值可以选中复制。
    private func summaryBlock(_ summary: NetworkToolSummary) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            SubsectionHeader(title: L10n.t("摘要"), symbol: "list.bullet")
            ForEach(summary.fields) { field in
                HStack(alignment: .top, spacing: DS.Space.sm) {
                    Text(field.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 96, alignment: .leading)
                    Text(field.value)
                        .font(.caption)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    /// 原始输出：等宽、可滚动、可复制。原文一个字不改。
    private func rawOutputBlock(_ result: NetworkToolRunResult, tab: Tab) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(spacing: DS.Space.sm) {
                SubsectionHeader(title: L10n.t("原始输出"), symbol: "text.alignleft")
                Spacer(minLength: DS.Space.sm)
                Button(copiedTab == tab ? L10n.t("已复制") : L10n.t("复制输出")) {
                    copy(result.rawText, tab: tab)
                }
                .font(.caption)
            }

            ScrollView {
                Text(result.rawText)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Space.sm)
            }
            .frame(maxHeight: 280)
            .insetPanel()
        }
    }

    // MARK: 动作

    private func startWhois() {
        let target = whoisTarget
        switch NetworkToolCommandBuilder.whois(target: target) {
        case .failure(let error):
            // 校验不过：一个 Task 都不起；正在跑的同类查询也停掉 ——
            // 新查询失败不能再让旧查询的结果回来盖住错误提示。
            whois.task?.cancel()
            whois.task = nil
            whois.isRunning = false
            whois.result = nil
            whois.validationMessage = error.description
        case .success:
            // 新查询取消同类旧查询。
            whois.task?.cancel()
            whois.validationMessage = nil
            whois.result = nil
            whois.isRunning = true
            let runID = UUID()
            whois.runID = runID
            whois.task = Task { @MainActor in
                let result = await Self.service.runWhois(target: target)
                guard runID == whois.runID else { return }
                whois.result = result
                whois.isRunning = false
                whois.task = nil
            }
        }
    }

    private func startDNS() {
        let host = dnsHost
        let type = dnsType
        let server = dnsServer
        switch NetworkToolCommandBuilder.dns(host: host, type: type, server: server) {
        case .failure(let error):
            dns.task?.cancel()
            dns.task = nil
            dns.isRunning = false
            dns.result = nil
            dns.validationMessage = error.description
        case .success:
            dns.task?.cancel()
            dns.validationMessage = nil
            dns.result = nil
            dns.isRunning = true
            let runID = UUID()
            dns.runID = runID
            dns.task = Task { @MainActor in
                let result = await Self.service.runDNS(host: host, type: type, server: server)
                guard runID == dns.runID else { return }
                dns.result = result
                dns.isRunning = false
                dns.task = nil
            }
        }
    }

    private func startPing() {
        let host = pingHost
        switch NetworkToolCommandBuilder.ping(host: host) {
        case .failure(let error):
            ping.task?.cancel()
            ping.task = nil
            ping.isRunning = false
            ping.result = nil
            ping.validationMessage = error.description
        case .success:
            ping.task?.cancel()
            ping.validationMessage = nil
            ping.result = nil
            ping.isRunning = true
            let runID = UUID()
            ping.runID = runID
            ping.task = Task { @MainActor in
                let result = await Self.service.runPing(host: host)
                guard runID == ping.runID else { return }
                ping.result = result
                ping.isRunning = false
                ping.task = nil
            }
        }
    }

    /// 页面切走时停掉所有在跑的查询。
    private func cancelAll() {
        whois.task?.cancel()
        dns.task?.cancel()
        ping.task?.cancel()
    }

    private func copy(_ text: String, tab: Tab) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedTab = tab
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedTab == tab { copiedTab = nil }
        }
    }
}
