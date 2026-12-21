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
                        Text(L10n.t("下载、安装并管理本地开发用的 Web 服务器、内网穿透、编程语言、邮件、DNS 与数据库工具，不依赖 Homebrew。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        PageRouter.shared.request(.devDiagnostics)
                    } label: {
                        Label(L10n.t("诊断与修复"), systemImage: "stethoscope")
                    }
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
                    noticeRow(error, systemImage: "xmark.octagon",
                              conflict: service.lastPortConflict)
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

    private func noticeRow(_ text: String,
                           systemImage: String,
                           conflict: DevPortConflict? = nil) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .foregroundStyle(.orange)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let conflict {
                DevPortConflictActionButton(conflict: conflict, service: service)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.orange.opacity(0.08)))
    }
}

// MARK: - 软件包

struct DevToolsPackagesView: View {

    @ObservedObject var service: DevToolsService
    @State private var query = ""
    @State private var selectedCategory: DevToolCategory?
    @State private var expanded: Set<DevToolKind> = []
    @State private var routeChoice: DownloadRouteChoice?
    @State private var buildLogChoice: BuildLogChoice?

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
                || $0.category.rawValue.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("软件包"))
                        .font(.title2.bold())
                    Text(L10n.t("每个版本可选择预编译包、国内镜像或源码编译；点安装后会先展示推荐线路与其他可选线路，由你决定用哪一条。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        categoryChip(title: L10n.t("全部"), symbol: "square.grid.2x2",
                                     count: DevToolKind.allCases.count,
                                     isSelected: selectedCategory == nil) {
                            selectedCategory = nil
                        }
                        ForEach(DevToolCategory.displayOrder) { category in
                            categoryChip(title: category.title, symbol: category.symbol,
                                         count: DevToolKind.allCases.filter { $0.category == category }.count,
                                         isSelected: selectedCategory == category) {
                                selectedCategory = (selectedCategory == category) ? nil : category
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                HStack(spacing: 8) {
                    TextField(L10n.t("搜索工具"), text: $query)
                        .textFieldStyle(.roundedBorder)
                    Button {
                        Task { await service.refreshCatalog() }
                    } label: {
                        if service.refreshingCatalog {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Label(L10n.t("刷新版本目录"), systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(service.refreshingCatalog)
                    .help(L10n.t("从 GitHub、官方网站与下载页重新发现每个工具的最新版本"))
                }
                if let summary = service.catalogRefreshSummary {
                    Text(summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if catalog.entries.isEmpty {
                    Text(L10n.t("内置软件目录缺失，无法安装软件包。"))
                        .foregroundStyle(.red)
                } else if kinds.isEmpty {
                    Text(L10n.t("没有匹配的软件包。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }

                ForEach(kinds) { kind in
                    packageCard(kind)
                }
            }
            .padding(24)
        }
        .sheet(item: $routeChoice) { choice in
            DownloadRouteSheet(service: service, kind: choice.kind, version: choice.version, method: choice.method) { url in
                Task { @MainActor in
                    _ = service.startInstall(kind: choice.kind, version: choice.version,
                                             method: choice.method, preferredRouteURL: url)
                }
            }
        }
        .sheet(item: $buildLogChoice) { choice in
            DevToolsLogSheet(
                title: choice.title,
                fileURL: choice.url,
                service: service)
                .frame(minWidth: 680, minHeight: 480)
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
                        HStack(spacing: 6) {
                            Text(kind.category.title)
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                .foregroundStyle(.secondary)
                            Text(kind.summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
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
                    let buildLogURL = service.buildLogFileURL(kind: kind, version: release.version)
                    let hasBuildLog = FileManager.default.fileExists(atPath: buildLogURL.path)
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
                                ForEach(catalog.availableMethods(kind: kind, version: release.version)) { method in
                                    Button(method.title) {
                                        beginInstall(kind: kind, version: release.version, method: method)
                                    }
                                    .help(method.detail)
                                    .disabled(isInstalling)
                                }
                            }
                        }
                        if catalog.availableMethods(kind: kind, version: release.version).contains(.sourceBuild) {
                            sourceRequirementsSummary(kind)
                        }
                        if let progress = service.installProgress[key] {
                            VStack(alignment: .leading, spacing: 4) {
                                if let fraction = progress.fraction {
                                    ProgressView(value: min(max(fraction, 0), 1))
                                } else {
                                    ProgressView()
                                        .progressViewStyle(.linear)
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
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(devPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }

    private func beginInstall(kind: DevToolKind, version: String, method: DevInstallMethod) {
        if method == .pythonVenv {
            Task { @MainActor in
                _ = service.startInstall(kind: kind, version: version, method: method)
            }
        } else {
            routeChoice = DownloadRouteChoice(kind: kind, version: version, method: method)
        }
    }

    private func categoryChip(title: String, symbol: String, count: Int,
                              isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption)
                Text(title)
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            }
            .font(.callout.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(isSelected ? Color.accentColor.opacity(0.16) : devPanelBackground))
            .overlay(Capsule().strokeBorder(isSelected ? Color.accentColor.opacity(0.45)
                                                       : Color.primary.opacity(0.08)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)，\(count)")
    }

    @ViewBuilder
    private func sourceRequirementsSummary(_ kind: DevToolKind) -> some View {
        let requirements = DevToolsSourceBuilder.sourceRequirements(for: kind)
        if !requirements.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.t("源码编译要求"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ForEach(requirements) { requirement in
                    Text("• \(requirementsLine(requirement))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
        }
    }

    private func requirementsLine(_ requirement: DevSourceRequirement) -> String {
        if requirement.automatic {
            return "\(requirement.title)：\(L10n.t("自动下载并编译"))"
        }
        return "\(requirement.title)：\(L10n.t("需要自行安装"))"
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
    let onConfirm: (URL?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var routes: [DevRouteCandidate] = []
    @State private var selectedURL: URL?
    @State private var loading = true
    @State private var toolchainAvailable: Bool?

    var body: some View {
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
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(routes.indices, id: \.self) { index in
                            routeRow(routes[index], index: index)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }

            if method == .sourceBuild {
                sourceRequirementsSection
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("开始安装")) {
                    if let selectedURL { onConfirm(selectedURL) }
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(loading || selectedURL == nil)
            }
        }
        .padding(20)
        .frame(minWidth: 580, maxWidth: 680)
        .task { await loadRoutes() }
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
        let requirements = DevToolsSourceBuilder.sourceRequirements(for: kind)
        return VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text(L10n.t("源码编译要求"))
                .font(.callout.weight(.medium))
            ForEach(requirements) { requirement in
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: requirementSymbol(requirement))
                        .foregroundStyle(requirementColor(requirement))
                        .font(.caption)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(requirement.title)
                            .font(.caption)
                        Text(requirementDetail(requirement))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if toolchainAvailable == false {
                Text(L10n.t("未检测到 Xcode 命令行工具，源码编译无法进行。请先在终端运行 xcode-select --install。"))
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func requirementSymbol(_ requirement: DevSourceRequirement) -> String {
        if requirement.automatic { return "shippingbox" }
        switch toolchainAvailable {
        case .some(true): return "checkmark.circle.fill"
        case .some(false): return "exclamationmark.triangle.fill"
        case .none: return "clock"
        }
    }

    private func requirementColor(_ requirement: DevSourceRequirement) -> Color {
        if requirement.automatic { return .secondary }
        switch toolchainAvailable {
        case .some(true): return .green
        case .some(false): return .orange
        case .none: return .secondary
        }
    }

    private func requirementDetail(_ requirement: DevSourceRequirement) -> String {
        if requirement.automatic { return requirement.detail }
        switch toolchainAvailable {
        case .some(true): return L10n.t("已检测到 Xcode 命令行工具")
        case .some(false): return L10n.t("未检测到 Xcode 命令行工具")
        case .none: return L10n.t("正在检测 Xcode 命令行工具…")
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
                            if isBusy {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.7)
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
                        .disabled(isBusy)
                        Button(L10n.t("重启")) {
                            Task {
                                busy.insert(item.id)
                                await service.restart(item.id)
                                busy.remove(item.id)
                            }
                        }
                        .disabled(isBusy)
                    } else {
                        Button(L10n.t("启动")) {
                            Task {
                                busy.insert(item.id)
                                await service.start(item.id)
                                busy.remove(item.id)
                            }
                        }
                        .disabled(isBusy)
                    }

                    Button(L10n.t("配置")) { configTarget = item }
                    Button(L10n.t("日志")) { logTarget = item }
                }

                if let error = state.lastError {
                    HStack(alignment: .top, spacing: 8) {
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
    @State private var phpModules: [PHPModuleStatus] = []
    @State private var phpModulesLoading = false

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

                    if installation?.kind == .php {
                        Divider()
                        phpModulesSection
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
            if installation.kind == .php {
                Task { await loadPHPModules() }
            }
        }
    }

    private var phpModulesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t("PHP 模块"))
                    .font(.headline)
                Spacer()
                if phpModulesLoading {
                    ProgressView().controlSize(.small)
                }
                Button(L10n.t("刷新")) {
                    Task { await loadPHPModules() }
                }
                .controlSize(.small)
            }
            Text(L10n.t("内置模块由当前 PHP 发行版静态编译，无法在运行时停用；安装目录里带 .so 的动态扩展可以在这里启用或停用，保存后重启 PHP 生效。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if phpModules.isEmpty && !phpModulesLoading {
                Text(L10n.t("没有读取到模块列表。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(phpModules) { module in
                if module.isBuiltIn {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .font(.caption)
                        Text(module.name)
                            .font(.caption)
                        Spacer()
                        Text(L10n.t("内置"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Toggle(isOn: Binding(
                        get: { enabledExtensionNames.contains(module.name) },
                        set: { setExtension(module.name, enabled: $0) })) {
                        Text(module.name)
                            .font(.caption)
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
    }

    private var enabledExtensionNames: Set<String> {
        let raw = values["phpEnabledExtensions"]?.stringValue ?? ""
        return Set(raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
    }

    private func setExtension(_ name: String, enabled: Bool) {
        var names = enabledExtensionNames
        if enabled { names.insert(name) } else { names.remove(name) }
        values["phpEnabledExtensions"] = .string(names.sorted().joined(separator: ","))
    }

    @MainActor
    private func loadPHPModules() async {
        guard let installation, installation.kind == .php else { return }
        phpModulesLoading = true
        let loaded = await service.phpModules(for: installation)
        // 模块启用列表以编辑中的 values 为准，不用磁盘上的旧值覆盖正在改的开关。
        phpModules = loaded.map { module in
            if module.isBuiltIn { return module }
            return PHPModuleStatus(name: module.name, isBuiltIn: false,
                                   isEnabled: enabledExtensionNames.contains(module.name))
        }
        phpModulesLoading = false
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
    let title: String
    let fileURL: URL?
    private let reader: () -> String
    @Environment(\.dismiss) private var dismiss
    @State private var text: String = ""
    @State private var autoRefresh = true

    init(service: DevToolsService, installation: DevInstallation) {
        self.service = service
        self.title = L10n.f("日志 · {0}", installation.displayName)
        self.fileURL = service.logFileURL(for: installation.id)
        let id = installation.id
        self.reader = { service.readLog(for: id) }
    }

    init(title: String, fileURL: URL?, service: DevToolsService) {
        self.service = service
        self.title = title
        self.fileURL = fileURL
        self.reader = {
            guard let fileURL else { return "" }
            return service.readLogFile(at: fileURL)
        }
    }

    private var emptyText: String {
        if let url = fileURL, !FileManager.default.fileExists(atPath: url.path) {
            return L10n.t("日志文件还没有生成")
        }
        return L10n.t("暂无日志")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(title)
                    .font(.headline)
                Spacer()
                if let url = fileURL {
                    Text(url.path)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Toggle(L10n.t("自动刷新"), isOn: $autoRefresh)
                    .toggleStyle(.checkbox)
                    .help(L10n.t("每 2 秒重新读取文件末尾并跟随到最新一行"))
                Button(L10n.t("在控制台打开")) {
                    if let url = fileURL { openInConsole(url) }
                }
                .disabled(fileURL == nil)
                .help(L10n.t("用系统自带的「控制台」应用打开这个日志文件并实时刷新"))
                Button(L10n.t("刷新")) { refresh() }
                Button(L10n.t("关闭")) { dismiss() }
            }
            .padding(16)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(text.isEmpty ? emptyText : text)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                        Color.clear
                            .frame(height: 1)
                            .id("bottom")
                    }
                }
                .onChange(of: text) { _, _ in
                    guard autoRefresh else { return }
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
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
        text = reader()
    }

    /// 用系统「控制台」打开日志文件；文件还没生成时先建一个空文件。
    private func openInConsole(_ url: URL) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: Data())
        }
        let console = URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: console, configuration: configuration) { _, error in
            if error != nil {
                NSWorkspace.shared.open(url.deletingLastPathComponent())
            }
        }
    }
}

// MARK: - 网站

struct DevToolsSitesView: View {

    @ObservedObject var service: DevToolsService
    @State private var editing: DevSite?
    @State private var showNew = false
    @State private var errorText: String?
    @State private var browsingSite: DevSite?

    init(service: DevToolsService = .shared) { self.service = service }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t("网站"))
                            .font(.title2.bold())
                        Text(L10n.t("为本地目录或上游服务绑定域名，自选 Web 服务器、站点类型、端口、HTTPS 证书、CORS 与重写规则，全部可视化配置。"))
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
                        Text(L10n.t("还没有站点。点「新建站点」创建一个静态网站、PHP 网站、反向代理或重定向。"))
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
                .frame(minWidth: 640, minHeight: 640)
        }
        .sheet(item: $editing) { site in
            DevSiteEditorSheet(service: service, existing: site)
                .frame(minWidth: 640, minHeight: 640)
        }
        .sheet(item: $browsingSite) { site in
            DevSiteFileBrowserSheet(site: site)
                .frame(minWidth: 860, minHeight: 580)
        }
    }

    private func siteURL(_ site: DevSite) -> URL? {
        let scheme = site.protocolMode.servesHTTPS ? "https" : "http"
        let port = site.protocolMode.servesHTTPS ? site.httpsPort : site.httpPort
        var text = "\(scheme)://\(site.domain)"
        if let port { text += ":\(port)" }
        return URL(string: text)
    }

    @ViewBuilder
    private func siteRow(_ site: DevSite) -> some View {
        let serverName = service.installation(site.serverInstallationID)?.displayName ?? L10n.t("未指定服务器")
        let phpName = site.phpInstallationID.flatMap { service.installation($0)?.displayName }
        devCard {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(site.name)
                        .font(.headline)
                    tag(site.siteType.title, color: .gray)
                    tag(site.protocolMode.title, color: site.protocolMode.servesHTTPS ? .blue : .green)
                    if site.manualConfig {
                        tag(L10n.t("手动配置"), color: .orange)
                    }
                    Spacer()
                    if site.siteType == .staticSite || site.siteType == .php {
                        Button(L10n.t("文件")) { browsingSite = site }
                            .help(L10n.t("浏览并管理站点目录里的文件和文件夹"))
                    }
                    Button(L10n.t("打开")) {
                        if let url = siteURL(site) { NSWorkspace.shared.open(url) }
                    }
                    Button(L10n.t("编辑")) { editing = site }
                    Button(L10n.t("删除")) {
                        Task { await service.deleteSite(site.id) }
                    }
                }
                Text(site.domain)
                    .font(.callout.monospaced())
                Text(detailLine(site, serverName: serverName, phpName: phpName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
    }

    private func detailLine(_ site: DevSite, serverName: String, phpName: String?) -> String {
        var parts: [String] = [serverName]
        switch site.siteType {
        case .staticSite:
            parts.append(site.documentRoot)
        case .php:
            parts.append(site.documentRoot)
            if let phpName { parts.append(phpName) }
        case .reverseProxy:
            parts.append("→ \(site.upstreamURL ?? "")")
        case .redirect:
            parts.append("→ \(site.redirectTarget ?? "") (\(site.redirectStatus))")
        }
        return parts.joined(separator: " · ")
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
    @State private var protocolMode: DevSiteProtocol = .http
    @State private var siteType: DevSiteType = .staticSite
    @State private var httpPortText = ""
    @State private var httpsPortText = ""
    @State private var certificateMode: DevSiteCertificateMode = .automatic
    @State private var certificateCAID: UUID?
    @State private var certificateID: UUID?
    @State private var upstreamURL = ""
    @State private var redirectTarget = ""
    @State private var redirectStatus = 301
    @State private var rewriteRuleFileID: String?
    @State private var rewriteRules: [DevRewriteRule] = []
    @State private var corsMode: DevCORSMode = .off
    @State private var corsOriginsText = ""
    @State private var corsMethods = DevCORSConfig().methods
    @State private var corsHeaders = DevCORSConfig().headers
    @State private var corsExpose = ""
    @State private var corsCredentials = false
    @State private var corsMaxAgeText = "86400"
    @State private var manualConfig = false
    @State private var rawConfig = ""
    @State private var certificates: [(id: UUID, name: String, commonName: String)] = []
    @State private var authorities: [(id: UUID, title: String)] = []
    @State private var errorText: String?
    @State private var saving = false
    @State private var didLoad = false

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
                VStack(alignment: .leading, spacing: 16) {
                    basicSection
                    protocolSection
                    if protocolMode.servesHTTPS {
                        certificateSection
                    }
                    corsSection
                    rewriteSection
                    manualSection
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
        .onAppear(perform: load)
    }

    // MARK: 表单分区

    private var basicSection: some View {
        GroupBox(L10n.t("基本信息")) {
            VStack(alignment: .leading, spacing: 10) {
                row(L10n.t("名称")) {
                    TextField(L10n.t("例如 我的博客"), text: $name)
                        .textFieldStyle(.roundedBorder)
                }
                row(L10n.t("域名")) {
                    TextField("myapp.test", text: $domain)
                        .textFieldStyle(.roundedBorder)
                }
                row(L10n.t("网站类型")) {
                    Picker("", selection: $siteType) {
                        ForEach(DevSiteType.allCases) { type in
                            Text(type.title).tag(type)
                        }
                    }
                    .labelsHidden()
                }
                row(L10n.t("Web 服务器")) {
                    Picker("", selection: $serverID) {
                        Text(L10n.t("请选择")).tag(Optional<UUID>.none)
                        ForEach(servers) { server in
                            Text(server.displayName).tag(Optional(server.id))
                        }
                    }
                    .labelsHidden()
                }
                if servers.isEmpty {
                    Text(L10n.t("需要先安装 Nginx、Caddy 或 Apache 才能创建站点。"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                switch siteType {
                case .staticSite, .php:
                    row(L10n.t("站点目录")) {
                        TextField(L10n.t("例如 ~/Sites/myapp"), text: $documentRoot)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.t("选择…")) { chooseDirectory() }
                    }
                case .reverseProxy:
                    row(L10n.t("目标地址")) {
                        TextField("http://127.0.0.1:3000", text: $upstreamURL)
                            .textFieldStyle(.roundedBorder)
                    }
                case .redirect:
                    row(L10n.t("目标地址")) {
                        TextField("https://example.com/new", text: $redirectTarget)
                            .textFieldStyle(.roundedBorder)
                    }
                    row(L10n.t("状态码")) {
                        Picker("", selection: $redirectStatus) {
                            Text("301").tag(301)
                            Text("302").tag(302)
                        }
                        .labelsHidden()
                        .frame(width: 100)
                    }
                }
                if siteType == .php {
                    row(L10n.t("PHP 版本")) {
                        Picker("", selection: $phpID) {
                            Text(phps.isEmpty ? L10n.t("请先安装 PHP") : L10n.t("请选择")).tag(Optional<UUID>.none)
                            ForEach(phps) { php in
                                Text(php.displayName).tag(Optional(php.id))
                            }
                        }
                        .labelsHidden()
                    }
                }
            }
            .padding(6)
        }
    }

    private var protocolSection: some View {
        GroupBox(L10n.t("协议与端口")) {
            VStack(alignment: .leading, spacing: 10) {
                Picker("", selection: $protocolMode) {
                    ForEach(DevSiteProtocol.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                row(L10n.t("HTTP 端口")) {
                    TextField(serverDefaultPortText(https: false), text: $httpPortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                    Text(L10n.t("留空则用 Web 服务器的默认端口"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                row(L10n.t("HTTPS 端口")) {
                    TextField(serverDefaultPortText(https: true), text: $httpsPortText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                    Text(L10n.t("留空则用 Web 服务器的默认端口"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private var certificateSection: some View {
        GroupBox(L10n.t("HTTPS 证书")) {
            VStack(alignment: .leading, spacing: 10) {
                Picker(L10n.t("证书来源"), selection: $certificateMode) {
                    ForEach(DevSiteCertificateMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                if certificateMode == .custom {
                    if certificates.isEmpty {
                        Text(L10n.t("证书中心里还没有可用的 TLS 证书，请先到「工具 → 证书中心」签发一张。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Picker(L10n.t("选择证书"), selection: $certificateID) {
                        Text(L10n.t("请选择")).tag(Optional<UUID>.none)
                        ForEach(certificates, id: \.id) { cert in
                            Text("\(cert.name)（\(cert.commonName)）").tag(Optional(cert.id))
                        }
                    }
                } else {
                    if !authorities.isEmpty {
                        Picker(L10n.t("签发 CA"), selection: $certificateCAID) {
                            Text(L10n.t("自动选择可用 CA")).tag(Optional<UUID>.none)
                            ForEach(authorities, id: \.id) { authority in
                                Text(authority.title).tag(Optional(authority.id))
                            }
                        }
                    }
                    Text(L10n.t("保存时自动为这个域名签发一张 TLS 证书（通过证书中心），可使用上面指定的 CA；可在证书中心查看与导出。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
        }
    }

    private var corsSection: some View {
        GroupBox(L10n.t("跨域限制（CORS）")) {
            VStack(alignment: .leading, spacing: 10) {
                row(L10n.t("模式")) {
                    Picker("", selection: $corsMode) {
                        ForEach(DevCORSMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .labelsHidden()
                }
                if corsMode == .list {
                    Text(L10n.t("允许的来源（每行一个，可写 https://example.com 或裸域名 example.com）"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $corsOriginsText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 60)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                }
                if corsMode != .off {
                    row(L10n.t("允许的方法")) {
                        TextField("GET, POST, ...", text: $corsMethods)
                            .textFieldStyle(.roundedBorder)
                    }
                    row(L10n.t("允许的请求头")) {
                        TextField("*", text: $corsHeaders)
                            .textFieldStyle(.roundedBorder)
                    }
                    row(L10n.t("暴露的响应头")) {
                        TextField(L10n.t("可选"), text: $corsExpose)
                            .textFieldStyle(.roundedBorder)
                    }
                    row(L10n.t("允许携带凭据")) {
                        Toggle("", isOn: $corsCredentials)
                            .labelsHidden()
                    }
                    row(L10n.t("预检缓存（秒）")) {
                        TextField("86400", text: $corsMaxAgeText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 120)
                    }
                }
            }
            .padding(6)
        }
    }

    private var rewriteSection: some View {
        GroupBox(L10n.t("重写规则（Rewrite）")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker(L10n.t("重写规则文件"), selection: $rewriteRuleFileID) {
                    Text(L10n.t("不使用重写规则文件")).tag(Optional<String>.none)
                    ForEach(DevRewriteRuleFiles.builtIn) { file in
                        Text(file.title).tag(Optional(file.id))
                    }
                }
                if let fileID = rewriteRuleFileID,
                   let file = DevRewriteRuleFiles.builtIn.first(where: { $0.id == fileID }) {
                    Text(file.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(L10n.f("规则文件包含 {0} 条规则，保存时会自动写入站点配置。", file.rules.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !rewriteRules.isEmpty {
                    Text(L10n.f("此站点保留了旧版的 {0} 条自定义规则；选择规则文件会替换这些规则。", rewriteRules.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(L10n.t("选择一个规则文件（如默认 PHP、WordPress、Discuz!），规则由文件提供，不需要逐条编辑。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(6)
            .onChange(of: rewriteRuleFileID) { _, newValue in
                if let newValue,
                   let file = DevRewriteRuleFiles.builtIn.first(where: { $0.id == newValue }) {
                    rewriteRules = file.makeRules()
                } else {
                    rewriteRules = []
                }
            }
        }
    }

    private var manualSection: some View {
        GroupBox(L10n.t("配置模式")) {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(L10n.t("手动配置模式（直接编辑该站点的原始配置文件）"), isOn: $manualConfig)
                if manualConfig {
                    HStack {
                        Button(L10n.t("从可视化配置生成")) {
                            if let generated = generatePreview() {
                                rawConfig = generated
                            }
                        }
                        Text(L10n.t("开启后上面所有可视化选项只作为参考，实际写入下面这份配置。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    TextEditor(text: $rawConfig)
                        .font(.system(.caption, design: .monospaced))
                        .frame(minHeight: 200)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                }
            }
            .padding(6)
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .frame(minWidth: 96, alignment: .leading)
            content()
        }
    }

    private func serverDefaultPortText(https: Bool) -> String {
        guard let serverID, let server = service.installation(serverID) else {
            return https ? "443" : "80"
        }
        let reader = DevConfigReader(service.resolvedConfig(for: server))
        return String(https ? reader.int("httpsPort", 443) : reader.int("httpPort", 80))
    }

    // MARK: 数据

    private func load() {
        guard !didLoad else { return }
        didLoad = true
        certificates = service.selectableCertificates()
        authorities = service.selectableAuthorities()
        if let existing {
            name = existing.name
            domain = existing.domain
            documentRoot = existing.documentRoot
            serverID = existing.serverInstallationID
            phpID = existing.phpInstallationID
            protocolMode = existing.protocolMode
            siteType = existing.siteType
            httpPortText = existing.httpPort.map(String.init) ?? ""
            httpsPortText = existing.httpsPort.map(String.init) ?? ""
            certificateMode = existing.certificateMode
            certificateCAID = existing.certificateCAID
            certificateID = existing.certificateID
            upstreamURL = existing.upstreamURL ?? ""
            redirectTarget = existing.redirectTarget ?? ""
            redirectStatus = existing.redirectStatus
            rewriteRuleFileID = existing.rewriteRuleFileID
            rewriteRules = existing.rewriteRules
            corsMode = existing.cors.mode
            corsOriginsText = existing.cors.origins.joined(separator: "\n")
            corsMethods = existing.cors.methods
            corsHeaders = existing.cors.headers
            corsExpose = existing.cors.exposeHeaders
            corsCredentials = existing.cors.credentials
            corsMaxAgeText = String(existing.cors.maxAge)
            manualConfig = existing.manualConfig
            rawConfig = existing.rawConfig ?? ""
        } else {
            serverID = servers.first?.id
            phpID = phps.first?.id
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

    private func parsePort(_ text: String) -> Int?? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .some(nil) }
        guard let value = Int(trimmed), (1...65535).contains(value) else { return nil }
        return .some(value)
    }

    private func buildDraft(id: UUID) -> DevSite? {
        guard let serverID else { return nil }
        guard let httpPort = parsePort(httpPortText), let httpsPort = parsePort(httpsPortText) else {
            errorText = L10n.t("端口必须是 1–65535 之间的数字")
            return nil
        }
        guard let maxAge = Int(corsMaxAgeText.trimmingCharacters(in: .whitespaces)) else {
            errorText = L10n.t("预检缓存秒数必须是整数")
            return nil
        }
        let origins = corsOriginsText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cors = DevCORSConfig(mode: corsMode,
                                 origins: origins,
                                 methods: corsMethods,
                                 headers: corsHeaders,
                                 exposeHeaders: corsExpose,
                                 credentials: corsCredentials,
                                 maxAge: maxAge)
        return DevSite(id: id,
                       name: name,
                       domain: domain,
                       documentRoot: documentRoot,
                       serverInstallationID: serverID,
                       phpInstallationID: phpID,
                       protocolMode: protocolMode,
                       siteType: siteType,
                       httpPort: httpPort,
                       httpsPort: httpsPort,
                       certificateMode: certificateMode,
                       certificateCAID: certificateCAID,
                       certificateID: certificateID,
                       upstreamURL: upstreamURL.isEmpty ? nil : upstreamURL,
                       redirectTarget: redirectTarget.isEmpty ? nil : redirectTarget,
                       redirectStatus: redirectStatus,
                       rewriteRuleFileID: rewriteRuleFileID,
                       rewriteRules: rewriteRules,
                       cors: cors,
                       manualConfig: manualConfig,
                       rawConfig: manualConfig ? rawConfig : nil,
                       extraConfig: existing?.extraConfig,
                       createdAt: existing?.createdAt ?? Date())
    }

    private func generatePreview() -> String? {
        guard var draft = buildDraft(id: existing?.id ?? UUID()) else { return nil }
        draft.manualConfig = false
        guard let serverID, let server = service.installation(serverID) else { return nil }
        let reader = DevConfigReader(service.resolvedConfig(for: server))
        let defaultHTTP = reader.int("httpPort", 80)
        let defaultHTTPS = reader.int("httpsPort", 443)
        let configDir = DevToolsPaths.default().configDirectory(kind: server.kind, version: server.version)
        var context = DevSpecContext(sites: [draft], sitesRoot: DevToolsPaths.default().sitesDirectory)
        let certDir = configDir.appendingPathComponent("certs", isDirectory: true)
        context.siteCertificates[draft.id] = DevSiteCertificateFiles(
            certificatePath: certDir.appendingPathComponent("\(draft.id.uuidString).crt").path,
            privateKeyPath: certDir.appendingPathComponent("\(draft.id.uuidString).key").path)
        context.phpEndpointBySite[draft.id] = "127.0.0.1:9000"
        context.phpFPMEndpoint = "127.0.0.1:9000"
        let installDir = DevToolsPaths.default().installationDirectory(for: server)
        do {
            return try DevToolsLaunchPlans.renderSiteFile(for: draft, serverKind: server.kind,
                                                          defaultHTTPPort: defaultHTTP,
                                                          defaultHTTPSPort: defaultHTTPS,
                                                          context: context,
                                                          installDir: installDir,
                                                          logDir: DevToolsPaths.default().logsDirectory(kind: server.kind, version: server.version))
        } catch {
            errorText = error.localizedDescription
            return nil
        }
    }

    private func save() {
        guard let draft = buildDraft(id: existing?.id ?? UUID()) else { return }
        guard let serverID else { return }
        _ = serverID
        errorText = nil
        saving = true
        Task {
            do {
                if existing != nil {
                    try await service.updateSite(draft)
                } else {
                    _ = try await service.addSite(draft)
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

// MARK: - 数据库管理

struct DevToolsDatabaseView: View {

    @ObservedObject var service: DevToolsService
    @State private var portText = ""
    @State private var savedPort = false
    @State private var revealedPasswords: [UUID: String] = [:]
    @State private var busyDatabaseIDs: Set<UUID> = []
    @State private var databaseErrors: [UUID: String] = [:]
    @State private var passwordChangeTarget: DevToolsService.DevDatabaseEndpoint?
    @State private var mysqlUsersTarget: DevToolsService.DevDatabaseEndpoint?

    init(service: DevToolsService = .shared) { self.service = service }

    private var adminerRunning: Bool {
        service.adminerState.status == .running
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.t("数据库管理"))
                        .font(.title2.bold())
                    Text(L10n.t("用 Adminer 在浏览器里管理本地数据库；Adminer 由 Deep Sleep 用已安装的 PHP 运行时在 127.0.0.1 上启动。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                adminerCard
                databasesSection
            }
            .padding(24)
        }
        .onAppear { portText = String(service.settings.adminerPort) }
        .sheet(item: $passwordChangeTarget) { db in
            DevDatabasePasswordSheet(service: service, db: db)
        }
        .sheet(item: $mysqlUsersTarget) { db in
            DevDatabaseUsersSheet(service: service, db: db)
        }
    }

    private var adminerCard: some View {
        devCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "cylinder.split.1x2")
                        .frame(width: 24)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Adminer")
                            .font(.headline)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(devStatusColor(service.adminerState.status))
                                .frame(width: 8, height: 8)
                            Text(adminerRunning ? L10n.t("运行中") : L10n.t("已停止"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let version = service.adminerVersion {
                                Text("v\(version)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(L10n.t("未安装"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if adminerRunning, let pid = service.adminerState.pid {
                                Text("PID \(pid)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer()
                    if service.adminerInstalling {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button(service.adminerVersion == nil ? L10n.t("安装 Adminer") : L10n.t("重新下载")) {
                            Task { await service.installAdminer() }
                        }
                    }
                    if adminerRunning {
                        Button(L10n.t("停止")) { Task { await service.stopAdminer() } }
                    } else {
                        Button(L10n.t("启动")) { Task { await service.startAdminer() } }
                    }
                    Button(L10n.t("打开 Adminer")) {
                        NSWorkspace.shared.open(service.adminerHomeURL())
                    }
                    .disabled(!adminerRunning)
                }

                if service.adminerPHPExecutable() == nil {
                    Text(L10n.t("需要先安装 PHP 运行时（软件包页）才能启动 Adminer。"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                HStack(spacing: 8) {
                    Text(L10n.t("监听端口"))
                        .font(.callout)
                    TextField("8090", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 100)
                    Button(L10n.t("保存端口")) {
                        if let port = Int(portText.trimmingCharacters(in: .whitespaces)), (1...65535).contains(port) {
                            service.updateSettings { $0.adminerPort = port }
                            savedPort = true
                        } else {
                            service.lastError = L10n.t("端口必须是 1–65535 之间的数字")
                        }
                    }
                    if savedPort {
                        Text(L10n.t("已保存，重启 Adminer 后生效"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let error = service.adminerError ?? service.adminerState.lastError {
                    HStack(alignment: .top, spacing: 8) {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                        if let conflict = service.adminerState.portConflict {
                            DevPortConflictActionButton(conflict: conflict, service: service)
                        }
                    }
                }
            }
        }
    }

    private var databasesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("正在运行的数据库"))
                .font(.headline)
            let databases = service.runningDatabases()
            if databases.isEmpty {
                devCard {
                    Text(L10n.t("还没有运行中的数据库。到「软件包」安装 MySQL 或 PostgreSQL 并启动后，可以在这里一键登录管理。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(databases) { db in
                    databaseCard(db)
                }
            }
        }
    }

    private func databaseCard(_ db: DevToolsService.DevDatabaseEndpoint) -> some View {
        let busy = busyDatabaseIDs.contains(db.id)
        let revealed = revealedPasswords[db.id]
        return devCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: db.kind.symbol)
                        .frame(width: 22)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(db.displayName)
                            .font(.headline)
                        Text("\(db.host):\(db.port) · \(db.username) · \(db.passwordIsEmpty ? L10n.t("空密码") : L10n.t("密码已设置"))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(revealed == nil ? L10n.t("查看密码") : L10n.t("隐藏密码")) {
                        if revealed != nil {
                            revealedPasswords[db.id] = nil
                        } else {
                            revealPassword(for: db)
                        }
                    }
                    .disabled(busy)
                    Button(L10n.t("修改密码")) {
                        passwordChangeTarget = db
                    }
                    .disabled(busy)
                    if db.kind == .mysql {
                        Button(L10n.t("用户与权限")) {
                            mysqlUsersTarget = db
                        }
                        .disabled(busy)
                    }
                    Button(L10n.t("在 Adminer 中登录")) {
                        Task {
                            if !adminerRunning { await service.startAdminer() }
                            NSWorkspace.shared.open(service.adminerLoginURL(for: db))
                        }
                    }
                    .disabled(busy)
                }

                if let revealed {
                    HStack(spacing: 8) {
                        Text(revealed.isEmpty ? L10n.t("当前为空密码") : "\(L10n.t("当前密码"))：\(revealed)")
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                        if !revealed.isEmpty {
                            Button(L10n.t("复制")) {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(revealed, forType: .string)
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
                }

                if let error = databaseErrors[db.id] {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func revealPassword(for db: DevToolsService.DevDatabaseEndpoint) {
        guard !busyDatabaseIDs.contains(db.id) else { return }
        busyDatabaseIDs.insert(db.id)
        databaseErrors[db.id] = nil
        Task { @MainActor in
            defer { busyDatabaseIDs.remove(db.id) }
            do {
                revealedPasswords[db.id] = try await service.revealDatabasePassword(for: db.id)
            } catch {
                databaseErrors[db.id] = error.localizedDescription
            }
        }
    }
}

struct DevDatabasePasswordSheet: View {

    @ObservedObject var service: DevToolsService
    let db: DevToolsService.DevDatabaseEndpoint
    @Environment(\.dismiss) private var dismiss

    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @State private var isSaving = false
    @State private var succeeded = false

    private var accountName: String { db.kind == .mysql ? "root" : "postgres" }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L10n.t("修改数据库密码"))
                .font(.title3.bold())
            Text(L10n.f("将修改 {0} 的 {1} 密码。修改前需要指纹验证；密码只保存在 macOS 钥匙串，不会写入配置文件。",
                        db.displayName, accountName))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            SecureField(L10n.t("新密码"), text: $newPassword)
                .textFieldStyle(.roundedBorder)
            SecureField(L10n.t("确认新密码"), text: $confirmPassword)
                .textFieldStyle(.roundedBorder)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if succeeded {
                Label(L10n.t("密码已修改"), systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.green)
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { dismiss() }
                    .disabled(isSaving)
                Button(isSaving ? L10n.t("正在更新…") : L10n.t("修改密码")) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSaving || newPassword.isEmpty || confirmPassword.isEmpty || succeeded)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func submit() {
        guard newPassword == confirmPassword else {
            errorMessage = L10n.t("两次输入的密码不一致")
            return
        }
        guard !newPassword.isEmpty else {
            errorMessage = L10n.t("新密码不能为空")
            return
        }
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        Task { @MainActor in
            do {
                try await service.changeDatabasePassword(for: db.id, newPassword: newPassword)
                succeeded = true
                isSaving = false
                try? await Task.sleep(nanoseconds: 700_000_000)
                dismiss()
            } catch {
                isSaving = false
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct DevDatabaseUsersSheet: View {

    @ObservedObject var service: DevToolsService
    let db: DevToolsService.DevDatabaseEndpoint
    @Environment(\.dismiss) private var dismiss

    @State private var users: [DevMySQLUser] = []
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var errorMessage: String?
    @State private var newUser = ""
    @State private var newHost = "%"
    @State private var newPassword = ""
    @State private var newDatabase = ""
    @State private var newPrivileges: Set<DevMySQLPrivilege> = [.select]
    @State private var editingUserID: String?
    @State private var editDatabase = ""
    @State private var editPrivileges: Set<DevMySQLPrivilege> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.t("MySQL 用户与权限"))
                        .font(.title3.bold())
                    Text(L10n.t("打开列表、创建用户、修改权限和删除用户前都会要求指纹验证。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isWorking { ProgressView().controlSize(.small) }
                Button(L10n.t("关闭")) { dismiss() }
            }

            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    createUserCard

                    Divider()

                    Text(L10n.t("已有用户"))
                        .font(.headline)
                    if isLoading {
                        ProgressView(L10n.t("正在读取用户…"))
                            .controlSize(.small)
                    } else if users.isEmpty {
                        Text(L10n.t("还没有可管理的 MySQL 用户。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(users) { user in
                            userCard(user)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
        .padding(20)
        .frame(width: 780, height: 600)
        .task { await reloadUsers() }
    }

    private var createUserCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("新建用户"))
                .font(.headline)
            HStack(spacing: 8) {
                TextField(L10n.t("用户名"), text: $newUser)
                    .textFieldStyle(.roundedBorder)
                TextField(L10n.t("主机（% 表示任意主机）"), text: $newHost)
                    .textFieldStyle(.roundedBorder)
                SecureField(L10n.t("密码"), text: $newPassword)
                    .textFieldStyle(.roundedBorder)
            }
            TextField(L10n.t("数据库（留空表示所有数据库）"), text: $newDatabase)
                .textFieldStyle(.roundedBorder)
            Text(L10n.t("权限"))
                .font(.caption)
                .foregroundStyle(.secondary)
            privilegeGrid($newPrivileges)
            HStack {
                Spacer()
                Button(L10n.t("创建用户")) { createUser() }
                    .disabled(isWorking || newUser.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || newHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              || newPassword.isEmpty)
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
    }

    private func userCard(_ user: DevMySQLUser) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(user.accountText)
                        .font(.callout.monospaced())
                    if user.grants.isEmpty {
                        Text(L10n.t("（没有授权信息）"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text(user.grants)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                Button(editingUserID == user.id ? L10n.t("收起") : L10n.t("管理权限")) {
                    if editingUserID == user.id {
                        editingUserID = nil
                    } else {
                        editingUserID = user.id
                        editDatabase = ""
                        editPrivileges = []
                    }
                }
                .disabled(isWorking)
                Button(L10n.t("删除用户"), role: .destructive) {
                    deleteUser(user)
                }
                .disabled(isWorking)
            }

            if editingUserID == user.id {
                Divider()
                Text(L10n.t("保存时会先撤销该用户现有全部权限，再按下面设置的数据库范围和权限重新授予。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextField(L10n.t("数据库（留空表示所有数据库）"), text: $editDatabase)
                    .textFieldStyle(.roundedBorder)
                privilegeGrid($editPrivileges)
                HStack {
                    Spacer()
                    Button(L10n.t("保存权限")) { updatePrivileges(user) }
                        .disabled(isWorking)
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.06)))
    }

    private func privilegeGrid(_ selection: Binding<Set<DevMySQLPrivilege>>) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), spacing: 8, alignment: .leading)],
                  alignment: .leading, spacing: 6) {
            ForEach(DevMySQLPrivilege.allCases) { privilege in
                Toggle(privilege.rawValue, isOn: Binding(
                    get: { selection.wrappedValue.contains(privilege) },
                    set: { enabled in
                        var values = selection.wrappedValue
                        if enabled { values.insert(privilege) } else { values.remove(privilege) }
                        selection.wrappedValue = values
                    }))
                    .toggleStyle(.checkbox)
                    .font(.caption.monospaced())
            }
        }
    }

    @MainActor
    private func reloadUsers() async {
        isLoading = true
        errorMessage = nil
        do {
            users = try await service.mysqlUsers(for: db.id)
            isLoading = false
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    private func createUser() {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        let user = newUser
        let host = newHost
        let password = newPassword
        let database = newDatabase
        let privileges = newPrivileges
        Task { @MainActor in
            defer { isWorking = false }
            do {
                users = try await service.createMySQLUser(for: db.id, user: user, host: host,
                                                          password: password, database: database,
                                                          privileges: privileges)
                newUser = ""
                newPassword = ""
                newDatabase = ""
                newPrivileges = [.select]
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func updatePrivileges(_ user: DevMySQLUser) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        let database = editDatabase
        let privileges = editPrivileges
        Task { @MainActor in
            defer { isWorking = false }
            do {
                users = try await service.updateMySQLUserPrivileges(for: db.id, user: user.user,
                                                                    host: user.host, database: database,
                                                                    privileges: privileges)
                editingUserID = nil
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteUser(_ user: DevMySQLUser) {
        guard !isWorking else { return }
        isWorking = true
        errorMessage = nil
        Task { @MainActor in
            defer { isWorking = false }
            do {
                users = try await service.deleteMySQLUser(for: db.id, user: user.user, host: user.host)
                if editingUserID == user.id { editingUserID = nil }
            } catch {
                errorMessage = error.localizedDescription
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
