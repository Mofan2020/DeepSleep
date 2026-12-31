//
//  DevToolsHubView.swift
//  Deep Sleep
//
//  开发者工具的聚合页：顶部一排页签切换子页面（软件包 / 服务 / 网站 / 日志 /
//  端口 / 运行环境 / 部署 / 内网穿透 / 数据库 / 数据与目录 / 诊断与修复）。
//
//  侧边栏只保留「开发者工具」一个入口；子页面还是各自独立的页面视图，
//  `SidebarItem` 的 case 也不变，菜单跳转与其它页面的 `PageRouter.request`
//  仍然直接选中对应子页面，这里只负责把当前选中的子页面显示出来。
//

import SwiftUI

struct DevToolsHubView: View {

    @Binding var page: SidebarItem
    @EnvironmentObject private var controller: SleepController

    private var tabs: [SidebarItem] { SidebarItem.devToolPages }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            if let banner = controller.banner {
                BannerView(banner: banner) { controller.banner = nil }
                    .padding(.horizontal, DS.Space.xl)
                    .padding(.top, DS.Space.lg)
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - 页签栏

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: DS.Space.xs) {
                Label(L10n.t("开发者工具"), systemImage: "hammer")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, DS.Space.xs)
                Divider()
                    .frame(height: 16)
                    .padding(.trailing, DS.Space.xs)
                ForEach(tabs) { item in
                    tabButton(item)
                }
            }
            .padding(.horizontal, DS.Space.lg)
            .padding(.vertical, DS.Space.sm)
        }
        .background(.bar)
    }

    private func tabButton(_ item: SidebarItem) -> some View {
        let selected = page == item
        return Button {
            withAnimation(.easeOut(duration: 0.16)) { page = item }
        } label: {
            Label(item.title, systemImage: item.symbol)
                .font(.caption.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .padding(.horizontal, DS.Space.sm)
                .padding(.vertical, DS.Space.xs + 2)
                .background(
                    Capsule().fill(selected ? Color.accentColor.opacity(0.14) : Color.clear))
                .overlay(
                    Capsule().strokeBorder(selected ? Color.accentColor.opacity(0.28) : Color.clear, lineWidth: 1))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(item.title)
        .accessibilityLabel(item.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 子页面

    @ViewBuilder
    private var content: some View {
        switch page {
        case .devServices:    DevToolsServicesView()
        case .devSites:       DevToolsSitesView()
        case .devLogs:        DevLogsView()
        case .devPorts:       DevPortsView()
        case .devRuntime:     DevRuntimeView()
        case .devDeploy:      DevDeployView()
        case .devTunnel:      CloudflareTunnelView()
        case .devDatabases:   DevToolsDatabaseView()
        case .devData:        DevDataView()
        case .devDiagnostics: DevToolsDiagnosticsView()
        default:              DevToolsPackagesView()
        }
    }
}
