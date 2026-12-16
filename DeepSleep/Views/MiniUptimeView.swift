//
//  MiniUptimeView.swift
//  Deep Sleep
//
//  「Mini Uptime」工具页：监控列表、添加与编辑、启停、最近状态与历史摘要、
//  本机 WebUI 的地址与监听错误。
//
//  ## 这一页只做展示与转发
//
//  探测、状态机、落盘、HTTP 服务都在 Core 里（`MiniUptimeService` /
//  `MiniUptimeWebServer`）。视图这一层不碰网络：按钮点下去只是 `await`
//  服务的方法，探测在服务的异步调用里跑，`body` 里没有任何 I/O。
//
//  ## 循环常驻
//
//  `.task` 里只做「幂等启动」：`service.start()` 已经在跑就什么都不做。
//  页面消失**不停**循环 —— 监控要一直跑，这和页面采样那套是两回事。
//

import SwiftUI
import UserNotifications

// MARK: - 页面

struct MiniUptimeView: View {

    @ObservedObject private var service = MiniUptimeService.shared
    @ObservedObject private var web = MiniUptimeWebServer.shared

    @State private var draft: MiniUptimeDraft?
    @State private var pendingDelete: TlDeleteRequest?
    @State private var maintenanceDraft: MiniUptimeMaintenanceDraft?
    @State private var pendingMaintenanceDelete: TlDeleteRequest?
    @State private var probing: Set<UUID> = []
    @State private var didCopyAddress = false
    /// WebUI 的端口与 IPv6 开关草稿：编辑后提交给服务，正在跑就自动重启。
    @State private var portDraft: Int = Int(MiniUptimeWebServer.defaultPort)
    @State private var ipv6Draft: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            overviewCard
            maintenanceCard
            monitorsCard
            webCard
            Spacer(minLength: 0)
        }
        .pageLayout()
        .onAppear {
            portDraft = Int(web.preferredPort)
            ipv6Draft = web.ipv6Enabled
        }
        .task {
            // 状态转故障时发本机通知。挂在这里而不是离开页面就撤掉 ——
            // 服务是单例，回调跟着服务活。
            MiniUptimeWebServer.liveStatusSource = {
                let sample = SystemMetricsCollector.shared.sample
                var status = MiniUptimeSystemStatus()
                status.cpuPercent = sample.overallCPUPercent
                status.memoryPercent = sample.memory?.usedPercent
                status.cpuTemperatureCelsius = ThermalMonitor.shared.hottestCelsius
                status.downloadBytesPerSecond = sample.network?.downloadBytesPerSecond
                status.uploadBytesPerSecond = sample.network?.uploadBytesPerSecond
                status.loadAverage = sample.loadAverage.first
                status.sampledAt = sample.sampledAt
                return status.isEmpty ? nil : status
            }
            service.onTransitionToDown = { monitor in
                MiniUptimeNotifier.postDown(monitor)
            }
            service.start()
            if !web.state.isRunning, web.state.error == nil {
                web.start()
            }
        }
        .sheet(item: $draft) { draft in
            MiniUptimeEditorView(
                draft: draft,
                onCancel: { self.draft = nil },
                onSave: { config in
                    let issues = draft.isNew
                        ? service.addMonitor(config)
                        : service.updateMonitor(config)
                    if issues.isEmpty { self.draft = nil }
                    return issues
                })
        }
        .deleteConfirmation($pendingDelete)
    }

    // MARK: 概览

    private var overviewCard: some View {
        SectionCard(
            title: "Mini Uptime",
            symbol: "waveform.path.ecg",
            accent: DS.Tone.info,
            accessory: AnyView(overviewAccessory)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.md) {
                    StatusPill(text: runStateText,
                               isActive: service.isRunning && !service.isPaused,
                               color: runStateColor)
                    if let lastTick = service.lastTickAt {
                        Text(L10n.f("上一次检查：{0}", Self.timeFormatter.string(from: lastTick)))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: DS.Space.sm)
                    Text(L10n.f("共 {0} 条监控", service.monitors.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let error = service.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                }
            }
        }
    }

    private var overviewAccessory: some View {
        HStack(spacing: DS.Space.sm) {
            Button {
                if service.isPaused {
                    service.resume()
                } else {
                    service.pause()
                }
            } label: {
                Label(service.isPaused ? L10n.t("继续监控") : L10n.t("暂停监控"),
                      systemImage: service.isPaused ? "play.fill" : "pause.fill")
                    .font(.caption)
            }
            .disabled(!service.isRunning)

            Button {
                draft = MiniUptimeDraft(config: .empty, isNew: true)
            } label: {
                Label(L10n.t("添加监控"), systemImage: "plus")
                    .font(.caption)
            }
        }
    }

    private var runStateText: String {
        if service.isPaused { return L10n.t("已暂停") }
        return service.isRunning ? L10n.t("监控中") : L10n.t("已停止")
    }

    private var runStateColor: Color {
        if service.isPaused { return DS.Tone.caution }
        return service.isRunning ? DS.Tone.good : DS.Tone.idle
    }

    // MARK: 维护事件

    private var maintenanceCard: some View {
        SectionCard(
            title: L10n.t("维护事件"),
            subtitle: L10n.t("维护窗口内探测失败不计故障、不发通知，历史色块标黄。"),
            symbol: "wrench.and.screwdriver",
            accent: DS.Tone.caution,
            accessory: AnyView(
                Button {
                    maintenanceDraft = MiniUptimeMaintenanceDraft(
                        event: nil, monitors: service.monitors)
                } label: {
                    Label(L10n.t("发布维护事件"), systemImage: "plus")
                        .font(.caption)
                }
            )
        ) {
            if service.maintenanceEvents.isEmpty {
                Text(L10n.t("还没有维护事件。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Space.md)
                    .insetPanel()
            } else {
                VStack(spacing: DS.Space.sm) {
                    ForEach(service.maintenanceEvents) { event in
                        maintenanceRow(event)
                    }
                }
            }
        }
        .sheet(item: $maintenanceDraft) { draft in
            MiniUptimeMaintenanceEditorView(
                draft: draft,
                onCancel: { self.maintenanceDraft = nil },
                onSave: { event in
                    let issues = service.publishMaintenanceEvent(event)
                    if issues.isEmpty { self.maintenanceDraft = nil }
                    return issues
                })
        }
        .deleteConfirmation($pendingMaintenanceDelete)
    }

    private func maintenanceRow(_ event: MiniUptimeMaintenanceEvent) -> some View {
        let phase = event.phase(at: Date())
        let phaseColor: Color
        switch phase {
        case .active: phaseColor = DS.Tone.notice
        case .scheduled: phaseColor = DS.Tone.caution
        case .ended: phaseColor = DS.Tone.idle
        }
        let scopeText = event.monitorIDs.isEmpty
            ? L10n.t("全部监控")
            : L10n.f("{0} 条监控", event.monitorIDs.count)
        return VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Text(event.title)
                    .font(.headline)
                Tag(text: phase.displayName, color: phaseColor)
                Text(scopeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: DS.Space.sm)
                Button(L10n.t("编辑")) {
                    maintenanceDraft = MiniUptimeMaintenanceDraft(
                        event: event, monitors: service.monitors)
                }
                .controlSize(.small)
                Button(role: .destructive) {
                    pendingMaintenanceDelete = TlDeleteRequest(
                        title: L10n.t("删除维护事件"),
                        message: L10n.f("删除「{0}」？", event.title),
                        perform: { service.removeMaintenanceEvent(id: event.id) })
                } label: {
                    Text(L10n.t("删除"))
                }
                .controlSize(.small)
            }
            Text(Self.maintenanceTimeText(event))
                .font(.caption)
                .foregroundStyle(.secondary)
            if !event.note.isEmpty {
                Text(event.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(DS.Space.md)
        .insetPanel()
    }

    // MARK: 监控列表

    private var monitorsCard: some View {
        SectionCard(
            title: L10n.t("监控"),
            subtitle: L10n.t("每条监控独立计时；暂停或停用的那条不探测。"),
            symbol: "list.bullet.rectangle"
        ) {
            if service.monitors.isEmpty {
                Text(L10n.t("还没有监控。点右上角的「添加监控」开始。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(DS.Space.md)
                    .insetPanel()
            } else {
                VStack(spacing: DS.Space.md) {
                    ForEach(service.monitors) { monitor in
                        monitorRow(monitor)
                    }
                }
            }
        }
    }

    private func monitorRow(_ monitor: MiniUptimeMonitor) -> some View {
        let maintenance = service.activeMaintenanceEvent(for: monitor.id)
        return VStack(alignment: .leading, spacing: DS.Space.sm) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Text(monitor.config.name)
                    .font(.headline)
                Tag(text: maintenance != nil ? L10n.t("维护中") : monitor.statusText,
                    color: maintenance != nil ? DS.Tone.notice : statusColor(monitor))
                Text(monitor.config.kind.displayName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: DS.Space.sm)
                Toggle("", isOn: Binding(
                    get: { monitor.config.isEnabled },
                    set: { service.setEnabled($0, for: monitor.id) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }

            Text(Self.targetText(monitor.config))
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            expiryLines(monitor)

            HStack(spacing: DS.Space.xl) {
                metric(L10n.t("延迟"), latencyText(monitor))
                metric(L10n.t("成功率"), rateText(monitor))
                metric(L10n.t("最近一次"), monitor.lastResult.map {
                    Self.timeFormatter.string(from: $0.timestamp)
                } ?? L10n.t("还没测过"))
                Spacer(minLength: 0)
            }

            if let detail = monitor.lastResult?.detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(monitor.status == .down ? DS.Tone.critical : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DS.Space.sm) {
                historyBars(monitor)
                Spacer(minLength: DS.Space.sm)
                Button {
                    probeNow(monitor.id)
                } label: {
                    if probing.contains(monitor.id) {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(L10n.t("立即检测"))
                    }
                }
                .disabled(probing.contains(monitor.id))
                .controlSize(.small)

                Button(L10n.t("编辑")) {
                    draft = MiniUptimeDraft(config: monitor.config, isNew: false)
                }
                .controlSize(.small)

                Button(role: .destructive) {
                    pendingDelete = TlDeleteRequest(
                        title: L10n.t("删除监控"),
                        message: L10n.f("删除「{0}」？它的历史与当前状态会一起删掉。",
                                        monitor.config.name),
                        perform: { service.removeMonitor(id: monitor.id) })
                } label: {
                    Text(L10n.t("删除"))
                }
                .controlSize(.small)
            }
        }
        .padding(DS.Space.md)
        .insetPanel()
    }

    private func metric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, design: .monospaced))
        }
    }

    private func historyBars(_ monitor: MiniUptimeMonitor) -> some View {
        let samples = Array(monitor.history.samples.suffix(24))
        return HStack(spacing: 2) {
            if samples.isEmpty {
                Text(L10n.t("还没有结果"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(samples.enumerated()), id: \.offset) { _, sample in
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(sampleColor(sample))
                        .frame(width: 4, height: 14)
                        .help(sampleTooltip(sample))
                }
            }
        }
        .accessibilityLabel(L10n.t("最近结果"))
    }

    private func sampleColor(_ sample: MiniUptimeSample) -> Color {
        switch sample.outcome {
        case .ok: return DS.Tone.good
        case .warning: return DS.Tone.notice
        case .failure: return DS.Tone.critical
        }
    }

    private func sampleTooltip(_ sample: MiniUptimeSample) -> String {
        let outcomeText: String
        if sample.outcome == .warning, sample.isMaintenance {
            outcomeText = L10n.t("维护中")
        } else {
            outcomeText = sample.outcome.displayName
        }
        var lines = [
            "\(Self.timeFormatter.string(from: sample.timestamp)) · \(outcomeText) · \(Self.latencyFormatter(sample.latencyMilliseconds))",
        ]
        if !sample.detail.isEmpty { lines.append(sample.detail) }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder
    private func expiryLines(_ monitor: MiniUptimeMonitor) -> some View {
        let hasDomain = MiniUptimeExpiryProbe.domainName(for: monitor.config) != nil
        let hasCertificate = MiniUptimeExpiryProbe.tlsTarget(for: monitor.config) != nil
        if hasDomain || hasCertificate {
            HStack(spacing: DS.Space.lg) {
                if hasDomain {
                    expiryItem(L10n.t("域名有效期"),
                               expiresAt: monitor.expiry.domainExpiresAt,
                               checkedAt: monitor.expiry.domainCheckedAt,
                               error: monitor.expiry.domainError)
                }
                if hasCertificate {
                    expiryItem(L10n.t("证书有效期"),
                               expiresAt: monitor.expiry.certificateExpiresAt,
                               checkedAt: monitor.expiry.certificateCheckedAt,
                               error: monitor.expiry.certificateError)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func expiryItem(_ label: String, expiresAt: Date?,
                            checkedAt: Date?, error: String?) -> some View {
        let now = Date()
        let state = MiniUptimeExpiryRules.state(expiresAt: expiresAt, now: now)
        let color: Color
        switch state {
        case .valid: color = DS.Tone.good
        case .expiringSoon: color = DS.Tone.notice
        case .expired: color = DS.Tone.critical
        case .unknown: color = .secondary
        }
        let value: String
        if let expiresAt {
            let dateText = Self.dateFormatter.string(from: expiresAt)
            let days = MiniUptimeExpiryRules.daysRemaining(expiresAt: expiresAt, now: now)
            if state == .expired {
                value = L10n.f("{0}（已过期 {1} 天）", dateText, String(max(1, -days)))
            } else {
                value = L10n.f("{0}（剩余 {1} 天）", dateText, String(max(0, days)))
            }
        } else {
            value = checkedAt == nil ? L10n.t("等待查询") : L10n.t("暂未查到")
        }
        return HStack(spacing: 4) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2)
                .foregroundStyle(color)
                .textSelection(.enabled)
        }
        .help(error ?? "")
    }

    private func statusColor(_ monitor: MiniUptimeMonitor) -> Color {
        if !monitor.config.isEnabled { return DS.Tone.idle }
        switch monitor.status {
        case .up: return DS.Tone.good
        case .down: return DS.Tone.critical
        case .pending: return DS.Tone.caution
        }
    }

    private func latencyText(_ monitor: MiniUptimeMonitor) -> String {
        guard let milliseconds = monitor.lastResult?.latencyMilliseconds else {
            return L10n.t("—")
        }
        return Self.latencyFormatter(milliseconds)
    }

    private func rateText(_ monitor: MiniUptimeMonitor) -> String {
        guard let rate = monitor.history.successRate else { return L10n.t("—") }
        return String(format: "%.0f%%", rate * 100)
    }

    private func probeNow(_ id: UUID) {
        guard !probing.contains(id) else { return }
        probing.insert(id)
        Task {
            await service.probeNow(id: id)
            probing.remove(id)
        }
    }

    // MARK: 本机 WebUI

    private var webCard: some View {
        SectionCard(
            title: L10n.t("本机 WebUI"),
            symbol: "safari",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.md) {
                    StatusPill(text: webStateText,
                               isActive: web.state.isRunning,
                               color: web.state.error == nil
                                   ? (web.state.isRunning ? DS.Tone.good : DS.Tone.idle)
                                   : DS.Tone.critical)
                    if web.state.isRunning {
                        Text(L10n.f("已响应 {0} 次请求", web.state.requestCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: DS.Space.sm)
                    if web.state.isRunning {
                        Button(L10n.t("停止")) { web.stop() }
                            .controlSize(.small)
                    } else {
                        Button(L10n.t("启动")) { web.start() }
                            .controlSize(.small)
                    }
                }

                HStack(spacing: DS.Space.md) {
                    Text(L10n.t("端口"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("8787", value: $portDraft, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 76)
                        .onSubmit { applyWebSettings() }
                    Toggle(L10n.t("IPv6"), isOn: $ipv6Draft)
                        .toggleStyle(.checkbox)
                        .onChange(of: ipv6Draft) { _, _ in applyWebSettings() }
                    Spacer(minLength: DS.Space.sm)
                    Text(L10n.t("端口被占用时换一个；改完自动重启服务"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                if let error = web.state.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let address = web.state.localAddress {
                    addressRow(address)
                }

                if let ipv6 = web.state.ipv6Address {
                    HStack(spacing: DS.Space.sm) {
                        Text("IPv6")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(ipv6)
                            .font(.system(size: 12, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                if !web.state.isRunning, let error = web.state.error, !error.isEmpty {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 把端口与 IPv6 草稿提交给服务；正在跑就按新设置重启。
    private func applyWebSettings() {
        guard (1...65535).contains(portDraft) else {
            portDraft = Int(web.preferredPort)
            return
        }
        let portChanged = UInt16(portDraft) != web.preferredPort
        let ipv6Changed = ipv6Draft != web.ipv6Enabled
        guard portChanged || ipv6Changed else { return }
        web.preferredPort = UInt16(portDraft)
        web.ipv6Enabled = ipv6Draft
        if web.state.isRunning {
            web.restart()
        }
    }

    private func addressRow(_ address: String) -> some View {
        HStack(spacing: DS.Space.sm) {
            Text("IPv4")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(address)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
            Button(didCopyAddress ? L10n.t("已复制") : L10n.t("复制")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address, forType: .string)
                didCopyAddress = true
            }
            .controlSize(.small)
            Button(L10n.t("打开")) {
                if let url = URL(string: address) {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
    }

    private var webStateText: String {
        if let error = web.state.error, !error.isEmpty { return L10n.t("启动失败") }
        return web.state.isRunning ? L10n.t("运行中") : L10n.t("未运行")
    }

    // MARK: 文案与格式

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()

    static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static let maintenanceTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hans_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    static func maintenanceTimeText(_ event: MiniUptimeMaintenanceEvent) -> String {
        L10n.f("{0} 至 {1}",
               maintenanceTimeFormatter.string(from: event.startsAt),
               maintenanceTimeFormatter.string(from: event.endsAt))
    }

    static func latencyFormatter(_ milliseconds: Double) -> String {
        if milliseconds >= 1000 {
            return String(format: "%.2f s", milliseconds / 1000)
        }
        return String(format: "%.0f ms", milliseconds)
    }

    /// 列表里显示的目标。HTTP 显示完整 URL，TCP 显示主机:端口。
    static func targetText(_ config: MiniUptimeMonitorConfig) -> String {
        switch config.kind {
        case .http:
            return MiniUptimeTargetParser.parse(config)?.urlString ?? config.target
        case .tcp:
            let port = config.port.map(String.init) ?? "—"
            return "\(config.target):\(port)"
        case .ping, .dns:
            return config.target
        }
    }
}

// MARK: - 编辑草稿

struct MiniUptimeDraft: Identifiable {
    let id = UUID()
    var config: MiniUptimeMonitorConfig
    var isNew: Bool
}

// MARK: - 编辑表单

struct MiniUptimeEditorView: View {

    let isNew: Bool
    let onCancel: () -> Void
    let onSave: (MiniUptimeMonitorConfig) -> [MiniUptimeValidationError]

    @State private var config: MiniUptimeMonitorConfig
    @State private var portText: String
    @State private var issues: [MiniUptimeValidationError] = []
    @State private var showsAdvanced = false

    init(draft: MiniUptimeDraft,
         onCancel: @escaping () -> Void,
         onSave: @escaping (MiniUptimeMonitorConfig) -> [MiniUptimeValidationError]) {
        self.isNew = draft.isNew
        self.onCancel = onCancel
        self.onSave = onSave
        _config = State(initialValue: draft.config)
        _portText = State(initialValue: draft.config.port.map(String.init) ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(isNew ? L10n.t("新建监控") : L10n.t("编辑监控"))
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: DS.Space.md,
                 verticalSpacing: DS.Space.sm) {
                GridRow {
                    label(L10n.t("名称"))
                    TextField(L10n.t("例如：官网"), text: $config.name)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    label(L10n.t("类型"))
                    Picker("", selection: $config.kind) {
                        ForEach(MiniUptimeProbeKind.allCases, id: \.self) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .labelsHidden()
                }
                GridRow {
                    label(L10n.t("目标"))
                    VStack(alignment: .leading, spacing: 2) {
                        TextField(targetPlaceholder, text: $config.target)
                            .textFieldStyle(.roundedBorder)
                        Text(targetHint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                if config.kind == .tcp || config.kind == .http {
                    GridRow {
                        label(config.kind == .tcp ? L10n.t("端口") : L10n.t("端口（可选）"))
                        TextField("", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 100)
                    }
                }
                if config.kind == .http {
                    GridRow {
                        label(L10n.t("路径"))
                        TextField("/", text: $config.path)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }

            DisclosureGroup(isExpanded: $showsAdvanced) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    Grid(alignment: .leading, horizontalSpacing: DS.Space.md,
                         verticalSpacing: DS.Space.sm) {
                        GridRow {
                            label(L10n.t("地址族"))
                            Picker("", selection: $config.addressFamily) {
                                ForEach(MiniUptimeAddressFamily.allCases, id: \.self) { family in
                                    Text(family.displayName).tag(family)
                                }
                            }
                            .labelsHidden()
                        }
                        GridRow {
                            label(L10n.t("间隔（秒）"))
                            Stepper(value: $config.intervalSeconds, in: 5...86400, step: 5) {
                                Text("\(config.intervalSeconds)").monospacedDigit()
                            }
                            .frame(width: 140)
                        }
                        GridRow {
                            label(L10n.t("超时（秒）"))
                            Stepper(value: $config.timeoutSeconds, in: 1...120) {
                                Text("\(config.timeoutSeconds)").monospacedDigit()
                            }
                            .frame(width: 140)
                        }
                        GridRow {
                            label(L10n.t("失败重试"))
                            Stepper(value: $config.retries, in: 0...5) {
                                Text("\(config.retries)").monospacedDigit()
                            }
                            .frame(width: 140)
                        }
                        GridRow {
                            label(L10n.t("连续失败几次算故障"))
                            Stepper(value: $config.failureThreshold, in: 1...10) {
                                Text("\(config.failureThreshold)").monospacedDigit()
                            }
                            .frame(width: 140)
                        }
                        GridRow {
                            label(L10n.t("连续成功几次算恢复"))
                            Stepper(value: $config.recoveryThreshold, in: 1...10) {
                                Text("\(config.recoveryThreshold)").monospacedDigit()
                            }
                            .frame(width: 140)
                        }
                    }
                    Toggle(L10n.t("故障时发本机通知"), isOn: $config.notifyOnDown)
                }
                .padding(.top, DS.Space.sm)
            } label: {
                Text(L10n.t("高级设置"))
                    .font(.callout)
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                        Label(issue.message, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                    }
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("保存")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 480, alignment: .topLeading)
    }

    /// 目标输入框的占位符，按类型给一个能照着填的例子。
    private var targetPlaceholder: String {
        switch config.kind {
        case .http: return "https://example.com"
        case .tcp, .ping: return L10n.t("域名或 IP")
        case .dns: return "example.com"
        }
    }

    /// 目标字段下面那行提示，只留填这一格要用的信息。
    private var targetHint: String {
        switch config.kind {
        case .http:
            return L10n.t("完整 URL，或域名与端口。https 默认 443，http 默认 80。")
        case .tcp:
            return L10n.t("域名或 IP，端口填在下一行。")
        case .ping:
            return L10n.t("域名或 IP。IPv6 可以直接写 ::1。")
        case .dns:
            return L10n.t("域名。按地址族查 A 或 AAAA 记录。")
        }
    }


    private func label(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 150, alignment: .trailing)
    }

    private func save() {
        var candidate = config
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        candidate.port = trimmed.isEmpty ? nil : Int(trimmed)
        let problems = onSave(candidate)
        issues = problems
    }
}

// MARK: - 维护事件编辑

struct MiniUptimeMaintenanceDraft: Identifiable {
    let id = UUID()
    var event: MiniUptimeMaintenanceEvent?
    var monitors: [MiniUptimeMonitor]
}

struct MiniUptimeMaintenanceEditorView: View {

    let isNew: Bool
    let monitors: [MiniUptimeMonitor]
    let onCancel: () -> Void
    let onSave: (MiniUptimeMaintenanceEvent) -> [MiniUptimeMaintenanceValidationError]

    @State private var event: MiniUptimeMaintenanceEvent
    @State private var applyToAll: Bool
    @State private var selectedMonitorIDs: Set<UUID>
    @State private var issues: [MiniUptimeMaintenanceValidationError] = []

    init(draft: MiniUptimeMaintenanceDraft,
         onCancel: @escaping () -> Void,
         onSave: @escaping (MiniUptimeMaintenanceEvent) -> [MiniUptimeMaintenanceValidationError]) {
        self.isNew = draft.event == nil
        self.monitors = draft.monitors
        self.onCancel = onCancel
        self.onSave = onSave
        let now = Date()
        let initial = draft.event ?? MiniUptimeMaintenanceEvent(
            title: "",
            startsAt: now,
            endsAt: now.addingTimeInterval(3600))
        _event = State(initialValue: initial)
        _applyToAll = State(initialValue: initial.monitorIDs.isEmpty)
        _selectedMonitorIDs = State(initialValue: Set(initial.monitorIDs))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(isNew ? L10n.t("发布维护事件") : L10n.t("编辑维护事件"))
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: DS.Space.md,
                 verticalSpacing: DS.Space.sm) {
                GridRow {
                    label(L10n.t("标题"))
                    TextField(L10n.t("例如：机房网络升级"), text: $event.title)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    label(L10n.t("开始时间"))
                    DatePicker("", selection: $event.startsAt,
                               displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
                GridRow {
                    label(L10n.t("结束时间"))
                    DatePicker("", selection: $event.endsAt,
                               displayedComponents: [.date, .hourAndMinute])
                        .labelsHidden()
                }
                GridRow {
                    label(L10n.t("说明"))
                    TextField(L10n.t("可选，例如升级内容与影响范围"), text: $event.note)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    label(L10n.t("范围"))
                    Toggle(L10n.t("应用到全部监控"), isOn: $applyToAll)
                        .toggleStyle(.checkbox)
                }
            }

            if !applyToAll {
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    if monitors.isEmpty {
                        Text(L10n.t("还没有监控，无法选择范围。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(L10n.t("选择受影响的监控"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        ForEach(monitors) { monitor in
                            Toggle(isOn: Binding(
                                get: { selectedMonitorIDs.contains(monitor.id) },
                                set: { enabled in
                                    if enabled {
                                        selectedMonitorIDs.insert(monitor.id)
                                    } else {
                                        selectedMonitorIDs.remove(monitor.id)
                                    }
                                })) {
                                Text(monitor.config.name)
                                    .font(.callout)
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
                .padding(DS.Space.md)
                .insetPanel()
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(issues.enumerated()), id: \.offset) { _, issue in
                        Label(issue.message, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                    }
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? L10n.t("发布") : L10n.t("保存")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 480, alignment: .topLeading)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(width: 110, alignment: .trailing)
    }

    private func save() {
        var candidate = event
        candidate.monitorIDs = applyToAll ? [] : Array(selectedMonitorIDs)
        issues = onSave(candidate)
    }
}

// MARK: - 本机通知

/// 状态转故障时的系统通知。
///
/// 只在应用里跑（测试不碰它）。没授权时 `add` 会静默失败 ——
/// 通知授权是应用启动时统一申请的，这里不重复弹框。
enum MiniUptimeNotifier {

    static func postDown(_ monitor: MiniUptimeMonitor) {
        let content = UNMutableNotificationContent()
        content.title = L10n.t("监控故障")
        content.body = L10n.f("{0} 探测失败：{1}",
                              monitor.config.name,
                              monitor.lastResult?.detail ?? L10n.t("没有拿到结果"))
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "miniuptime-\(monitor.id.uuidString)-\(Int(Date().timeIntervalSince1970))",
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }
}
