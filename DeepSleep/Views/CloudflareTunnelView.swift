//
//  CloudflareTunnelView.swift
//  Deep Sleep
//
//  内网穿透 → Cloudflared（参考 ServBay 的内网穿透面板）：
//  登录授权、根域名、本地域名与子域名映射表、底部状态胶囊与主操作按钮。
//  通信全部交给 CloudflareTunnelService，页面只负责输入与展示。
//

import SwiftUI
import AppKit

struct CloudflareTunnelView: View {

    @StateObject private var tunnel = CloudflareTunnelService.shared
    @ObservedObject private var dev = DevToolsService.shared

    @State private var zoneText = ""
    @State private var subdomain = ""
    @State private var selectedLocalDomain = ""
    @State private var zoneInitialized = false

    private var siteDomains: [String] {
        dev.sites.map(\.domain).sorted()
    }

    private var isInstalling: Bool {
        let installing = dev.installingKeys.contains { $0.hasPrefix("cloudflared") }
        return installing || (tunnel.isInstalled == false && !dev.installingKeys.isEmpty)
    }

    private var trimmedZone: String { CloudflareTunnelConfig.normalizeZone(zoneText) }
    private var zoneValid: Bool { CloudflareTunnelConfig.isValidZone(trimmedZone) }
    private var subdomainValid: Bool { CloudflareTunnelConfig.isValidSubdomain(subdomain) }

