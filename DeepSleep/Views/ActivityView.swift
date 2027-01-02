//
//  ActivityView.swift
//  Deep Sleep
//
//  「活动」页：把外部活动、开发者服务日志与应用运行日志收进同一个入口，
//  挂在侧边栏「维护」分组下。三块内容原来的页面组件不动，这里只提供
//  统一的页签外壳与各自需要的滚动容器。
//

import SwiftUI

/// 活动页的三个页签。
enum ActivityTab: String, CaseIterable, Identifiable {
    case external
    case devLogs
    case appLog

    var id: String { rawValue }

    var title: String {
        switch self {
        case .external: return L10n.t("外部活动")
        case .devLogs:  return L10n.t("服务日志")
        case .appLog:   return L10n.t("运行日志")
        }
    }

    var symbol: String {
        switch self {
        case .external: return "person.2"
        case .devLogs:  return "doc.text.magnifyingglass"
        case .appLog:   return "text.alignleft"
        }
    }
}

struct ActivityView: View {

    @EnvironmentObject private var controller: SleepController
    @State private var tab: ActivityTab

    init(initialTab: ActivityTab = .external) {
        _tab = State(initialValue: initialTab)
    }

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
                Label(L10n.t("活动"), systemImage: "clock.arrow.circlepath")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, DS.Space.xs)
                Divider()
                    .frame(height: 16)
                    .padding(.trailing, DS.Space.xs)
                ForEach(ActivityTab.allCases) { item in
                    tabButton(item)
                }
            }
            .padding(.horizontal, DS.Space.lg)
            .padding(.vertical, DS.Space.sm)
        }
        .background(.bar)
    }

    private func tabButton(_ item: ActivityTab) -> some View {
        let selected = tab == item
        return Button {
            withAnimation(.easeOut(duration: 0.16)) { tab = item }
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
        switch tab {
        case .external:
            // ExternalActivityView 原来由详情列的 ScrollView + pageLayout 包着。
            ScrollView {
                ExternalActivityView()
                    .pageLayout()
            }
        case .devLogs:
            // DevLogsView 自带 ScrollView 和内边距，不能在外层再套一层。
            DevLogsView()
        case .appLog:
            ScrollView {
                LogView()
                    .pageLayout()
            }
        }
    }
}
