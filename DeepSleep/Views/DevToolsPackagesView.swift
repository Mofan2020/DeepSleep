//
//  DevToolsPackagesView.swift
//  Deep Sleep
//
//  软件包页（ServBay 风格三栏布局的 SwiftUI 版本）：
//  左侧按分类列出工具与状态点，右侧展示选中工具的状态、已安装版本（启停 / 配置 /
//  日志 / 卸载）与全部可安装版本（选择线路下载）。
//
//  交互上的几个约定：
//    - 左侧列表只读轻量状态（已安装列表 + 运行中的 id 集合），不触发任何 IO；
//    - 右侧详情把「服务控制」和「安装版本」放到同一个面板，避免在服务和软件包两页之间来回切；
//    - 有更新时在状态胶囊旁边标出目标版本，但不自动升级：改数据库大版本这类事要用户自己点。
//

import SwiftUI

private let pkgPanelBackground = Color(nsColor: .controlBackgroundColor).opacity(0.55)

private func pkgCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(pkgPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
}

private func pkgStatusText(_ status: DevServiceStatus) -> String {
    switch status {
    case .stopped:  return L10n.t("已停止")
    case .starting: return L10n.t("启动中")
    case .running:  return L10n.t("运行中")
    case .stopping: return L10n.t("停止中")
    }
}

private func pkgStatusColor(_ status: DevServiceStatus) -> Color {
    switch status {
    case .running:             return .green
    case .starting, .stopping: return .orange
    case .stopped:             return .secondary
    }
}

struct DevToolsPackagesView: View {

    @ObservedObject var service: DevToolsService
    @State private var query = ""
    @State private var selectedCategory: DevToolCategory?
    @State private var selectedKind: DevToolKind?
    @State private var routeChoice: DownloadRouteChoice?
    @State private var buildLogChoice: BuildLogChoice?
    @State private var configTarget: DevInstallation?
    @State private var logTarget: DevInstallation?
    @State private var busy: Set<UUID> = []
    @State private var showSettings = false
    @State private var sourceToolchainAvailable: Bool?
    /// 点击垃圾桶后等待确认的安装实例；非 nil 时弹确认框。
    @State private var pendingUninstall: DevInstallation?

    init(service: DevToolsService = .shared) { self.service = service }

    struct BuildLogChoice: Identifiable {
        let id = UUID()
        let title: String
        let url: URL
    }

    private var catalog: DevToolsCatalog { service.catalog }