    private var hostnamePreview: String {
        CloudflareTunnelConfig.hostname(subdomain: subdomain, zone: trimmedZone)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            sideColumn
                .frame(width: 224)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    header
                    loginRow
                    zoneRow
                    mappingEditor
                    routeTable
                    messages
                    statusBar
                }
                .padding(24)
            }
        }
        .onAppear {
            tunnel.refresh()
            zoneText = tunnel.state.zone
            zoneInitialized = true
            if selectedLocalDomain.isEmpty, let first = siteDomains.first {
                selectedLocalDomain = first
            }
            if tunnel.authorized {
                Task { await tunnel.refreshTunnels() }
            }
        }
        .onChange(of: tunnel.state.zone) { _, zone in
            if !zoneInitialized { zoneText = zone }
        }
        .onChange(of: dev.sites.count) { _, _ in
            if selectedLocalDomain.isEmpty, let first = siteDomains.first {
                selectedLocalDomain = first
            }
        }
    }

    // MARK: - 左侧工具列表

    private var sideColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.t("内网穿透"))
                .font(.title3.bold())
            Text(L10n.t("把本机站点暴露到公网"))
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Image(systemName: "cloud.fill")
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 22)
                Text("Cloudflared")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Spacer(minLength: 0)
                Circle()
                    .fill(tunnel.isRunning ? Color.green : (tunnel.isInstalled ? Color.orange : Color.secondary))
                    .frame(width: 7, height: 7)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .fill(Color.accentColor.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.25)))

            Text(L10n.t("Cloudflare Tunnel 由 Cloudflare 官方客户端 cloudflared 提供：登录授权后用子域名映射本机站点，不要求公网 IP，也不需要路由器端口转发。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)

            Button {
                PageRouter.shared.request(.devPackages)
            } label: {
                Label(L10n.t("打开软件包"), systemImage: "shippingbox")
            }
            .controlSize(.small)

            Button {
                PageRouter.shared.request(.devSites)
            } label: {
                Label(L10n.t("管理本地站点"), systemImage: "globe")
            }
            .controlSize(.small)
        }
        .padding(20)
    }

    // MARK: - 头部

    private var header: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "cloud.fill")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: 2) {
                Text("Cloudflared")
                    .font(.title2.bold())
                Text(L10n.t("Cloudflare Tunnel 配置与映射"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            StatusPill(text: tunnel.authorized ? L10n.t("已授权") : L10n.t("未授权"),
                       isActive: tunnel.authorized,
                       color: tunnel.authorized ? .green : nil)
        }
    }

    private var loginRow: some View {
        HStack(spacing: DS.Space.sm) {
            Button {
                Task { await tunnel.login() }
            } label: {
                HStack(spacing: 6) {
                    if tunnel.busy {
                        ProgressView().controlSize(.small)
                    }
                    Text(tunnel.authorized ? L10n.t("已登录 Cloudflare") : L10n.t("登录授权"))
                }
            }
            .disabled(tunnel.busy || !tunnel.isInstalled || tunnel.authorized)
            .help(tunnel.authorized
                  ? L10n.t("已经存在 ~/.cloudflared/cert.pem，可以继续配置映射。")
                  : L10n.t("会打开浏览器完成 Cloudflare 账号授权。"))

            Button {
                tunnel.refresh()
                Task { await tunnel.refreshTunnels() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 22, height: 22)
            }
            .disabled(tunnel.busy || !tunnel.authorized)
            .help(L10n.t("刷新授权状态与隧道列表"))

            if let installation = tunnel.installation {
                Text(L10n.f("已安装 {0}", installation.displayName))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(L10n.t("尚未安装 Cloudflared，点右下角「安装」。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
    }

    private var zoneRow: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(L10n.t("Cloudflare 根域名"))
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: DS.Space.sm) {
                TextField(L10n.t("例如 example.com"), text: $zoneText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 280)
                    .onSubmit { tunnel.updateZone(zoneText) }
                    .onChange(of: zoneText) { _, value in
                        tunnel.updateZone(value)
                    }
                if let current = tunnel.tunnels.first(where: { $0.id == tunnel.state.tunnelID }) {
                    Text(L10n.f("隧道：{0}", current.name))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if tunnel.authorized {
                    Text(L10n.t("隧道会在第一次「保存并启动」时自动创建"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            Text(L10n.t("填你在 Cloudflare 托管了 DNS 的根域名（zone），例如 example.com；子域名会拼在它前面。"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var mappingEditor: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom, spacing: DS.Space.sm) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.t("本地域名"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Menu {
                        if siteDomains.isEmpty {
                            Text(L10n.t("还没有本地站点，请先在「网站」里创建"))
                        } else {
                            ForEach(siteDomains, id: \.self) { domain in
                                Button(domain) { selectedLocalDomain = domain }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(selectedLocalDomain.isEmpty ? L10n.t("选择本地站点") : selectedLocalDomain)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 220)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(L10n.t("子域名"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        TextField(L10n.t("例如 blog"), text: $subdomain)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 150)
                        if !trimmedZone.isEmpty {
                            Text(".\(trimmedZone)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }

                Button {
                    tunnel.updateZone(zoneText)
                    if tunnel.addRoute(localDomain: selectedLocalDomain, subdomain: subdomain) {
                        subdomain = ""
                    }
                } label: {
                    Label(L10n.t("添加映射"), systemImage: "plus")
                }
                .disabled(!zoneValid || !subdomainValid || selectedLocalDomain.isEmpty || tunnel.busy)

                Spacer(minLength: 0)
            }
            if !subdomain.isEmpty && zoneValid {
                Text(L10n.f("将映射：{0} → http://{1}", hostnamePreview, selectedLocalDomain))
                    .font(.caption2)
                    .foregroundStyle(subdomainValid ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var routeTable: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: DS.Space.sm) {
                Text(L10n.t("本地域名"))
                    .frame(width: 200, alignment: .leading)
                Text(L10n.t("子域名"))
                    .frame(width: 120, alignment: .leading)
                Text(L10n.t("完整域名"))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(L10n.t("操作"))
                    .frame(width: 46, alignment: .leading)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            Divider()

            if tunnel.state.routes.isEmpty {
                Text(L10n.t("还没有映射。选一个本地站点，填一个子域名，点「添加映射」。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            } else {
                ForEach(tunnel.state.routes) { route in
                    HStack(spacing: DS.Space.sm) {
                        Text(route.localDomain)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .frame(width: 200, alignment: .leading)
                        Text(route.subdomain)
                            .font(.callout.monospaced())
                            .lineLimit(1)
                            .frame(width: 120, alignment: .leading)
                        Text(route.hostname(zone: trimmedZone.isEmpty ? tunnel.state.zone : trimmedZone))
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button {
                            tunnel.removeRoute(route)
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                        .frame(width: 46, alignment: .leading)
                        .help(L10n.t("移除这条映射"))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    Divider()
                }
            }
        }
        .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor).opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08)))
    }

    @ViewBuilder
    private var messages: some View {
        if let status = tunnel.statusMessage, !status.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
        if let error = tunnel.lastError, !error.isEmpty {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: DS.Space.sm) {
            StatusPill(text: serviceStatusText,
                       isActive: tunnel.isRunning,
                       color: tunnel.isRunning ? .green : (tunnel.isInstalled ? .orange : nil))
            Spacer(minLength: 0)
            Button("?") {
                if let url = URL(string: "https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/") {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(.bordered)
            .clipShape(Circle())

            if !tunnel.isInstalled {
                Button {
                    tunnel.installCloudflared()
                } label: {
                    HStack(spacing: 6) {
                        if isInstalling { ProgressView().controlSize(.small) }
                        Text(isInstalling ? L10n.t("正在安装…") : L10n.t("安装"))
                        Image(systemName: "arrow.down.circle.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isInstalling)
            } else if !tunnel.authorized {
                Button {
                    Task { await tunnel.login() }
                } label: {
                    Label(L10n.t("登录授权"), systemImage: "person.crop.circle.badge.checkmark")
                }
                .buttonStyle(.borderedProminent)
                .disabled(tunnel.busy)
            } else {
                if tunnel.isRunning {
                    Button(L10n.t("停止")) {
                        Task { await tunnel.stopService() }
                    }
                    .disabled(tunnel.busy)
                }
                Button {
                    tunnel.updateZone(zoneText)
                    Task { await tunnel.applyAndStart() }
                } label: {
                    HStack(spacing: 6) {
                        if tunnel.busy { ProgressView().controlSize(.small) }
                        Text(tunnel.isRunning ? L10n.t("保存并重启") : L10n.t("保存并启动"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(tunnel.busy || !zoneValid || tunnel.state.routes.isEmpty)
            }
        }
    }

    private var serviceStatusText: String {
        if !tunnel.isInstalled { return L10n.t("服务 Cloudflared 未安装") }
        if tunnel.isRunning { return L10n.t("服务 Cloudflared 运行中") }
        return L10n.t("服务 Cloudflared 已停止")
    }
}
