//
//  DevDeployView.swift
//  Deep Sleep
//
//  部署：网页应用卡片目录 + 详情面板（查看说明、决定是否部署、部署后继续配置），
//  以及 Hexo 博客的接入、生成、预览与 Git 推送。
//
//  卡片上的状态来自 DevDeployService.deployedApps，不复制站点模型：
//  每次部署产出的仍是一个普通 DevSite，可在「网站」页继续修改 HTTPS、重写规则等。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct DevDeployView: View {

    @ObservedObject private var deploy = DevDeployService.shared
    @ObservedObject private var dev = DevToolsService.shared

    @State private var selectedApp: DeployAppDescriptor?
    @State private var selectedCategory: DeployCategory?
    @State private var query = ""

    private var filteredApps: [DeployAppDescriptor] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return DeployCatalog.apps.filter { app in
            if let selectedCategory, app.category != selectedCategory { return false }
            guard !trimmed.isEmpty else { return true }
            return app.name.localizedCaseInsensitiveContains(trimmed)
                || app.tagline.localizedCaseInsensitiveContains(trimmed)
                || app.description.localizedCaseInsensitiveContains(trimmed)
                || app.category.title.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.lg) {
                header
                prerequisiteSummary
                filterBar
                if filteredApps.isEmpty {
                    SectionCard(title: L10n.t("没有匹配的部署项"), symbol: "magnifyingglass") {
                        Text(L10n.t("换一个关键词，或者点上面的「全部」查看所有可部署的网页应用。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 250), spacing: DS.Space.md)],
                              spacing: DS.Space.md) {
                        ForEach(filteredApps) { app in
                            DeployAppCard(app: app,
                                          records: deploy.records(for: app.id),
                                          requirementsOK: requirementStatus.ok(for: app.requirements),
                                          missingRequirements: requirementStatus.missing(app.requirements)) {
                                selectedApp = app
                            }
                        }
                    }
                }
            }
            .pageLayout()
        }
        .onAppear { deploy.refreshHexoSites() }
        .sheet(item: $selectedApp) { app in
            DeployAppDetailSheet(app: app)
                .frame(minWidth: 760, minHeight: 640)
        }
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            Image(systemName: "arrow.down.app")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(L10n.t("一键部署"))
                    .font(.title2.bold())
                Text(L10n.t("点卡片查看说明与部署选项：WordPress、Typecho、DokuWiki、phpMyAdmin 等常见网页应用，以及 Hexo 静态博客。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if deploy.busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(deploy.statusMessage ?? L10n.t("正在执行…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var requirementStatus: DeployRequirementStatus {
        DeployRequirementStatus(
            hasWebServer: [DevToolKind.nginx, .caddy, .apache].contains { !dev.installedInstallations(of: $0).isEmpty },
            hasPHP: !dev.installedInstallations(of: .php).isEmpty,
            hasMySQL: !dev.installedInstallations(of: .mysql).isEmpty,
            hasNode: !dev.installedInstallations(of: .node).isEmpty,
            hasGit: !dev.installedInstallations(of: .git).isEmpty
                || FileManager.default.isExecutableFile(atPath: "/usr/bin/git"))
    }

    private var prerequisiteSummary: some View {
        let status = requirementStatus
        return HStack(spacing: DS.Space.sm) {
            requirementPill(L10n.t("Web 服务器"), ok: status.hasWebServer)
            requirementPill("PHP", ok: status.hasPHP)
            requirementPill("MySQL", ok: status.hasMySQL)
            requirementPill("Node.js（Hexo 用）", ok: status.hasNode)
            requirementPill("Git（Hexo 用）", ok: status.hasGit)
            Spacer(minLength: 0)
        }
    }

    private func requirementPill(_ title: String, ok: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
            Text(title)
        }
        .font(.caption)
        .foregroundStyle(ok ? .green : .orange)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill((ok ? Color.green : Color.orange).opacity(0.12)))
    }

    private var filterBar: some View {
        HStack(spacing: DS.Space.sm) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    categoryChip(L10n.t("全部"), selected: selectedCategory == nil) { selectedCategory = nil }
                    ForEach(DeployCategory.allCases) { category in
                        categoryChip(category.title, selected: selectedCategory == category) {
                            selectedCategory = selectedCategory == category ? nil : category
                        }
                    }
                }
            }
            Spacer(minLength: DS.Space.sm)
            TextField(L10n.t("搜索应用"), text: $query)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(width: 190)
        }
    }

    private func categoryChip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06)))
                .foregroundStyle(selected ? Color.accentColor : .secondary)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 依赖状态

