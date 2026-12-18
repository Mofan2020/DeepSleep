//
//  DevToolsView.swift
//  Deep Sleep
//
//  开发者工具界面：概览 / 软件包 / 服务 / 网站 四个页面 + 设置、配置、日志、站点编辑弹窗。
//

import SwiftUI
import AppKit

// MARK: - 小工具

private let devPanelBackground = Color(nsColor: .controlBackgroundColor).opacity(0.55)

private func devCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(devPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
}

private func devStatusText(_ status: DevServiceStatus) -> String {
    switch status {
    case .stopped:  return L10n.t("已停止")
    case .starting: return L10n.t("启动中")
    case .running:  return L10n.t("运行中")
    case .stopping: return L10n.t("停止中")
    }
}

private func devStatusColor(_ status: DevServiceStatus) -> Color {
    switch status {
    case .running:  return .green
    case .starting, .stopping: return .orange
    case .stopped:  return .secondary
    }
}

// MARK: - 概览

struct DevToolsOverviewView: View {

    @ObservedObject var service: DevToolsService
    @State private var showSettings = false

    init(service: DevToolsService = .shared) { self.service = service }

    private var running: [DevInstallation] { service.runningInstallations() }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("开发者工具"))
                            .font(.title2.bold())
                        Text(L10n.t("下载、安装并管理本地开发用的数据库、Web 服务器、运行时与内网穿透工具，不依赖 Homebrew。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        showSettings = true
                    } label: {
                        Label(L10n.t("设置"), systemImage: "gearshape")
                    }
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                    statCard(L10n.t("已安装软件包"), "\(service.installations.count)", "shippingbox")
                    statCard(L10n.t("运行中的服务"), "\(running.count)", "play.circle")
                    statCard(L10n.t("本地站点"), "\(service.sites.count)", "globe")
                    statCard(L10n.t("软件目录"), "\(DevToolsCatalog.shared.entries.reduce(0) { $0 + $1.releases.count })", "square.stack.3d.up")
                }

                if !HelperInstaller.isInstalled {
                    noticeRow(L10n.t("未安装特权助手：80/443 端口转发与 /etc/hosts 写入暂不可用，可在「完全控制」页安装。"), systemImage: "exclamationmark.triangle")
                }
                if let warning = service.hostsWarning {
                    noticeRow(warning, systemImage: "exclamationmark.triangle")
                }
                if let error = service.lastError {
                    noticeRow(error, systemImage: "xmark.octagon")
                }

                if !service.installations.isEmpty {
                    Text(L10n.t("已安装"))
                        .font(.headline)
                    VStack(spacing: 8) {
                        ForEach(service.installations.sorted { $0.installedAt > $1.installedAt }) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.kind.symbol)
                                    .frame(width: 22)
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.displayName)
                                    Text(item.method.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if item.kind.hasService {
                                    Circle()
                                        .fill(devStatusColor(service.state(for: item.id).status))
                                        .frame(width: 8, height: 8)
                                    Text(devStatusText(service.state(for: item.id).status))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(.vertical, 6)
                            .padding(.horizontal, 10)
                            .background(RoundedRectangle(cornerRadius: 8).fill(devPanelBackground))
                        }
                    }
                }
            }
            .padding(24)
        }
        .sheet(isPresented: $showSettings) {
            DevToolsSettingsSheet(service: service)
        }
    }

    private func statCard(_ title: String, _ value: String, _ symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Image(systemName: symbol)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 26, weight: .semibold, design: .rounded))
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(devPanelBackground))
    }

    private func noticeRow(_ text: String, systemImage: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.08)))
    }
}

// MARK: - 软件包

struct DevToolsPackagesView: View {

    @ObservedObject var service: DevToolsService
    @State private var query = ""
    @State private var expanded: Set<DevToolKind> = []

    init(service: DevToolsService = .shared) { self.service = service }

    private let catalog = DevToolsCatalog.shared

