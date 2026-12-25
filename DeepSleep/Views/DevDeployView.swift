//
//  DevDeployView.swift
//  Deep Sleep
//
//  部署：一键部署 WordPress / Typecho，以及 Hexo 博客接入（生成、本地预览、Git 推送）。
//
//  页面只做三件事：收参数、调 DevDeployService、把结果（访问地址、数据库账号）摆在原地。
//  不复制站点模型：部署产物就是一个普通 DevSite，可在「网站」页继续改 HTTPS 与重写规则。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct DevDeployView: View {

    @ObservedObject private var deploy = DevDeployService.shared
    @ObservedObject private var dev = DevToolsService.shared

    // WordPress
    @State private var wpName = "我的 WordPress"
    @State private var wpDomain = "wordpress.test"

    // Typecho
    @State private var typechoName = "我的 Typecho"
    @State private var typechoDomain = "typecho.test"

    // Hexo
    @State private var hexoParent = ""
    @State private var hexoNewName = ""
    @State private var hexoActionMessage: String?
    @State private var hexoActionFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            header
            wordpressCard
            typechoCard
            hexoCard
        }
        .pageLayout()
        .onAppear { deploy.refreshHexoSites() }
    }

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
                Text(L10n.t("WordPress、Typecho 一键装好并挂到本机 Web 服务器；已有 Hexo 博客可以直接接入，生成、预览和推送。"))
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
                }
            }
        }
    }

    private var prerequisiteSummary: some View {
        let hasServer = [DevToolKind.nginx, .caddy, .apache].contains { !dev.installedInstallations(of: $0).isEmpty }
        let hasPhp = !dev.installedInstallations(of: .php).isEmpty
        let hasMysql = !dev.installedInstallations(of: .mysql).isEmpty
        let hasNode = !dev.installedInstallations(of: .node).isEmpty
        return HStack(spacing: DS.Space.sm) {
            requirementPill(L10n.t("Web 服务器"), ok: hasServer)
            requirementPill("PHP", ok: hasPhp)
            requirementPill("MySQL", ok: hasMysql)
            requirementPill("Node.js（Hexo 用）", ok: hasNode)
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

    // MARK: - WordPress

    private var wordpressCard: some View {
        SectionCard(
            title: L10n.t("WordPress"),
            subtitle: L10n.t("从 wordpress.org 下载最新版，自动建好 MySQL 数据库与账号、写入 wp-config.php 并创建 PHP 站点。完成后打开 /wp-admin/install.php 填写站点标题与管理员账号即可。"),
            symbol: "globe"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                prerequisiteSummary
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("站点名称"), text: $wpName)
                        .textFieldStyle(.roundedBorder)
                    TextField(L10n.t("域名（例如 blog.test）"), text: $wpDomain)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task {
                            _ = try? await deploy.deployWordPress(name: wpName, domain: wpDomain)
                        }
                    } label: {
                        Label(L10n.t("部署 WordPress"), systemImage: "arrow.down.circle")
                    }
                    .disabled(deploy.busy)
                    Text(L10n.t("需要已安装 PHP、MySQL 与任一 Web 服务器；未运行的服务会自动启动。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                if let result = deploy.lastWordPressResult {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: DS.Space.sm) {
                            StatusPill(text: L10n.t("部署完成"), isActive: true, color: .green)
                            Link(result.visitURL, destination: URL(string: result.visitURL)!)
                            Text(L10n.t("或进入安装向导："))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Link(result.installURL, destination: URL(string: result.installURL)!)
                        }
                        Text(L10n.f("数据库：{0} · 用户：{1} · 密码：{2}", result.dbName, result.dbUser, result.dbPassword))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(L10n.t("这些数据库凭据只显示一次，请现在复制保存（wp-config.php 里也有一份）。"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                        .fill(Color.green.opacity(0.08)))
                }
                if let error = deploy.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Typecho

    private var typechoCard: some View {
        SectionCard(
            title: L10n.t("Typecho"),
            subtitle: L10n.t("下载 Typecho 最新版并创建 PHP 站点。首次打开会自动进入安装向导，数据库可以在向导里填写（也支持 SQLite）。"),
            symbol: "doc.text"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("站点名称"), text: $typechoName)
                        .textFieldStyle(.roundedBorder)
                    TextField(L10n.t("域名（例如 typecho.test）"), text: $typechoDomain)
                        .textFieldStyle(.roundedBorder)
                }
                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task {
                            _ = try? await deploy.deployTypecho(name: typechoName, domain: typechoDomain)
                        }
                    } label: {
                        Label(L10n.t("部署 Typecho"), systemImage: "arrow.down.circle")
                    }
                    .disabled(deploy.busy)
                    Spacer()
                }
                if let result = deploy.lastTypechoResult {
                    HStack(spacing: DS.Space.sm) {
                        StatusPill(text: L10n.t("部署完成"), isActive: true, color: .green)
                        Link(result.visitURL, destination: URL(string: result.visitURL)!)
                    }
                }
            }
        }
    }

    // MARK: - Hexo

    private var hexoCard: some View {
        SectionCard(
            title: L10n.t("Hexo 博客"),
            subtitle: L10n.t("接入已有的 Hexo 项目（package.json 含 hexo 且有 _config.yml），或在空目录里新建。生成调用本地 Node.js 的 npx hexo generate；预览会把 public 挂成静态站点；Git 推送只提交并推送项目已有的 remote。"),
            symbol: "text.page"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        addExistingHexo()
                    } label: {
                        Label(L10n.t("添加已有项目…"), systemImage: "folder.badge.plus")
                    }
                    .controlSize(.small)
                    Spacer()
                    Button {
                        deploy.refreshHexoSites()
                    } label: {
                        Label(L10n.t("刷新"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                }

                if deploy.hexoSites.isEmpty {
                    Text(L10n.t("还没有接入 Hexo 项目。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(deploy.hexoSites) { record in
                        hexoRow(record)
                    }
                }

                Divider()

                Text(L10n.t("新建 Hexo 项目"))
                    .font(.callout.weight(.medium))
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("父目录"), text: $hexoParent)
                        .textFieldStyle(.roundedBorder)
                    Button(L10n.t("选择…")) {
                        if let url = chooseDirectory() { hexoParent = url.path }
                    }
                    .controlSize(.small)
                }
                HStack(spacing: DS.Space.sm) {
                    TextField(L10n.t("项目目录名（例如 my-blog）"), text: $hexoNewName)
                        .textFieldStyle(.roundedBorder)
                    Button {
                        Task { await createHexo() }
                    } label: {
                        Label(L10n.t("新建"), systemImage: "plus")
                    }
                    .disabled(deploy.busy || hexoParent.isEmpty || hexoNewName.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                if let message = hexoActionMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(hexoActionFailed ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = deploy.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func hexoRow(_ record: HexoRecord) -> some View {
        let info = HexoProject.inspect(path: record.path)
        let exists = FileManager.default.fileExists(atPath: record.path)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: DS.Space.sm) {
                Image(systemName: info == nil ? "exclamationmark.triangle" : "text.page")
                    .foregroundStyle(info == nil ? .orange : Color.accentColor)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: DS.Space.sm) {
                        Text(info?.title ?? (record.path as NSString).lastPathComponent)
                            .font(.callout.weight(.medium))
                        if let theme = info?.theme, !theme.isEmpty {
                            Text(L10n.f("主题 {0}", theme))
                                .font(.caption2)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                .foregroundStyle(.secondary)
                        }
                        if let domain = record.previewDomain {
                            Text(domain)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        if let generated = record.lastGeneratedAt {
                            Text(L10n.f("生成于 {0}", generated.formatted(date: .abbreviated, time: .shortened)))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Text(record.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    if !exists || info == nil {
                        Text(L10n.t("目录不存在或已不是 Hexo 项目（需要 package.json 含 hexo 且有 _config.yml）。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let action = record.lastAction, !action.isEmpty {
                        Text(action)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: DS.Space.sm)
                HStack(spacing: 4) {
                    Button {
                        Task { await generate(record) }
                    } label: {
                        Label(L10n.t("生成"), systemImage: "hammer")
                    }
                    .controlSize(.small)
                    .disabled(deploy.busy || info == nil)
                    Button {
                        Task { await preview(record) }
                    } label: {
                        Label(L10n.t("预览"), systemImage: "play.rectangle")
                    }
                    .controlSize(.small)
                    .disabled(deploy.busy || info == nil)
                    Button {
                        Task { await gitPush(record) }
                    } label: {
                        Label(L10n.t("推送"), systemImage: "arrow.up.circle")
                    }
                    .controlSize(.small)
                    .disabled(deploy.busy || info == nil)
                    Button(L10n.t("移除")) {
                        deploy.removeHexoProject(record)
                    }
                    .controlSize(.small)
                }
            }
            if let siteID = record.siteID, let site = dev.sites.first(where: { $0.id == siteID }) {
                HStack(spacing: 6) {
                    Link(L10n.f("打开预览：http://{0}", site.domain),
                         destination: URL(string: "http://\(site.domain)")!)
                        .font(.caption)
                    Text(L10n.t("（预览页面需要已安装 Web 服务器，并已启动对应站点）"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            if let log = deploy.hexoLogs[record.id], !log.isEmpty {
                DisclosureGroup(L10n.t("最近一次命令输出")) {
                    Text(log)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
            }
        }
        .padding(DS.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            .fill(Color.primary.opacity(0.035)))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.06)))
    }

    // MARK: - 操作

    private func addExistingHexo() {
        guard let url = chooseDirectory() else { return }
        do {
            try deploy.addHexoProject(atPath: url.path)
            hexoActionFailed = false
            hexoActionMessage = L10n.f("已接入：{0}", url.path)
        } catch {
            hexoActionFailed = true
            hexoActionMessage = error.localizedDescription
        }
    }

    private func createHexo() async {
        hexoActionFailed = false
        hexoActionMessage = L10n.t("正在创建 Hexo 项目…")
        do {
            let record = try await deploy.createHexoProject(
                parentDirectory: URL(fileURLWithPath: hexoParent), name: hexoNewName)
            hexoActionFailed = false
            hexoActionMessage = L10n.f("已创建：{0}", record.path)
            hexoNewName = ""
        } catch {
            hexoActionFailed = true
            hexoActionMessage = error.localizedDescription
        }
    }

    private func generate(_ record: HexoRecord) async {
        hexoActionFailed = false
        do {
            _ = try await deploy.generateHexo(record)
            hexoActionMessage = L10n.f("已生成：{0}", record.path)
        } catch {
            hexoActionFailed = true
            hexoActionMessage = error.localizedDescription
        }
    }

    private func preview(_ record: HexoRecord) async {
        hexoActionFailed = false
        do {
            let site = try await deploy.previewHexo(record)
            hexoActionFailed = false
            hexoActionMessage = L10n.f("预览已就绪：http://{0}", site.domain)
        } catch {
            hexoActionFailed = true
            hexoActionMessage = error.localizedDescription
        }
    }

    private func gitPush(_ record: HexoRecord) async {
        hexoActionFailed = false
        do {
            _ = try await deploy.gitDeployHexo(record)
            hexoActionFailed = false
            hexoActionMessage = L10n.f("已推送到远端：{0}", record.path)
        } catch {
            hexoActionFailed = true
            hexoActionMessage = error.localizedDescription
        }
    }
}

private func chooseDirectory() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    return panel.runModal() == .OK ? panel.url : nil
}