struct DeployRequirementStatus {
    let hasWebServer: Bool
    let hasPHP: Bool
    let hasMySQL: Bool
    let hasNode: Bool
    let hasGit: Bool

    func ok(_ requirement: DeployRequirement) -> Bool {
        switch requirement {
        case .webServer: return hasWebServer
        case .php:       return hasPHP
        case .mysql:     return hasMySQL
        case .node:      return hasNode
        case .git:       return hasGit
        }
    }

    func ok(for requirements: [DeployRequirement]) -> Bool {
        requirements.allSatisfy { ok($0) }
    }

    func missing(_ requirements: [DeployRequirement]) -> [DeployRequirement] {
        requirements.filter { !ok($0) }
    }
}

// MARK: - 卡片

private struct DeployAppCard: View {

    let app: DeployAppDescriptor
    let records: [DeployedAppRecord]
    let requirementsOK: Bool
    let missingRequirements: [DeployRequirement]
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: app.symbol)
                        .font(.system(size: 19, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 38, height: 38)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.opacity(0.12)))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.name)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text(app.category.title)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !records.isEmpty {
                        StatusPill(text: L10n.f("已部署 {0}", records.count), isActive: true, color: .green)
                    }
                }

                Text(app.tagline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 5) {
                    ForEach(app.requirements, id: \.rawValue) { requirement in
                        requirementChip(requirement, ok: !missingRequirements.contains(requirement))
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 4) {
                    if !requirementsOK {
                        Text(L10n.t("缺少依赖，可先查看详情"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    } else if let latest = records.first {
                        Text(latest.domain)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(L10n.t("查看详情并部署"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(hovering ? 0.82 : 0.58)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hovering ? Color.accentColor.opacity(0.45) : Color.primary.opacity(0.08), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private func requirementChip(_ requirement: DeployRequirement, ok: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
            Text(requirement.title)
        }
        .font(.caption2)
        .foregroundStyle(ok ? Color.secondary : Color.orange)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color.primary.opacity(0.05)))
    }
}

// MARK: - 详情面板

private struct DeployAppDetailSheet: View {

    let app: DeployAppDescriptor
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var deploy = DevDeployService.shared
    @ObservedObject private var dev = DevToolsService.shared

    @State private var siteName = ""
    @State private var domain = ""
    @State private var formInitialized = false
    @State private var showDeployForm = true
    @State private var errorText: String?
    @State private var hexoError: String?
    @State private var newHexoName = ""
    @State private var lastActionMessage: String?

    private var records: [DeployedAppRecord] { deploy.records(for: app.id) }

    private var requirementStatus: DeployRequirementStatus {
        DeployRequirementStatus(
            hasWebServer: [DevToolKind.nginx, .caddy, .apache].contains { !dev.installedInstallations(of: $0).isEmpty },
            hasPHP: !dev.installedInstallations(of: .php).isEmpty,
            hasMySQL: !dev.installedInstallations(of: .mysql).isEmpty,
            hasNode: !dev.installedInstallations(of: .node).isEmpty,
            hasGit: !dev.installedInstallations(of: .git).isEmpty
                || FileManager.default.isExecutableFile(atPath: "/usr/bin/git"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    overviewCard
                    requirementsCard
                    if app.installKind == .hexo {
                        hexoSection
                    } else {
                        deployFormCard
                        if !records.isEmpty {
                            recordsSection
                        }
                    }
                    if let error = errorText ?? hexoError ?? deploy.lastError {
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "xmark.octagon")
                                .foregroundStyle(.red)
                            Text(error)
                                .font(.callout)
                                .foregroundStyle(.red)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
                    }
                    if let message = lastActionMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(20)
            }
        }
        .onAppear { initializeForm() }
        .onChange(of: deploy.busy) { _, busy in
            if !busy { lastActionMessage = deploy.statusMessage }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            Image(systemName: app.symbol)
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 42, height: 42)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name)
                    .font(.title3.bold())
                Text(app.tagline)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button(L10n.t("关闭")) { dismiss() }
                .keyboardShortcut(.cancelAction)
        }
        .padding(20)
    }

    private var overviewCard: some View {
        SectionCard(title: L10n.t("说明"), symbol: "info.circle") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Text(app.description)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Text(app.category.title)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                    if app.needsDatabase {
                        Text(L10n.t("会自动建好 MySQL 数据库与账号"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if app.requiresMySQL {
                        Text(L10n.t("使用本机已安装的 MySQL"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var requirementsCard: some View {
        let status = requirementStatus
        let missing = status.missing(app.requirements)
        return SectionCard(title: L10n.t("运行环境"), symbol: "checklist") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.md) {
                    ForEach(app.requirements, id: \.rawValue) { requirement in
                        let ok = status.ok(requirement)
                        HStack(spacing: 4) {
                            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .foregroundStyle(ok ? .green : .orange)
                            Text(requirement.title)
                                .font(.callout)
                        }
                    }
                    Spacer(minLength: 0)
                }
                if !missing.isEmpty {
                    HStack(spacing: DS.Space.sm) {
                        Text(L10n.f("还缺少：{0}。可以先去「软件包」安装。", missing.map(\.title).joined(separator: "、")))
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button(L10n.t("打开软件包")) {
                            dismiss()
                            DispatchQueue.main.async { PageRouter.shared.request(.devPackages) }
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var deployFormCard: some View {
        SectionCard(title: records.isEmpty ? L10n.t("部署设置") : L10n.t("再部署一个"),
                    symbol: "square.and.arrow.down") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if !records.isEmpty && !showDeployForm {
                    Button {
                        showDeployForm = true
                        initializeForm(force: true)
                    } label: {
                        Label(L10n.t("再部署一个站点"), systemImage: "plus.circle")
                    }
                    .controlSize(.small)
                } else {
                    HStack(spacing: DS.Space.sm) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t("站点名称"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField(L10n.t("站点名称"), text: $siteName)
                                .textFieldStyle(.roundedBorder)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(L10n.t("域名"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField(L10n.t("例如 wordpress.test"), text: $domain)
                                .textFieldStyle(.roundedBorder)
                        }
                    }
                    HStack(spacing: DS.Space.sm) {
                        Button {
                            deployCurrentApp()
                        } label: {
                            if deploy.busy {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text(deploy.statusMessage ?? L10n.t("正在部署…"))
                                }
                            } else {
                                Label(L10n.t("开始部署"), systemImage: "arrow.down.circle")
                            }
                        }
                        .disabled(deploy.busy || domain.trimmingCharacters(in: .whitespaces).isEmpty)
                        Spacer(minLength: 0)
                        if deploy.busy {
                            Text(L10n.t("部署过程中会启动需要的 MySQL、PHP 与 Web 服务器，请稍候。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private var recordsSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text(L10n.t("已部署站点"))
                .font(.headline)
            ForEach(records) { record in
                DeployedRecordCard(record: record,
                                   app: app,
                                   onUpdated: { updated in
                                       lastActionMessage = L10n.f("{0} 的配置已保存", updated.domain)
                                   },
                                   onNavigateToSites: {
                                       dismiss()
                                       DispatchQueue.main.async { PageRouter.shared.request(.devSites) }
                                   })
            }
        }
    }

    private func initializeForm(force: Bool = false) {
        guard !formInitialized || force else { return }
        if !formInitialized {
            formInitialized = true
            showDeployForm = records.isEmpty
        }
        siteName = app.defaultName
        let existing = Set(dev.sites.map { $0.domain.lowercased() })
        domain = app.suggestedDomain(existingDomains: existing)
    }

    private func deployCurrentApp() {
        errorText = nil
        lastActionMessage = nil
        Task {
            do {
                let record = try await deploy.deploy(app: app, name: siteName, domain: domain)
                await MainActor.run {
                    lastActionMessage = L10n.f("{0} 已部署到 {1}", app.name, record.domain)
                    showDeployForm = false
                    initializeForm(force: true)
                }
            } catch {
                await MainActor.run { errorText = error.localizedDescription }
            }
        }
    }

    // MARK: - Hexo

    private var hexoSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            SectionCard(title: L10n.t("接入或新建 Hexo 项目"), symbol: "shippingbox") {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack(spacing: DS.Space.sm) {
                        Button {
                            chooseExistingHexoProject()
                        } label: {
                            Label(L10n.t("选择已有项目…"), systemImage: "folder")
                        }
                        .controlSize(.small)
                        Divider().frame(height: 18)
                        TextField(L10n.t("新项目名称"), text: $newHexoName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 170)
                        Button {
                            createHexoProject()
                        } label: {
                            Label(L10n.t("选择父目录并新建"), systemImage: "plus")
                        }
                        .controlSize(.small)
                        .disabled(newHexoName.trimmingCharacters(in: .whitespaces).isEmpty || deploy.busy)
                        Spacer(minLength: 0)
                    }
                    Text(L10n.t("已有项目需要 package.json 里包含 hexo 并且有 _config.yml；新项目会用 hexo init 创建，需要先装好 Node.js。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if deploy.hexoSites.isEmpty {
                SectionCard(title: L10n.t("还没有接入 Hexo 项目"), symbol: "tray") {
                    Text(L10n.t("点上面的「选择已有项目」或「选择父目录并新建」开始。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                ForEach(deploy.hexoSites) { record in
                    HexoRecordCard(record: record)
                }
            }
        }
    }

    private func chooseExistingHexoProject() {
        hexoError = nil
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("接入")
        panel.message = L10n.t("选择 Hexo 项目目录")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try deploy.addHexoProject(atPath: url.path)
            lastActionMessage = L10n.f("已接入 {0}", url.path)
        } catch {
            hexoError = error.localizedDescription
        }
    }

    private func createHexoProject() {
        hexoError = nil
        let trimmed = newHexoName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("在这里新建")
        panel.message = L10n.f("选择父目录，将在里面创建 {0}", trimmed)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                _ = try await deploy.createHexoProject(parentDirectory: url, name: trimmed)
                await MainActor.run {
                    newHexoName = ""
                    lastActionMessage = L10n.f("已创建 Hexo 项目 {0}", trimmed)
                }
            } catch {
                await MainActor.run { hexoError = error.localizedDescription }
            }
        }
    }
}

// MARK: - 已部署站点卡片（含部署后配置）

private struct DeployedRecordCard: View {

    let record: DeployedAppRecord
    let app: DeployAppDescriptor
    let onUpdated: (DeployedAppRecord) -> Void
    let onNavigateToSites: () -> Void

    @ObservedObject private var deploy = DevDeployService.shared
    @ObservedObject private var dev = DevToolsService.shared
    @State private var editName: String = ""
    @State private var editDomain: String = ""
    @State private var editProtocol: DevSiteProtocol = .http
    @State private var editInitialized = false
    @State private var editError: String?
    @State private var savedMessage: String?
    @State private var confirmRemove = false

    var body: some View {
        SectionCard(title: record.name,
                    subtitle: record.visitURL,
                    symbol: "checkmark.seal") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Text(record.setupHint)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: DS.Space.sm) {
                    Button {
                        if let url = URL(string: record.visitURL) { NSWorkspace.shared.open(url) }
                    } label: {
                        Label(L10n.t("打开站点"), systemImage: "safari")
                    }
                    .controlSize(.small)
                    if let admin = record.adminURL, let url = URL(string: admin) {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label(L10n.t("打开安装入口"), systemImage: "rectangle.and.pencil.and.ellipsis")
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                }

                if record.dbName != nil || record.mysqlHost != nil {
                    Divider()
                    databaseRows
                }

                Divider()
                configSection

                Divider()
                HStack(spacing: DS.Space.sm) {
                    Button {
                        NSWorkspace.shared.open(URL(fileURLWithPath: record.documentRoot, isDirectory: true))
                    } label: {
                        Label(L10n.t("打开站点目录"), systemImage: "folder")
                    }
                    .controlSize(.small)
                    Button {
                        onNavigateToSites()
                    } label: {
                        Label(L10n.t("在「网站」中继续配置"), systemImage: "slider.horizontal.3")
                    }
                    .controlSize(.small)
                    Spacer(minLength: 0)
                    Button(L10n.t("移除这条部署记录")) { confirmRemove = true }
                        .controlSize(.small)
                        .foregroundStyle(.red)
                }
                Text(L10n.t("移除记录不会删除站点和文件；要彻底删站请到「网站」页面删除对应的站点。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .onAppear {
                guard !editInitialized else { return }
                editInitialized = true
                editName = record.name
                editDomain = record.domain
                editProtocol = dev.sites.first(where: { $0.id == record.siteID })?.protocolMode ?? .http
            }
            .onChange(of: record.id) { _, _ in
                editName = record.name
                editDomain = record.domain
                editProtocol = dev.sites.first(where: { $0.id == record.siteID })?.protocolMode ?? .http
                editError = nil
                savedMessage = nil
            }
            .confirmationDialog(L10n.t("移除这条部署记录？"),
                                isPresented: $confirmRemove,
                                titleVisibility: .visible) {
                Button(L10n.t("移除记录"), role: .destructive) {
                    deploy.removeDeploymentRecord(record)
                }
                Button(L10n.t("取消"), role: .cancel) {}
            } message: {
                Text(L10n.t("只移除这里的卡片记录，站点与站点目录都会保留。"))
            }
        }
    }

    @ViewBuilder
    private var databaseRows: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let host = record.mysqlHost {
                credentialRow(L10n.t("MySQL 地址"), host)
            }
            if let port = record.mysqlPort {
                credentialRow(L10n.t("MySQL 端口"), String(port))
            }
            if let name = record.dbName {
                credentialRow(L10n.t("数据库名"), name)
            }
            if let user = record.dbUser {
                credentialRow(L10n.t("数据库用户"), user)
            }
            if let password = record.dbPassword {
                credentialRow(L10n.t("数据库密码"), password)
            }
        }
    }

    private func credentialRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: DS.Space.sm) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 88, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Button(L10n.t("复制")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
            .buttonStyle(.link)
            .controlSize(.small)
        }
    }

    @ViewBuilder
    private var configSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text(L10n.t("部署后配置"))
                .font(.callout.weight(.medium))
            HStack(spacing: DS.Space.sm) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("站点名称"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L10n.t("站点名称"), text: $editName)
                        .textFieldStyle(.roundedBorder)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("域名"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(L10n.t("域名"), text: $editDomain)
                        .textFieldStyle(.roundedBorder)
                }
            }
            HStack(spacing: DS.Space.sm) {
                Picker(L10n.t("访问协议"), selection: $editProtocol) {
                    ForEach(DevSiteProtocol.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 340)
                Spacer(minLength: 0)
                if let savedMessage {
                    Text(savedMessage)
                        .font(.caption)
                        .foregroundStyle(.green)
                }
                Button(L10n.t("保存修改")) { saveConfig() }
                    .controlSize(.small)
                    .disabled(deploy.busy)
            }
            if editProtocol != .http {
                Text(L10n.t("HTTPS 会用到网站证书：没有可用证书时会自动向证书中心里的本地 CA 申请。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let editError {
                Text(editError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func saveConfig() {
        editError = nil
        savedMessage = nil
        Task {
            do {
                let updated = try await deploy.updateDeploymentRecord(record,
                                                                      name: editName,
                                                                      domain: editDomain,
                                                                      protocolMode: editProtocol)
                await MainActor.run {
                    savedMessage = L10n.t("已保存")
                    onUpdated(updated)
                }
            } catch {
                await MainActor.run { editError = error.localizedDescription }
            }
        }
    }
}

// MARK: - Hexo 项目卡片

private struct HexoRecordCard: View {

    let record: HexoRecord
    @ObservedObject private var deploy = DevDeployService.shared
    @State private var errorText: String?
    @State private var actionMessage: String?
    @State private var busyAction: String?

    private var directoryExists: Bool {
        FileManager.default.fileExists(atPath: record.path)
    }

    var body: some View {
        SectionCard(title: (record.path as NSString).lastPathComponent,
                    subtitle: record.path,
                    symbol: "doc.text") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Circle()
                        .fill(directoryExists ? Color.green : Color.red)
                        .frame(width: 7, height: 7)
                    Text(directoryExists ? L10n.t("目录存在") : L10n.t("目录不存在"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let domain = record.previewDomain {
                        Text(domain)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    if let last = record.lastAction {
                        Text("· \(last)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: DS.Space.sm) {
                    Button {
                        run {
                            _ = try await deploy.generateHexo(record)
                            return L10n.t("静态文件已生成")
                        }
                    } label: {
                        Label(L10n.t("生成"), systemImage: "hammer")
                    }
                    .controlSize(.small)
                    .disabled(busyAction != nil || !directoryExists)

                    Button {
                        run {
                            let site = try await deploy.previewHexo(record)
                            return L10n.f("已挂到本地预览：http://{0}", site.domain)
                        }
                    } label: {
                        Label(L10n.t("生成并预览"), systemImage: "play.rectangle")
                    }
                    .controlSize(.small)
                    .disabled(busyAction != nil || !directoryExists)

                    Button {
                        run {
                            _ = try await deploy.gitDeployHexo(record)
                            return L10n.t("已提交并推送到远端")
                        }
                    } label: {
                        Label(L10n.t("Git 推送"), systemImage: "arrow.up.circle")
                    }
                    .controlSize(.small)
                    .disabled(busyAction != nil || !directoryExists)

                    if busyAction != nil {
                        ProgressView().controlSize(.small)
                    } else if let domain = record.previewDomain, let url = URL(string: "http://\(domain)") {
                        Button {
                            NSWorkspace.shared.open(url)
                        } label: {
                            Label(L10n.t("打开预览"), systemImage: "safari")
                        }
                        .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    Button(L10n.t("移除记录")) {
                        deploy.removeHexoProject(record)
                    }
                    .controlSize(.small)
                }

                let liveMessage = actionMessage ?? (busyAction != nil ? deploy.statusMessage : nil)
                if let message = liveMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = errorText ?? deploy.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let log = deploy.hexoLogs[record.id], !log.isEmpty {
                    DisclosureGroup(L10n.t("最近一次命令输出")) {
                        Text(log)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                }
            }
        }
    }

    private func run(_ operation: @escaping () async throws -> String) {
        guard busyAction == nil else { return }
        errorText = nil
        actionMessage = nil
        busyAction = "running"
        Task {
            do {
                let message = try await operation()
                await MainActor.run {
                    actionMessage = message
                    busyAction = nil
                }
            } catch {
                await MainActor.run {
                    errorText = error.localizedDescription
                    busyAction = nil
                }
            }
        }
    }
}
