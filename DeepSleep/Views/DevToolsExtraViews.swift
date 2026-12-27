//
//  DevToolsExtraViews.swift
//  Deep Sleep
//
//  开发者工具的补充页面：服务日志、端口与进程、运行环境、数据与目录。
//  这些数据原本散落在「软件包 / 服务 / 诊断」里，单独成页后更方便按用途管理
//  （类似 ServBay 的日志 / 端口 / 运行环境页面）。
//

import SwiftUI
import AppKit

private let extraPanelBackground = Color(nsColor: .controlBackgroundColor).opacity(0.55)

private func extraCard<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    content()
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(extraPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .strokeBorder(Color.primary.opacity(0.08)))
}

// MARK: - 服务日志

struct DevLogsView: View {

    @ObservedObject var service: DevToolsService

    struct LogEntry: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String
        let url: URL
    }

    @State private var selected: LogEntry?
    @State private var logText = ""
    @State private var loading = false

    init(service: DevToolsService = .shared) { self.service = service }

    private var entries: [LogEntry] {
        var result: [LogEntry] = []
        let fm = FileManager.default
        for installation in service.installations.sorted(by: { $0.installedAt > $1.installedAt }) {
            if let url = service.logFileURL(for: installation.id),
               fm.fileExists(atPath: url.path) {
                result.append(LogEntry(id: "service-\(installation.id.uuidString)",
                                       title: L10n.f("服务日志 · {0}", installation.displayName),
                                       subtitle: url.lastPathComponent,
                                       url: url))
            }
            let buildURL = service.buildLogFileURL(kind: installation.kind,
                                                   version: installation.version)
            if fm.fileExists(atPath: buildURL.path) {
                result.append(LogEntry(id: "build-\(installation.id.uuidString)",
                                       title: L10n.f("构建日志 · {0}", installation.displayName),
                                       subtitle: buildURL.lastPathComponent,
                                       url: buildURL))
            }
        }
        // 安装失败后可能没有对应安装记录，但构建日志还在，也列出来。
        if let files = try? fm.contentsOfDirectory(at: service.paths.logsDirectory,
                                                   includingPropertiesForKeys: nil) {
            let known = Set(result.map { $0.url.path })
            for url in files where url.lastPathComponent.hasPrefix("build-") && !known.contains(url.path) {
                result.append(LogEntry(id: "file-\(url.lastPathComponent)",
                                       title: url.deletingPathExtension().lastPathComponent,
                                       subtitle: url.lastPathComponent,
                                       url: url))
            }
        }
        return result
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if entries.isEmpty {
                    extraCard {
                        Text(L10n.t("还没有可查看的日志。安装或启动过软件包后，服务日志与源码构建日志会出现在这里。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(alignment: .top, spacing: 14) {
                        logList.frame(width: 300)
                        logDetail.frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(24)
        }
        .task(id: selected?.id) {
            guard let selected else { return }
            loading = true
            logText = service.readLogFile(at: selected.url, maxBytes: 256 * 1024)
            loading = false
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("服务日志"))
                    .font(.title2.bold())
                Text(L10n.t("集中查看各软件包的服务日志与源码构建日志，只读取日志文件，不会修改任何内容。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                if let selected, let refreshed = entries.first(where: { $0.id == selected.id }) {
                    logText = service.readLogFile(at: refreshed.url, maxBytes: 256 * 1024)
                }
            } label: {
                Label(L10n.t("刷新"), systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        }
    }

    private var logList: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("日志文件"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(entries) { entry in
                            Button {
                                selected = entry
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.title)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(entry.subtitle)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 7)
                                    .fill(selected?.id == entry.id
                                          ? Color.accentColor.opacity(0.14)
                                          : Color.primary.opacity(0.03)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 480)
            }
        }
    }

    private var logDetail: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                if let selected {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(selected.title)
                                .font(.callout.weight(.semibold))
                            Text(selected.url.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(logText, forType: .string)
                        } label: {
                            Label(L10n.t("复制"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.mini)
                        .disabled(logText.isEmpty)
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([selected.url])
                        } label: {
                            Label(L10n.t("在访达中显示"), systemImage: "folder")
                        }
                        .controlSize(.mini)
                    }
                    if loading {
                        ProgressView().controlSize(.small)
                    } else if logText.isEmpty {
                        Text(L10n.t("日志文件是空的。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(logText)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(minHeight: 360, maxHeight: 520)
                    }
                } else {
                    Text(L10n.t("从左侧选择一个日志文件查看内容。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 360, alignment: .center)
                }
            }
        }
    }
}

// MARK: - 端口与进程

struct DevPortsView: View {

    @ObservedObject var service: DevToolsService

    struct PortEntry: Identifiable, Hashable {
        let id: String
        let port: Int
        let name: String
        let fieldTitle: String
        let status: DevServiceStatus
    }

    @State private var occupants: [Int: [DevPortOccupant]] = [:]
    @State private var loadingPorts: Set<Int> = []
    @State private var customPort = ""
    @State private var customResult: [DevPortOccupant]?
    @State private var customLoading = false
    @State private var customError: String?

    init(service: DevToolsService = .shared) { self.service = service }

    private var entries: [PortEntry] {
        var result: [PortEntry] = []
        for installation in service.installations {
            let schema = DevToolSpec.schema(for: installation.kind)
            let resolved = service.resolvedConfig(for: installation)
            let status = service.state(for: installation.id).status
            for field in schema.fields {
                guard case .port = field.type,
                      let port = resolved[field.key]?.intValue else { continue }
                result.append(PortEntry(id: "\(installation.id)|\(field.key)",
                                        port: port,
                                        name: installation.displayName,
                                        fieldTitle: field.title,
                                        status: status))
            }
        }
        return result.sorted { ($0.port, $0.name) < ($1.port, $1.name) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                configuredPortsCard
                customLookupCard
            }
            .padding(24)
        }
        .task(id: entries.map(\.port)) {
            for port in Array(Set(entries.map(\.port))).sorted() {
                await loadOccupants(port: port)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("端口与进程"))
                    .font(.title2.bold())
                Text(L10n.t("查看各软件包配置的端口是否被占用、被哪个进程占用，也可以查询任意端口。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task {
                    for port in Array(Set(entries.map(\.port))).sorted() {
                        await loadOccupants(port: port)
                    }
                }
            } label: {
                Label(L10n.t("刷新"), systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
        }
    }

    private var configuredPortsCard: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("已配置的端口"))
                    .font(.callout.weight(.semibold))
                if entries.isEmpty {
                    Text(L10n.t("还没有安装带端口配置的软件包。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(entries) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text("\(entry.port)")
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .frame(width: 56, alignment: .leading)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(entry.name) · \(entry.fieldTitle)")
                                    .font(.caption)
                                Text(statusTitle(entry.status))
                                    .font(.caption2)
                                    .foregroundStyle(statusColor(entry.status))
                            }
                            Spacer(minLength: 8)
                            occupantsView(for: entry.port)
                        }
                        .padding(.vertical, 4)
                        Divider()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func occupantsView(for port: Int) -> some View {
        if loadingPorts.contains(port) {
            ProgressView().controlSize(.mini)
        } else if let list = occupants[port], !list.isEmpty {
            VStack(alignment: .trailing, spacing: 2) {
                ForEach(list) { occupant in
                    Text(occupant.summary)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
        } else {
            Text(L10n.t("空闲"))
                .font(.caption2)
                .foregroundStyle(.green)
        }
    }

    private var customLookupCard: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("查询端口占用"))
                    .font(.callout.weight(.semibold))
                HStack(spacing: 8) {
                    TextField(L10n.t("端口号"), text: $customPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .onSubmit { lookupCustomPort() }
                    Button(L10n.t("查询")) { lookupCustomPort() }
                        .controlSize(.small)
                        .disabled(customLoading || Int(customPort) == nil)
                    if customLoading { ProgressView().controlSize(.mini) }
                }
                if let customError {
                    Text(customError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if let customResult {
                    if customResult.isEmpty {
                        Text(L10n.t("该端口当前空闲。"))
                            .font(.caption)
                            .foregroundStyle(.green)
                    } else {
                        ForEach(customResult) { occupant in
                            Text(occupant.summary)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }
            }
        }
    }

    private func statusTitle(_ status: DevServiceStatus) -> String {
        status.title
    }

    private func statusColor(_ status: DevServiceStatus) -> Color {
        switch status {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .stopped: return .secondary
        }
    }

    private func loadOccupants(port: Int) async {
        loadingPorts.insert(port)
        defer { loadingPorts.remove(port) }
        occupants[port] = await service.occupyingOccupants(port: port)
    }

    private func lookupCustomPort() {
        guard let port = Int(customPort.trimmingCharacters(in: .whitespaces)),
              (1...65535).contains(port) else {
            customError = L10n.t("请输入 1 到 65535 之间的端口号。")
            customResult = nil
            return
        }
        customError = nil
        customLoading = true
        customResult = nil
        Task {
            let list = await service.occupyingOccupants(port: port)
            customResult = list
            customLoading = false
        }
    }
}

// MARK: - 运行环境

struct DevRuntimeView: View {

    @ObservedObject var service: DevToolsService
    @State private var phpSelection: UUID?
    @State private var phpModules: [PHPModuleStatus] = []
    @State private var phpLoading = false
    @State private var binEntries: [String] = []

    init(service: DevToolsService = .shared) { self.service = service }

    private var phpInstallations: [DevInstallation] {
        service.installations.filter { $0.kind == .php }
            .sorted { $0.version > $1.version }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                installationsCard
                phpModulesCard
                binCard
            }
            .padding(24)
        }
        .task {
            refreshBinEntries()
            if phpSelection == nil { phpSelection = phpInstallations.first?.id }
            await loadPHPModules()
        }
        .task(id: phpSelection) {
            await loadPHPModules()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L10n.t("运行环境"))
                .font(.title2.bold())
            Text(L10n.t("集中查看已安装的软件包、PHP 扩展与 bin 目录里的命令行入口。"))
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private var installationsCard: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("已安装的软件包与路径"))
                    .font(.callout.weight(.semibold))
                if service.installations.isEmpty {
                    Text(L10n.t("还没有安装任何软件包。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(service.installations.sorted { $0.installedAt > $1.installedAt }) { installation in
                        let dir = DevToolsPaths.default().installationDirectory(for: installation)
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: installation.kind.symbol)
                                .foregroundStyle(.secondary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(installation.displayName)
                                    .font(.caption.weight(.medium))
                                Text(installation.kind.category.title + " · " + installation.method.title)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(dir.path)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button(L10n.t("在访达中显示")) {
                                NSWorkspace.shared.activateFileViewerSelecting([dir])
                            }
                            .controlSize(.mini)
                        }
                        .padding(.vertical, 4)
                        Divider()
                    }
                }
            }
        }
    }

    private var phpModulesCard: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.t("PHP 扩展"))
                    .font(.callout.weight(.semibold))
                if phpInstallations.isEmpty {
                    Text(L10n.t("还没有安装 PHP。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    HStack(spacing: 8) {
                        Picker(L10n.t("PHP 版本"), selection: $phpSelection) {
                            ForEach(phpInstallations) { installation in
                                Text(installation.displayName).tag(Optional(installation.id))
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 220)
                        if phpLoading { ProgressView().controlSize(.mini) }
                    }
                    if phpModules.isEmpty && !phpLoading {
                        Text(L10n.t("没有读取到 PHP 模块信息。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 6)], spacing: 6) {
                            ForEach(phpModules) { module in
                                HStack(spacing: 5) {
                                    Image(systemName: module.isEnabled ? "checkmark.circle.fill" : "circle")
                                        .font(.caption2)
                                        .foregroundStyle(module.isEnabled ? .green : .secondary)
                                    Text(module.name)
                                        .font(.caption.monospaced())
                                    Spacer(minLength: 0)
                                    Text(module.isBuiltIn ? L10n.t("内置") : (module.isEnabled ? L10n.t("已启用") : L10n.t("未启用")))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                            }
                        }
                    }
                }
            }
        }
    }

    private var binCard: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(L10n.t("命令行入口（bin）"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button {
                        service.refreshShims()
                        refreshBinEntries()
                    } label: {
                        Label(L10n.t("重建命令链接"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    Button(L10n.t("在访达中显示")) {
                        NSWorkspace.shared.activateFileViewerSelecting([service.paths.binDirectory])
                    }
                    .controlSize(.small)
                }
                Text(service.paths.binDirectory.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if binEntries.isEmpty {
                    Text(L10n.t("bin 目录里还没有命令链接。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text(binEntries.joined(separator: " · "))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func refreshBinEntries() {
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(atPath: service.paths.binDirectory.path)) ?? []
        binEntries = entries.sorted()
    }

    private func loadPHPModules() async {
        guard let id = phpSelection,
              let installation = service.installation(id) else {
            phpModules = []
            return
        }
        phpLoading = true
        phpModules = await service.phpModules(for: installation)
        phpLoading = false
    }
}

// MARK: - 数据与目录

struct DevDataView: View {

    @ObservedObject var service: DevToolsService

    struct DirStat: Identifiable {
        let id: String
        let name: String
        let url: URL
        let bytes: Int64
        let files: Int
    }

    @State private var stats: [DirStat] = []
    @State private var scanning = false
    @State private var totalBytes: Int64 = 0

    init(service: DevToolsService = .shared) { self.service = service }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                summaryCard
                directoriesCard
            }
            .padding(24)
        }
        .task { await scan() }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("数据与目录"))
                    .font(.title2.bold())
                Text(L10n.t("查看开发者工具的数据目录占用，并快速在访达里打开各个目录。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                Task { await scan() }
            } label: {
                Label(L10n.t("重新统计"), systemImage: "arrow.clockwise")
            }
            .controlSize(.small)
            .disabled(scanning)
        }
    }

    private var summaryCard: some View {
        extraCard {
            HStack(alignment: .center, spacing: 12) {
                if scanning { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.t("数据根目录"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(service.paths.root.path)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 3) {
                    Text(L10n.t("总占用"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                        .font(.callout.weight(.semibold))
                }
                Button(L10n.t("在访达中显示")) {
                    NSWorkspace.shared.activateFileViewerSelecting([service.paths.root])
                }
                .controlSize(.small)
            }
        }
    }

    private var directoriesCard: some View {
        extraCard {
            VStack(alignment: .leading, spacing: 8) {
                if stats.isEmpty && !scanning {
                    Text(L10n.t("数据目录还没有内容。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(stats) { stat in
                        HStack(alignment: .center, spacing: 8) {
                            Image(systemName: "folder")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 16)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(stat.name)
                                    .font(.caption.weight(.medium))
                                Text(L10n.f("{0} 个文件", stat.files))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(ByteCountFormatter.string(fromByteCount: stat.bytes, countStyle: .file))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Button(L10n.t("打开")) {
                                NSWorkspace.shared.activateFileViewerSelecting([stat.url])
                            }
                            .controlSize(.mini)
                        }
                        .padding(.vertical, 3)
                        Divider()
                    }
                }
            }
        }
    }

    private func scan() async {
        scanning = true
        defer { scanning = false }
        let paths = service.paths
        let dirs: [(String, URL)] = [
            ("packages", paths.packagesDirectory),
            ("data", paths.dataDirectory),
            ("config", paths.configDirectory),
            ("logs", paths.logsDirectory),
            ("sites", paths.sitesDirectory),
            ("runtime", paths.runtimeDirectory),
            ("build", paths.buildDirectory),
            ("downloads", paths.downloadsDirectory),
            ("bin", paths.binDirectory),
        ]
        let computed = await Task.detached(priority: .utility) { () -> [(String, URL, Int64, Int)] in
            let fm = FileManager.default
            var output: [(String, URL, Int64, Int)] = []
            for (name, url) in dirs {
                guard fm.fileExists(atPath: url.path) else {
                    output.append((name, url, 0, 0))
                    continue
                }
                var bytes: Int64 = 0
                var files = 0
                if let enumerator = fm.enumerator(at: url,
                                                  includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                                  options: [.skipsHiddenFiles]) {
                    for case let fileURL as URL in enumerator {
                        let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                        if values?.isRegularFile == true {
                            files += 1
                            bytes += Int64(values?.fileSize ?? 0)
                        }
                    }
                }
                output.append((name, url, bytes, files))
            }
            return output
        }.value
        stats = computed.map { DirStat(id: $0.0, name: $0.0, url: $0.1, bytes: $0.2, files: $0.3) }
        totalBytes = stats.reduce(0) { $0 + $1.bytes }
    }
}