    private var kinds: [DevToolKind] {
        let all = DevToolKind.allCases
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return all }
        return all.filter {
            $0.displayName.localizedCaseInsensitiveContains(trimmed)
                || $0.summary.localizedCaseInsensitiveContains(trimmed)
                || $0.rawValue.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("软件包"))
                        .font(.title2.bold())
                    Text(L10n.t("每个版本可选择预编译包、国内镜像或源码编译，下载线路由 Deep Sleep 自动选择。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                TextField(L10n.t("搜索工具"), text: $query)
                    .textFieldStyle(.roundedBorder)

                if catalog.entries.isEmpty {
                    Text(L10n.t("内置软件目录缺失，无法安装软件包。"))
                        .foregroundStyle(.red)
                }

                ForEach(kinds) { kind in
                    packageCard(kind)
                }
            }
            .padding(24)
        }
    }

    private func packageCard(_ kind: DevToolKind) -> some View {
        let installed = service.installedInstallations(of: kind)
        let releases = catalog.releases(for: kind)
        let isExpanded = expanded.contains(kind)

        return VStack(alignment: .leading, spacing: 10) {
            Button {
                if isExpanded { expanded.remove(kind) } else { expanded.insert(kind) }
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: kind.symbol)
                        .font(.system(size: 16))
                        .frame(width: 26)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(kind.displayName)
                            .font(.headline)
                        Text(kind.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let latest = installed.first {
                        Text(L10n.f("已安装 {0}", latest.version))
                            .font(.caption)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Capsule().fill(Color.green.opacity(0.15)))
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                if !installed.isEmpty {
                    Divider()
                    ForEach(installed) { item in
                        HStack(spacing: 8) {
                            Text("v\(item.version)")
                                .font(.callout.monospacedDigit())
                            if let size = item.sizeBytes {
                                Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if item.method == .sourceBuild {
                                Text(L10n.t("源码编译"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(L10n.t("卸载")) {
                                Task { await service.uninstall(item.id) }
                            }
                            .disabled(service.state(for: item.id).status == .running)
                        }
                    }
                }

                Divider()
                if releases.isEmpty {
                    Text(L10n.t("目录里没有这款工具的版本。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(releases) { release in
                    let key = service.installKey(kind, release.version)
                    let isInstalled = service.isInstalled(kind: kind, version: release.version)
                    let isInstalling = service.installingKeys.contains(key)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            Text("v\(release.version)")
                                .font(.callout.monospacedDigit())
                            if let label = release.channelLabel, !label.isEmpty {
                                Text(label)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isInstalled {
                                Text(L10n.t("已安装"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else if isInstalling {
                                Text(L10n.t("安装中…"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                ForEach(catalog.availableMethods(kind: kind, version: release.version)) { method in
                                    Button(method.title) {
                                        Task { await service.install(kind: kind, version: release.version, method: method) }
                                    }
                                    .help(method.detail)
                                    .disabled(isInstalling)
                                }
                            }
                        }
                        if let progress = service.installProgress[key] {
                            VStack(alignment: .leading, spacing: 4) {
                                if let fraction = progress.fraction {
                                    ProgressView(value: min(max(fraction, 0), 1))
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.linear)
                                }
                                Text("\(progress.stage.title) \(progress.detail)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let error = service.installErrors[key] {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.red)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(devPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }
}

// MARK: - 服务

struct DevToolsServicesView: View {

    @ObservedObject var service: DevToolsService
    @State private var configTarget: DevInstallation?
    @State private var logTarget: DevInstallation?
    @State private var busy: Set<UUID> = []

    init(service: DevToolsService = .shared) { self.service = service }

    private var services: [DevInstallation] {
        service.installations
            .filter { $0.kind.hasService }
            .sorted { $0.kind.displayName.localizedCaseInsensitiveCompare($1.kind.displayName) == .orderedAscending }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("服务"))
                        .font(.title2.bold())
                    Text(L10n.t("启动、停止服务，修改配置并查看日志。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if services.isEmpty {
                    devCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L10n.t("还没有安装可以启动的服务"))
                                .font(.headline)
                            Text(L10n.t("到「软件包」里安装数据库、Web 服务器或其它工具后会出现在这里。"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                ForEach(services) { item in
                    serviceRow(item)
                }
            }
            .padding(24)
        }
        .sheet(item: $configTarget) { item in
            DevToolsConfigSheet(service: service, installationID: item.id)
                .frame(minWidth: 560, minHeight: 520)
        }
        .sheet(item: $logTarget) { item in
            DevToolsLogSheet(service: service, installation: item)
                .frame(minWidth: 640, minHeight: 460)
        }
    }

    @ViewBuilder
    private func serviceRow(_ item: DevInstallation) -> some View {
        let state = service.state(for: item.id)
        let isBusy = busy.contains(item.id) || state.status == .starting || state.status == .stopping

        devCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: item.kind.symbol)
                        .frame(width: 24)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.displayName)
                            .font(.headline)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(devStatusColor(state.status))
                                .frame(width: 8, height: 8)
                            Text(devStatusText(state.status))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let pid = state.pid, state.status == .running {
                                Text("PID \(pid)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()

                    if state.status == .running {
                        Button(L10n.t("停止")) {
                            Task {
                                busy.insert(item.id)
                                await service.stop(item.id)
                                busy.remove(item.id)
                            }
                        }
                        Button(L10n.t("重启")) {
                            Task {
                                busy.insert(item.id)
                                await service.restart(item.id)
                                busy.remove(item.id)
                            }
                        }
                    } else {
                        Button(L10n.t("启动")) {
                            Task {
                                busy.insert(item.id)
                                await service.start(item.id)
                                busy.remove(item.id)
                            }
                        }
                    }

                    Button(L10n.t("配置")) { configTarget = item }
                    Button(L10n.t("日志")) { logTarget = item }
                }

                if let error = state.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                let reader = DevConfigReader(service.resolvedConfig(for: item))
                let portsText = item.kind.schemaSummaryPorts(reader)
                if !portsText.isEmpty {
                    Text(portsText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

private extension DevToolKind {
    func schemaSummaryPorts(_ reader: DevConfigReader) -> String {
        let schema = DevToolSpec.schema(for: self)
        var parts: [String] = []
        for field in schema.fields {
            if case .port = field.type, let port = reader.values[field.key]?.intValue {
                parts.append("\(field.title) \(port)")
            }
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 配置弹窗

struct DevToolsConfigSheet: View {

    @ObservedObject var service: DevToolsService
    let installationID: UUID
    @Environment(\.dismiss) private var dismiss

    @State private var values: [String: DevConfigValue] = [:]
    @State private var rawOverrides: [String: String] = [:]
    @State private var selectedFile: String = ""
    @State private var rawText: String = ""
    @State private var errorText: String?
    @State private var occupants: [String] = []
    @State private var saved = false

    private var installation: DevInstallation? { service.installation(installationID) }

    private var schema: DevConfigSchema {
        guard let installation else { return DevConfigSchema(fields: []) }
        return DevToolSpec.schema(for: installation.kind)
    }

    private var configFiles: [DevConfigFile] {
        guard let installation,
              let plan = try? DevToolsLaunchPlans.plan(for: installation, paths: .default(),
                                                        context: DevSpecContext(sitesRoot: DevToolsPaths.default().sitesDirectory)) else {
            return []
        }
        return plan.configFiles
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(installation.map { L10n.f("配置 · {0}", $0.displayName) } ?? L10n.t("配置"))
                    .font(.headline)
                Spacer()
                Button(L10n.t("关闭")) { dismiss() }
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(schema.fields) { field in
                        fieldEditor(field)
                    }

                    if !schema.fields.contains(where: { field in
                        if case .port = field.type, values[field.key]?.intValue != nil { return true }
                        return false
                    }) {
                        EmptyView()
                    }

                    if !configFiles.isEmpty {
                        Divider()
                        Text(L10n.t("原始配置文件"))
                            .font(.headline)
                        Text(L10n.t("直接编辑生成后的配置文件；保存后优先于上面的结构化配置。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker(L10n.t("配置文件"), selection: $selectedFile) {
                            ForEach(configFiles, id: \.relativePath) { file in
                                Text(file.relativePath).tag(file.relativePath)
                            }
                        }
                        .onChange(of: selectedFile) { _, newValue in
                            loadRawText(for: newValue)
                        }
                        TextEditor(text: $rawText)
                            .font(.system(.caption, design: .monospaced))
                            .frame(minHeight: 150)
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                        HStack {
                            Button(L10n.t("保存为原始覆盖")) {
                                guard !selectedFile.isEmpty else { return }
                                rawOverrides[selectedFile] = rawText
                                save()
                            }
                            Button(L10n.t("恢复模板")) {
                                rawOverrides.removeValue(forKey: selectedFile)
                                loadRawText(for: selectedFile)
                            }
                        }
                    }

                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if saved {
                        Text(L10n.t("已保存。服务若在运行，需要重启后生效。"))
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
                .padding(16)
            }

            Divider()
            HStack {
                Button(L10n.t("恢复默认")) {
                    guard let installation else { return }
                    service.resetConfig(id: installation.id)
                    values = service.resolvedConfig(for: installation)
                    rawOverrides = [:]
                    saved = true
                    errorText = nil
                    loadRawText(for: selectedFile)
                }
                Spacer()
                Button(L10n.t("取消")) { dismiss() }
                Button(L10n.t("保存")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .onAppear {
            guard let installation else { return }
            values = service.resolvedConfig(for: installation)
            rawOverrides = installation.rawOverrides
            selectedFile = configFiles.first?.relativePath ?? ""
            loadRawText(for: selectedFile)
        }
    }

    private func loadRawText(for path: String) {
        guard !path.isEmpty else { rawText = ""; return }
        if let override = rawOverrides[path] {
            rawText = override
        } else if let file = configFiles.first(where: { $0.relativePath == path }) {
            rawText = file.content
        }
    }

    private func save() {
        guard let installation else { return }
        do {
            try service.updateConfig(id: installation.id, values: values, rawOverrides: rawOverrides)
            errorText = nil
            saved = true
        } catch {
            errorText = error.localizedDescription
            saved = false
        }
    }

    @ViewBuilder
    private func fieldEditor(_ field: DevConfigField) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            switch field.type {
            case .toggle:
                Toggle(field.title, isOn: Binding(
                    get: { values[field.key]?.boolValue ?? false },
                    set: { values[field.key] = .bool($0) }))

            case .select(let options):
                Picker(field.title, selection: Binding(
                    get: { values[field.key]?.stringValue ?? options.first?.value ?? "" },
                    set: { values[field.key] = .string($0) })) {
                    ForEach(options, id: \.value) { option in
                        Text(option.title).tag(option.value)
                    }
                }

            case .textArea:
                Text(field.title)
                    .font(.callout)
                TextEditor(text: Binding(
                    get: { values[field.key]?.stringValue ?? "" },
                    set: { values[field.key] = .string($0) }))
                    .font(.system(.caption, design: .monospaced))
                    .frame(minHeight: 80)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))

            default:
                HStack(spacing: 6) {
                    Text(field.title)
                        .font(.callout)
                        .frame(minWidth: 140, alignment: .leading)
                    TextField(field.placeholder ?? "", text: Binding(
                        get: { values[field.key]?.stringValue ?? "" },
                        set: { values[field.key] = .string($0) }))
                        .textFieldStyle(.roundedBorder)
                }
            }
            if let help = field.help, !help.isEmpty {
                Text(help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - 日志弹窗

struct DevToolsLogSheet: View {

    @ObservedObject var service: DevToolsService
    let installation: DevInstallation
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var autoRefresh = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.f("日志 · {0}", installation.displayName))
                    .font(.headline)
                Spacer()
                if let url = service.logFileURL(for: installation.id) {
                    Text(url.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Button(L10n.t("刷新")) { refresh() }
                Button(L10n.t("关闭")) { dismiss() }
            }
            .padding(16)
            Divider()
            ScrollView {
                Text(text.isEmpty ? L10n.t("暂无日志") : text)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
        }
        .onAppear { refresh() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if autoRefresh { refresh() }
            }
        }
    }

    private func refresh() {
        text = service.readLog(for: installation.id)
    }
}

// MARK: - 网站

struct DevToolsSitesView: View {

    @ObservedObject var service: DevToolsService
    @State private var editing: DevSite?
    @State private var showNew = false
    @State private var errorText: String?

    init(service: DevToolsService = .shared) { self.service = service }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("网站"))
                            .font(.title2.bold())
                        Text(L10n.t("为本地目录绑定域名，由 Nginx / Caddy / Apache 提供服务，自动写入 hosts 并可选 HTTPS。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        showNew = true
                    } label: {
                        Label(L10n.t("新建站点"), systemImage: "plus")
                    }
                }

                if let warning = service.hostsWarning {
                    Text(warning)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let errorText {
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                if service.sites.isEmpty {
                    devCard {
                        Text(L10n.t("还没有站点。点「新建站点」为本地目录绑定一个域名。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                ForEach(service.sites) { site in
                    siteRow(site)
                }
            }
            .padding(24)
        }
        .sheet(isPresented: $showNew) {
            DevSiteEditorSheet(service: service, existing: nil)
                .frame(minWidth: 520, minHeight: 420)
        }
        .sheet(item: $editing) { site in
            DevSiteEditorSheet(service: service, existing: site)
                .frame(minWidth: 520, minHeight: 420)
        }
    }

    @ViewBuilder
    private func siteRow(_ site: DevSite) -> some View {
        let serverName = service.installation(site.serverInstallationID)?.displayName ?? L10n.t("未指定服务器")
        devCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(site.name)
                        .font(.headline)
                    if site.httpsEnabled {
                        Text("HTTPS")
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.blue.opacity(0.15)))
                    }
                    Spacer()
                    Button(L10n.t("打开")) {
                        let scheme = site.httpsEnabled ? "https" : "http"
                        if let url = URL(string: "\(scheme)://\(site.domain)") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button(L10n.t("编辑")) { editing = site }
                    Button(L10n.t("删除")) {
                        Task { await service.deleteSite(site.id) }
                    }
                }
                Text(site.domain)
                    .font(.callout.monospaced())
                Text("\(site.documentRoot) · \(serverName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

struct DevSiteEditorSheet: View {

    @ObservedObject var service: DevToolsService
    let existing: DevSite?
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var domain = ""
    @State private var documentRoot = ""
    @State private var serverID: UUID?
    @State private var phpID: UUID?
    @State private var httpsEnabled = false
    @State private var errorText: String?
    @State private var saving = false

    private var servers: [DevInstallation] {
        service.installations.filter { $0.kind == .nginx || $0.kind == .caddy || $0.kind == .apache }
    }
    private var phps: [DevInstallation] {
        service.installations.filter { $0.kind == .php }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(existing == nil ? L10n.t("新建站点") : L10n.t("编辑站点"))
                    .font(.headline)
                Spacer()
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    labeledField(L10n.t("名称"), text: $name, placeholder: L10n.t("例如 我的博客"))
                    labeledField(L10n.t("域名"), text: $domain, placeholder: "myapp.test")
                    HStack(spacing: 6) {
                        Text(L10n.t("站点目录"))
                            .frame(minWidth: 80, alignment: .leading)
                        TextField(L10n.t("例如 ~/Sites/myapp"), text: $documentRoot)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.t("选择…")) { chooseDirectory() }
                    }
                    HStack(spacing: 6) {
                        Text(L10n.t("Web 服务器"))
                            .frame(minWidth: 80, alignment: .leading)
                        Picker("", selection: $serverID) {
                            Text(L10n.t("请选择")).tag(Optional<UUID>.none)
                            ForEach(servers) { server in
                                Text(server.displayName).tag(Optional(server.id))
                            }
                        }
                        .labelsHidden()
                    }
                    HStack(spacing: 6) {
                        Text("PHP")
                            .frame(minWidth: 80, alignment: .leading)
                        Picker("", selection: $phpID) {
                            Text(L10n.t("不使用")).tag(Optional<UUID>.none)
                            ForEach(phps) { php in
                                Text(php.displayName).tag(Optional(php.id))
                            }
                        }
                        .labelsHidden()
                    }
                    Toggle(L10n.t("启用 HTTPS（自动签发并信任本地证书）"), isOn: $httpsEnabled)

                    if servers.isEmpty {
                        Text(L10n.t("需要先安装 Nginx、Caddy 或 Apache 才能创建站点。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let errorText {
                        Text(errorText)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }

            Divider()
            HStack {
                Spacer()
                Button(L10n.t("取消")) { dismiss() }
                Button(L10n.t("保存")) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || serverID == nil)
            }
            .padding(16)
        }
        .onAppear {
            if let existing {
                name = existing.name
                domain = existing.domain
                documentRoot = existing.documentRoot
                serverID = existing.serverInstallationID
                phpID = existing.phpInstallationID
                httpsEnabled = existing.httpsEnabled
            } else if serverID == nil {
                serverID = servers.first?.id
            }
        }
    }

    private func labeledField(_ title: String, text: Binding<String>, placeholder: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .frame(minWidth: 80, alignment: .leading)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            documentRoot = url.path
        }
    }

    private func save() {
        guard let serverID else { return }
        saving = true
        errorText = nil
        Task {
            do {
                if var site = existing {
                    site.name = name
                    site.domain = domain
                    site.documentRoot = documentRoot
                    site.serverInstallationID = serverID
                    site.phpInstallationID = phpID
                    site.httpsEnabled = httpsEnabled
                    try await service.updateSite(site)
                } else {
                    _ = try await service.addSite(name: name,
                                                   domain: domain,
                                                   documentRoot: documentRoot,
                                                   serverInstallationID: serverID,
                                                   phpInstallationID: phpID,
                                                   httpsEnabled: httpsEnabled)
                }
                saving = false
                dismiss()
            } catch {
                errorText = error.localizedDescription
                saving = false
            }
        }
    }
}

// MARK: - 设置弹窗

struct DevToolsSettingsSheet: View {

    @ObservedObject var service: DevToolsService
    @Environment(\.dismiss) private var dismiss
    @State private var customProxy: String = ""
    @State private var applied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.t("开发者工具设置"))
                    .font(.headline)
                Spacer()
                Button(L10n.t("关闭")) { dismiss() }
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("下载线路"))
                            .font(.headline)
                        Picker("", selection: Binding(
                            get: { service.settings.downloadPolicy },
                            set: { value in service.updateSettings { $0.downloadPolicy = value } })) {
                            ForEach(DevDownloadPolicy.allCases, id: \.self) { policy in
                                Text(policy.title).tag(policy)
                            }
                        }
                        .labelsHidden()
                        Text(L10n.t("自动模式会对官方源、国内镜像与 GitHub 加速线路测速后选最快的；失败自动换线。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text(L10n.t("自定义 GitHub 加速前缀"))
                            .font(.headline)
                        HStack {
                            TextField("https://gh-proxy.com/", text: $customProxy)
                                .textFieldStyle(.roundedBorder)
                            Button(L10n.t("保存")) {
                                service.updateSettings { $0.customGitHubProxyPrefix = customProxy.trimmingCharacters(in: .whitespaces) }
                                applied = true
                            }
                        }
                        Text(L10n.t("形如 https://example.com/ 的前缀，会拼在 GitHub 下载地址前面。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    Toggle(L10n.t("一键把 bin 目录写入 ~/.zshrc"), isOn: Binding(
                        get: { service.settings.zshBlockEnabled },
                        set: { value in service.updateSettings { $0.zshBlockEnabled = value } }))
                    Text(L10n.t("在 ~/.zshrc 里用 # >>> DeepSleep DevTools >>> 注释圈出一块托管区域，随时可以取消。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle(L10n.t("有服务运行时，退出前先确认"), isOn: Binding(
                        get: { service.settings.confirmQuitWithServices },
                        set: { value in service.updateSettings { $0.confirmQuitWithServices = value } }))

                    Toggle(L10n.t("使用特权助手转发 80/443 端口"), isOn: Binding(
                        get: { service.settings.helperPortForwardEnabled },
                        set: { value in service.updateSettings { $0.helperPortForwardEnabled = value } }))
                    Text(L10n.t("Web 服务器以普通用户运行在高端口，助手下发给它监听 80/443 并原样转发。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("数据目录"))
                            .font(.headline)
                        Text(DevToolsPaths.default().root.path)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                        Text(L10n.t("目录布局：packages/ 安装的软件包，data/ 数据，config/ 配置，logs/ 日志，bin/ 命令软链接。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(L10n.t("在访达中显示")) {
                            NSWorkspace.shared.open(DevToolsPaths.default().root)
                        }
                    }

                    if applied {
                        Text(L10n.t("已保存"))
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                }
                .padding(16)
            }
        }
        .frame(minWidth: 520, minHeight: 460)
        .onAppear {
            customProxy = service.settings.customGitHubProxyPrefix
        }
    }
}