    private var kinds: [DevToolKind] {
        let all = DevToolKind.allCases
        let inCategory = selectedCategory.map { category in
            all.filter { $0.category == category }
        } ?? all
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return inCategory }
        return inCategory.filter {
            $0.displayName.localizedCaseInsensitiveContains(trimmed)
                || $0.summary.localizedCaseInsensitiveContains(trimmed)
                || $0.rawValue.localizedCaseInsensitiveContains(trimmed)
                || $0.category.title.localizedCaseInsensitiveContains(trimmed)
        }
    }

    private var groupedKinds: [(category: DevToolCategory, kinds: [DevToolKind])] {
        DevToolCategory.displayOrder.compactMap { category in
            let list = kinds.filter { $0.category == category }
            return list.isEmpty ? nil : (category, list)
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            listColumn
                .frame(width: 264)
            Divider()
            detailColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            if selectedKind == nil {
                selectedKind = service.installedInstallations(of: .node).isEmpty ? (kinds.first ?? .node) : .node
            }
            sourceToolchainAvailable = DevToolsSourceBuilder.toolchainInstalled()
            Task { await service.refreshCatalogIfStale() }
        }
        .sheet(isPresented: $showSettings) {
            DevToolsSettingsSheet(service: service)
        }
        .sheet(item: $routeChoice) { choice in
            DownloadRouteSheet(service: service, kind: choice.kind, version: choice.version, method: choice.method) { url, extensions, arguments in
                Task { @MainActor in
                    _ = service.startInstall(kind: choice.kind, version: choice.version,
                                             method: choice.method, preferredRouteURL: url,
                                             phpExtensions: choice.kind == .php && choice.method == .sourceBuild ? extensions : nil,
                                             sourceArguments: choice.method == .sourceBuild ? arguments : nil)
                }
            }
        }
        .confirmationDialog(L10n.t("卸载软件包"),
                            isPresented: Binding(
                                get: { pendingUninstall != nil },
                                set: { if !$0 { pendingUninstall = nil } }
                            ),
                            titleVisibility: .visible,
                            presenting: pendingUninstall) { item in
            Button(L10n.t("卸载"), role: .destructive) {
                pendingUninstall = nil
                Task { await service.uninstall(item.id) }
            }
            Button(L10n.t("取消"), role: .cancel) {
                pendingUninstall = nil
            }
        } message: { item in
            Text(L10n.f("将删除 {0} {1} 的安装目录与配置，其他版本不受影响。",
                        item.kind.displayName, item.version))
        }
        .sheet(item: $buildLogChoice) { choice in
            DevToolsLogSheet(
                title: choice.title,
                fileURL: choice.url,
                service: service)
                .frame(minWidth: 680, minHeight: 480)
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

    // MARK: - 左栏

    private var listColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.t("软件包"))
                        .font(.title3.bold())
                    Spacer()
                    Button {
                        showSettings = true
                    } label: {
                        Label(L10n.t("设置"), systemImage: "gearshape")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.t("开发者工具设置（下载线路、PATH 托管、数据目录）"))
                }
                Text(L10n.t("点左侧工具查看状态、配置与可用版本。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                TextField(L10n.t("搜索工具"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        categoryChip(L10n.t("全部"), isSelected: selectedCategory == nil) {
                            selectedCategory = nil
                        }
                        ForEach(DevToolCategory.displayOrder) { category in
                            categoryChip(category.title, isSelected: selectedCategory == category) {
                                selectedCategory = (selectedCategory == category) ? nil : category
                            }
                        }
                    }
                }

                Button {
                    Task { await service.refreshCatalog() }
                } label: {
                    if service.refreshingCatalog {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(L10n.t("刷新版本目录"), systemImage: "arrow.clockwise")
                    }
                }
                .controlSize(.small)
                .disabled(service.refreshingCatalog)
                .help(L10n.t("从 GitHub、官方网站与下载页重新发现每个工具的最新版本"))

                if let summary = service.catalogRefreshSummary {
                    Text(summary)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if catalog.entries.isEmpty {
                    Text(L10n.t("内置软件目录缺失，无法安装软件包。"))
                        .font(.caption)
                        .foregroundStyle(.red)
                } else if kinds.isEmpty {
                    Text(L10n.t("没有匹配的软件包。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(groupedKinds, id: \.category) { group in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Image(systemName: group.category.symbol)
                                .font(.caption2)
                            Text(group.category.title)
                                .font(.caption.weight(.semibold))
                            Text("\(group.kinds.count)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)

                        ForEach(group.kinds) { kind in
                            toolRow(kind)
                        }
                    }
                }
            }
            .padding(14)
        }
    }

    private func categoryChip(_ title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.16) : pkgPanelBackground))
                .overlay(Capsule().strokeBorder(isSelected ? Color.accentColor.opacity(0.45)
                                                           : Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
    }

    private func toolRow(_ kind: DevToolKind) -> some View {
        let installed = service.installedInstallations(of: kind)
        let isSelected = selectedKind == kind
        let running = installed.contains { service.isRunning($0.id) }
        let updatable = latestAvailableVersion(for: kind, installed: installed) != nil

        return Button {
            selectedKind = kind
        } label: {
            HStack(spacing: 8) {
                Image(systemName: kind.symbol)
                    .font(.system(size: 13))
                    .frame(width: 20)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(kind.displayName)
                        .font(.callout.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    Text(toolSubtitle(installed: installed, running: running, updatable: updatable))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Circle()
                    .fill(dotColor(installed: installed, running: running, updatable: updatable))
                    .frame(width: 7, height: 7)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func toolSubtitle(installed: [DevInstallation], running: Bool, updatable: Bool) -> String {
        if running { return L10n.t("运行中") }
        if let latest = installed.map(\.version).sorted(by: { (SemanticVersion.compare($0, $1) ?? 0) > 0 }).first {
            if updatable { return L10n.f("已安装 {0} · 有更新", latest) }
            return L10n.f("已安装 {0}", latest)
        }
        return L10n.t("未安装")
    }

    private func dotColor(installed: [DevInstallation], running: Bool, updatable: Bool) -> Color {
        if running { return .green }
        if !installed.isEmpty { return updatable ? .orange : .secondary }
        return .secondary.opacity(0.35)
    }

    // MARK: - 右栏

    @ViewBuilder
    private var detailColumn: some View {
        if let kind = selectedKind {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    detailHeader(kind)
                    installedSection(kind)
                    versionsSection(kind)
                    footerNote(kind)
                }
                .padding(20)
            }
        } else {
            EmptyStateView(
                title: L10n.t("选择一个软件包"),
                message: L10n.t("在左侧列表里选一个工具，这里会显示它的状态、配置与可用版本。"),
                systemImage: "shippingbox"
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func detailHeader(_ kind: DevToolKind) -> some View {
        let installed = service.installedInstallations(of: kind)
        let running = installed.filter { service.isRunning($0.id) }
        let updatable = latestAvailableVersion(for: kind, installed: installed)
        let stateText: String
        let stateColor: Color
        if !running.isEmpty {
            stateText = L10n.t("运行中")
            stateColor = .green
        } else if !installed.isEmpty {
            stateText = kind.hasService ? L10n.t("已停止") : L10n.t("已安装")
            stateColor = .secondary
        } else {
            stateText = L10n.t("未安装")
            stateColor = .secondary
        }

        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 26))
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.accentColor.opacity(0.12)))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(kind.displayName)
                        .font(.title2.bold())
                    Text(kind.category.title)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                        .foregroundStyle(.secondary)
                    StatusPill(text: stateText, isActive: stateColor == .green, color: stateColor)
                    if let updatable {
                        StatusPill(text: L10n.f("可更新到 {0}", updatable), isActive: true, color: .orange)
                    }
                }
                Text(kind.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if let url = URL(string: kind.homepage) {
                    Link(kind.homepage, destination: url)
                        .font(.caption)
                }
            }
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func installedSection(_ kind: DevToolKind) -> some View {
        let installed = service.installedInstallations(of: kind)
        if installed.isEmpty {
            pkgCard {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox")
                        .foregroundStyle(.secondary)
                    Text(L10n.t("还没有安装。在下方的可用版本里选一个安装方式开始下载。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("已安装"))
                    .font(.headline)
                ForEach(installed) { item in
                    installedRow(item)
                }
            }
        }
    }

    private func installedRow(_ item: DevInstallation) -> some View {
        let state = service.state(for: item.id)
        let isBusy = busy.contains(item.id) || state.status == .starting || state.status == .stopping
        return pkgCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Text("v\(item.version)")
                        .font(.callout.monospacedDigit().weight(.medium))
                    if let size = item.sizeBytes {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(item.method.title)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if item.kind.hasService {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(pkgStatusColor(state.status))
                                .frame(width: 7, height: 7)
                            Text(pkgStatusText(state.status))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if isBusy {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    }
                    Spacer()
                    if item.kind.hasService {
                        serviceButtons(item, state: state, busy: isBusy)
                    }
                    if item.kind == .cloudflared {
                        rowIconButton("network", help: L10n.t("内网穿透")) {
                            PageRouter.shared.request(.devTunnel)
                        }
                    } else {
                        rowIconButton("gearshape", help: L10n.t("配置")) { configTarget = item }
                    }
                    if item.kind.hasService {
                        rowIconButton("doc.text", help: L10n.t("日志")) { logTarget = item }
                    }
                    rowIconButton("trash",
                                  help: state.status == .running ? L10n.t("请先停止服务再卸载") : L10n.t("删除这个版本的安装目录"),
                                  disabled: state.status == .running) {
                        pendingUninstall = item
                    }
                }
                if let error = state.lastError {
                    HStack(alignment: .top, spacing: 6) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if let conflict = state.portConflict {
                            DevPortConflictActionButton(conflict: conflict, service: service)
                        }
                    }
                }
                let reader = DevConfigReader(service.resolvedConfig(for: item))
                let portsText = item.kind.pkgSchemaSummaryPorts(reader)
                if !portsText.isEmpty {
                    Text(portsText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// 行尾的小图标按钮：提示（.help）同时作为辅助功能标签。
    private func rowIconButton(_ symbol: String, help: String, disabled: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .controlSize(.small)
        .disabled(disabled)
        .help(help)
        .accessibilityLabel(help)
    }

    @ViewBuilder
    private func serviceButtons(_ item: DevInstallation, state: DevServiceState, busy: Bool) -> some View {
        if state.status == .running {
            rowIconButton("stop.fill", help: L10n.t("停止"), disabled: busy) {
                Task {
                    busySet(item.id, true)
                    await service.stop(item.id)
                    busySet(item.id, false)
                }
            }
            rowIconButton("arrow.clockwise", help: L10n.t("重启"), disabled: busy) {
                Task {
                    busySet(item.id, true)
                    await service.restart(item.id)
                    busySet(item.id, false)
                }
            }
        } else {
            rowIconButton("play.fill", help: L10n.t("启动"), disabled: busy) {
                Task {
                    busySet(item.id, true)
                    await service.start(item.id)
                    busySet(item.id, false)
                }
            }
        }
    }

    private func busySet(_ id: UUID, _ on: Bool) {
        if on { busy.insert(id) } else { busy.remove(id) }
    }

    private func versionsSection(_ kind: DevToolKind) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("可用版本"))
                .font(.headline)
            let releases = catalog.releases(for: kind)
            if releases.isEmpty {
                pkgCard {
                    Text(L10n.t("目录里没有这款工具的版本。点左侧「刷新版本目录」试试。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(releases) { release in
                releaseRow(kind: kind, release: release)
            }
        }
    }

    private func releaseRow(kind: DevToolKind, release: DevToolRelease) -> some View {
        let key = service.installKey(kind, release.version)
        let isInstalled = service.isInstalled(kind: kind, version: release.version)
        let isInstalling = service.installingKeys.contains(key)
        let buildLogURL = service.buildLogFileURL(kind: kind, version: release.version)
        let hasBuildLog = FileManager.default.fileExists(atPath: buildLogURL.path)
        let methods = catalog.availableMethods(kind: kind, version: release.version)

        return pkgCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text("v\(release.version)")
                        .font(.callout.monospacedDigit().weight(.medium))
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
                        Text(service.cancellingKeys.contains(key) ? L10n.t("正在取消…") : L10n.t("安装中…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(L10n.t("取消")) {
                            Task { @MainActor in
                                service.cancelInstall(kind: kind, version: release.version)
                            }
                        }
                        .controlSize(.small)
                        .disabled(service.cancellingKeys.contains(key))
                        .help(L10n.t("停止当前下载或安装，并清理未完成的临时文件"))
                    } else {
                        ForEach(methods) { method in
                            Button {
                                beginInstall(kind: kind, version: release.version, method: method)
                            } label: {
                                Label(method.title, systemImage: "arrow.down.circle")
                            }
                            .controlSize(.small)
                            .help(method.detail)
                            .disabled(isInstalling)
                        }
                    }
                }

                if methods.contains(.sourceBuild) {
                    sourceRequirementsSummary(kind)
                }

                if let progress = service.installProgress[key] {
                    VStack(alignment: .leading, spacing: 4) {
                        if let fraction = progress.fraction {
                            ProgressView(value: min(max(fraction, 0), 1))
                        } else {
                            ProgressView().progressViewStyle(.linear)
                        }
                        Text(service.cancellingKeys.contains(key)
                             ? L10n.t("正在取消…")
                             : "\(progress.stage.title) \(progress.detail)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = service.installErrors[key] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if hasBuildLog {
                            Button(L10n.t("查看构建日志")) {
                                buildLogChoice = BuildLogChoice(
                                    title: L10n.f("构建日志 · {0} {1}", kind.displayName, release.version),
                                    url: buildLogURL)
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sourceRequirementsSummary(_ kind: DevToolKind) -> some View {
        let states = DevToolsSourceBuilder.requirementStates(for: kind,
                                                            toolchainAvailable: sourceToolchainAvailable)
        if !states.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(L10n.t("源码编译依赖"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(states) { state in
                    HStack(alignment: .top, spacing: 4) {
                        Image(systemName: requirementIcon(state.kind))
                            .font(.caption2)
                            .foregroundStyle(requirementColor(state.kind))
                        Text("\(state.requirement.title)：\(state.label) · \(state.detail)")
                            .font(.caption2)
                            .foregroundStyle(state.kind == .missing ? Color.orange : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if states.contains(where: { $0.kind == .missing }) {
                    Text(L10n.t("还有未安装的依赖，补齐后才能进行源码编译。"))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func requirementIcon(_ kind: DevToolsSourceBuilder.RequirementStateKind) -> String {
        switch kind {
        case .automatic: return "shippingbox"
        case .satisfied: return "checkmark.circle.fill"
        case .missing: return "xmark.octagon.fill"
        case .checking: return "clock"
        }
    }

    private func requirementColor(_ kind: DevToolsSourceBuilder.RequirementStateKind) -> Color {
        switch kind {
        case .automatic: return .secondary
        case .satisfied: return .green
        case .missing: return .orange
        case .checking: return .secondary
        }
    }

    private func footerNote(_ kind: DevToolKind) -> some View {
        pkgCard {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("命令行与路径"))
                    .font(.caption.weight(.semibold))
                Text(L10n.t("安装后在「设置 → 命令行」里把 bin 目录加进 PATH，或在 zsh 托管区块启用后重启终端即可直接使用命令。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if kind.hasService {
                    Text(L10n.t("启停、端口和日志也可以在「服务」页管理；两处操作的是同一个安装实例。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - 行为

    private func beginInstall(kind: DevToolKind, version: String, method: DevInstallMethod) {
        if method == .pythonVenv {
            Task { @MainActor in
                _ = service.startInstall(kind: kind, version: version, method: method)
            }
        } else {
            routeChoice = DownloadRouteChoice(kind: kind, version: version, method: method)
        }
    }

    /// 已安装版本之上还有没有更新版本（按语义版本比较，取目录里的最新版）。
    private func latestAvailableVersion(for kind: DevToolKind, installed: [DevInstallation]) -> String? {
        guard let newestInstalled = installed
            .map(\.version)
            .max(by: { (SemanticVersion.compare($0, $1) ?? 0) < 0 }) else { return nil }
        let newestCatalog = catalog.releases(for: kind)
            .map(\.version)
            .max(by: { (SemanticVersion.compare($0, $1) ?? 0) < 0 })
        guard let newestCatalog,
              let order = SemanticVersion.compare(newestInstalled, newestCatalog), order < 0 else {
            return nil
        }
        return newestCatalog
    }
}

private extension DevToolKind {
    func pkgSchemaSummaryPorts(_ reader: DevConfigReader) -> String {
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

/// 点安装后弹出的线路选择弹窗的上下文。
struct DownloadRouteChoice: Identifiable {
    let id = UUID()
    let kind: DevToolKind
    let version: String
    let method: DevInstallMethod
}

struct DownloadRouteSheet: View {

    @ObservedObject var service: DevToolsService
    let kind: DevToolKind
    let version: String
    let method: DevInstallMethod
    let onConfirm: (URL?, [DevPHPExtension], String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var routes: [DevRouteCandidate] = []
    @State private var selectedURL: URL?
    @State private var loading = true
    @State private var toolchainAvailable: Bool?
    @State private var selectedExtensions: Set<DevPHPExtension> = Set(DevPHPExtension.defaultSelection)
    @State private var sourceArguments: String = ""

    private var orderedExtensions: [DevPHPExtension] {
        DevPHPExtension.allCases.filter { selectedExtensions.contains($0) }
    }

    var body: some View {
        VStack(spacing: 0) {
            // 内容可能很长（依赖列表、25 个 PHP 扩展、自定义参数），统一放进 ScrollView，
            // 底部按钮固定在窗口下方，避免长内容被裁掉又无法滚动。
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.f("选择下载线路 · {0} {1}", kind.displayName, version))
                            .font(.headline)
                        Text(L10n.t("推荐线路按当前网络实测速度排序。你也可以改选其他线路；所选线路失败时会自动切换到下一条。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if loading {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L10n.t("正在测试各线路速度…"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else if routes.isEmpty {
                        Text(L10n.t("没有可用的下载线路。"))
                            .font(.callout)
                            .foregroundStyle(.red)
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(routes.indices, id: \.self) { index in
                                routeRow(routes[index], index: index)
                            }
                        }
                    }

                    if method == .sourceBuild {
                        sourceRequirementsSection
                        phpExtensionsSection
                        customArgumentsSection
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                Spacer()
                Button(L10n.t("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("开始安装")) {
                    if let selectedURL { onConfirm(selectedURL, orderedExtensions, sourceArguments) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(loading || selectedURL == nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 580, idealWidth: 680, maxWidth: 760, minHeight: 420, maxHeight: 680)
        .task { await loadRoutes() }
    }

    private var customArgumentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(L10n.t("自定义编译参数"))
                .font(.callout.weight(.medium))
            Text(kind == .php
                 ? L10n.t("用空格分隔；不带 -- 的名称会作为扩展名自动加上 --enable-，其余参数原样追加到 configure。例如：soap calendar --with-foo=/path")
                 : L10n.t("用空格分隔，参数会追加到 configure 或构建命令。支持单双引号包裹带空格的值。"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField(L10n.t("可选，例如：soap calendar --with-foo=/path"), text: $sourceArguments)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
        }
    }

    private func routeRow(_ candidate: DevRouteCandidate, index: Int) -> some View {
        let isSelected = selectedURL == candidate.url
        return Button {
            selectedURL = candidate.url
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(candidate.channel.title)
                            .font(.callout.weight(.medium))
                        if index == 0, !loading {
                            Text(L10n.t("推荐"))
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.green.opacity(0.18)))
                        }
                        if candidate.label != candidate.channel.title {
                            Text(candidate.label)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(candidate.url.absoluteString)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.12) : Color.primary.opacity(0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var sourceRequirementsSection: some View {
        let states = DevToolsSourceBuilder.requirementStates(for: kind,
                                                            toolchainAvailable: toolchainAvailable,
                                                            phpExtensions: kind == .php ? orderedExtensions : nil)
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(L10n.t("源码编译依赖"))
                .font(.callout.weight(.medium))
            ForEach(states) { state in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: requirementSymbol(state.kind))
                        .foregroundStyle(requirementColor(state.kind))
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(state.requirement.title)：\(state.label)")
                            .font(.caption)
                        Text(state.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if states.contains(where: { $0.kind == .missing }) {
                Text(L10n.t("未安装的依赖补齐后才能开始源码编译。请先在终端运行 xcode-select --install。"))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var phpExtensionsSection: some View {
        if kind == .php && method == .sourceBuild {
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.t("PHP 扩展"))
                    .font(.callout.weight(.medium))
                Text(L10n.t("选择要编译进 PHP 的扩展；需要第三方库的扩展会自动下载并编译依赖。列表之外的扩展可以在下方「自定义编译参数」里直接填写名称。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 8, alignment: .leading)],
                              alignment: .leading, spacing: 6) {
                        ForEach(DevPHPExtension.allCases) { ext in
                            Toggle(isOn: Binding(
                                get: { selectedExtensions.contains(ext) },
                                set: { on in
                                    if on { selectedExtensions.insert(ext) } else { selectedExtensions.remove(ext) }
                                }
                            )) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ext.title)
                                        .font(.caption.weight(.medium))
                                    Text(ext.detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                    .padding(.vertical, 2)
                }

            }
        }
    }

    private func requirementSymbol(_ kind: DevToolsSourceBuilder.RequirementStateKind) -> String {
        switch kind {
        case .automatic: return "shippingbox"
        case .satisfied: return "checkmark.circle.fill"
        case .missing: return "exclamationmark.triangle.fill"
        case .checking: return "clock"
        }
    }

    private func requirementColor(_ kind: DevToolsSourceBuilder.RequirementStateKind) -> Color {
        switch kind {
        case .automatic: return .secondary
        case .satisfied: return .green
        case .missing: return .orange
        case .checking: return .secondary
        }
    }

    @MainActor
    private func loadRoutes() async {
        if method == .sourceBuild {
            let result = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/xcode-select"),
                                                         arguments: ["-p"], timeout: 5)
            toolchainAvailable = result.succeeded
        }
        let ordered = await service.rankedDownloadRoutes(kind: kind, version: version, method: method)
        routes = ordered
        selectedURL = ordered.first?.url
        loading = false
    }
}
