//
//  DevToolsService.swift
//  Deep Sleep
//
//  开发者工具的总控（@MainActor ObservableObject）：
//    - 已安装列表 / 站点 / 设置 的读写与持久化；
//    - 安装、卸载、启动、停止、重启；
//    - 配置保存 / 恢复默认 / 原始文件覆盖；
//    - 日志读取与端口占用查询；
//    - 站点（域名、目录、Web 服务器、PHP、HTTPS 证书）与 /etc/hosts、~/.zshrc 托管区块；
//    - 80/443 端口转发（通过特权助手）。
//

import Foundation
import SwiftUI

// MARK: - PHP 模块

public struct PHPModuleStatus: Identifiable, Hashable, Sendable {
    public var name: String
    public var isBuiltIn: Bool
    public var isEnabled: Bool

    public var id: String { (isBuiltIn ? "builtin-" : "shared-") + name }

    public init(name: String, isBuiltIn: Bool, isEnabled: Bool) {
        self.name = name
        self.isBuiltIn = isBuiltIn
        self.isEnabled = isEnabled
    }
}

// MARK: - DevToolsService

@MainActor
public final class DevToolsService: ObservableObject {

    public static let shared = DevToolsService()

    // MARK: 发布状态

    @Published public private(set) var installations: [DevInstallation] = []
    @Published public internal(set) var sites: [DevSite] = []
    @Published public private(set) var settings: DevToolsSettings = DevToolsSettings()
    @Published public private(set) var states: [UUID: DevServiceState] = [:]
    @Published public private(set) var installProgress: [String: DevInstallProgress] = [:]
    @Published public private(set) var installErrors: [String: String] = [:]
    @Published public private(set) var installingKeys: Set<String> = []
    @Published public private(set) var cancellingKeys: Set<String> = []
    @Published public private(set) var hostsWarning: String?
    @Published public var lastError: String? {
        didSet {
            if lastError != oldValue, lastPortConflict != nil {
                lastPortConflict = nil
            }
        }
    }
    /// 最近一次端口占用错误的结构化占用者，供概览页在错误旁给出强制退出入口。
    @Published public private(set) var lastPortConflict: DevPortConflict?
    @Published public private(set) var adminerState: DevServiceState = DevServiceState(status: .stopped)
    @Published public private(set) var adminerVersion: String?
    @Published public private(set) var adminerError: String?
    @Published public private(set) var adminerInstalling = false
    @Published public private(set) var catalog: DevToolsCatalog
    @Published public private(set) var refreshingCatalog = false
    @Published public private(set) var catalogRefreshSummary: String?
    @Published public private(set) var catalogLastRefreshedAt: Date?
    /// 数据库账号或密码变化后递增，让数据库页重新读取「空密码 / 已设置密码」。
    @Published public private(set) var databaseAccountsRevision = 0

    private let adminerServiceID = UUID(uuidString: "DEEF0000-0000-4000-8000-00000000AD01")!
    private var adminerManager: DevAdminerManager { DevAdminerManager(paths: paths) }

    /// 运行日志出口，由应用层接到 SleepController；测试里不设置。
    /// 启动、停止、意外退出、安装成败都从这里走，用户打开运行日志能看到发生过什么。
    public var onLog: ((String, Bool) -> Void)?

    func log(_ text: String, isError: Bool = false) {
        onLog?(text, isError)
    }

    // MARK: 依赖

    let paths: DevToolsPaths
    private let store: DevToolsArchiveStoring
    let supervisor = DevToolsSupervisor()
    private let downloader: DevToolsDownloader
    private var installer: DevToolsInstaller
    let databaseAccounts: DevDatabaseAccountManager

    private var portForwards: [UUID: [(external: Int, internal: Int)]] = [:]
    private var installTasks: [String: Task<Void, Never>] = [:]
    /// 退出前在运行的服务 id；启动时按它恢复，stop 时移除，退出应用本身不清空。
    var desiredRunningServiceIDs: Set<UUID> = []
    private var adminerDesiredRunning = false
    private var didRestoreServices = false
    /// 直接监听（不经过助手转发）的 Web 服务器及其外部端口。
    private var directWebPorts: [UUID: Set<Int>] = [:]
    private var zshrcURL: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".zshrc") }

    // MARK: 初始化

    public init(paths: DevToolsPaths = .default(),
                store: DevToolsArchiveStoring? = nil,
                catalog: DevToolsCatalog = .shared,
                downloader: DevToolsDownloader = DevToolsDownloader(sdm: SDMDownloadService.shared),
                databaseCredentialStore: DevDatabaseCredentialStoring = DevDatabaseKeychainStore(),
                databaseAuthorizer: DevDatabaseAuthorizer? = nil) {
        self.paths = paths
        self.store = store ?? DevToolsPersistence(directory: paths.root)
        self.catalog = catalog
        self.downloader = downloader
        self.installer = DevToolsInstaller(paths: paths, downloader: downloader, catalog: catalog)
        let authorize: DevDatabaseAuthorizer = databaseAuthorizer ?? { reason in
            await BiometricAuth.authenticate(reason: reason)
        }
        self.databaseAccounts = DevDatabaseAccountManager(paths: paths,
                                                         credentialStore: databaseCredentialStore,
                                                         authorizer: authorize)
        let archive = self.store.load()
        self.installations = archive.installations
        self.sites = archive.sites
        self.settings = archive.settings
        self.desiredRunningServiceIDs = Set(archive.desiredRunningServiceIDs)
        self.adminerDesiredRunning = archive.adminerDesiredRunning
        for installation in archive.installations where !installation.kind.hasService {
            states[installation.id] = DevServiceState(status: .stopped)
        }
        self.adminerVersion = DevAdminerManager(paths: paths).installedVersion()
        // 上次刷新时间从用户目录里的目录文件读（generatedAt），没有就保持 nil（表示从未刷新过）。
        if let data = try? Data(contentsOf: DevToolsCatalog.userCatalogURL(paths: paths)),
           let file = try? JSONDecoder().decode(DevToolsCatalogFile.self, from: data),
           let stamp = file.generatedAt,
           let date = ISO8601DateFormatter().date(from: stamp) {
            self.catalogLastRefreshedAt = date
        }
        supervisor.onUnexpectedExit = { [weak self] id, code in
            guard let self else { return }
            let message = L10n.f("进程意外退出（退出码 {0}）", Int(code))
            if id == self.adminerServiceID {
                self.adminerState = DevServiceState(status: .stopped, lastError: message)
                self.updateAdminerDesiredRunning(false)
                self.log("开发者工具：Adminer 意外退出（退出码 \(code)）", isError: true)
                return
            }
            let name = self.installation(id)?.displayName ?? "服务"
            self.states[id] = DevServiceState(status: .stopped, lastError: message)
            self.desiredRunningServiceIDs.remove(id)
            self.persist()
            self.clearPortForwards(for: id)
            self.log("开发者工具：\(name) 意外退出（退出码 \(code)）", isError: true)
        }
        supervisor.privilegedStart = { id, launch in
            guard HelperInstaller.isInstalled else {
                throw DevToolsError.launchFailed(L10n.t("直接监听 80/443 需要先安装特权助手；请在「完全控制」里安装助手，或改回助手转发"))
            }
            guard let data = try? JSONEncoder().encode(launch.arguments),
                  let json = String(data: data, encoding: .utf8) else {
                throw DevToolsError.launchFailed(L10n.t("无法编码启动参数"))
            }
            let request = HelperRequest(command: .startPrivilegedServer, arguments: [
                "id": id.uuidString,
                "executable": launch.executable.path,
                "arguments": json,
                "workingDirectory": launch.workingDirectory.path,
                "logFile": launch.logFile.path
            ])
            let response = try await HelperClient.shared.send(request)
            guard response.success,
                  let pidText = response.payload["pid"],
                  let pid = Int32(pidText) else {
                throw DevToolsError.launchFailed(response.message.isEmpty ? L10n.t("特权助手启动失败") : response.message)
            }
            return pid
        }
        supervisor.privilegedStop = { id, grace in
            let request = HelperRequest(command: .stopPrivilegedServer,
                                        arguments: ["id": id.uuidString, "grace": "\(grace)"])
            _ = try? await HelperClient.shared.send(request)
        }
        supervisor.privilegedQuery = { id in
            do {
                let response = try await HelperClient.shared.send(
                    HelperRequest(command: .queryPrivilegedServer, arguments: ["id": id.uuidString]))
                if response.success {
                    return (response.payload["running"] == "1",
                            Int32(response.payload["exitCode"] ?? ""))
                }
                if response.message.contains("没有这个进程") { return (false, -1) }
                return nil
            } catch {
                return nil
            }
        }
    }

    // MARK: 存档

    func persist() {
        let archive = DevToolsArchive(installations: installations,
                                      sites: sites,
                                      settings: settings,
                                      desiredRunningServiceIDs: Array(desiredRunningServiceIDs)
                                          .sorted { $0.uuidString < $1.uuidString },
                                      adminerDesiredRunning: adminerDesiredRunning)
        do {
            try store.save(archive)
        } catch {
            lastError = error.localizedDescription
            lastPortConflict = nil
        }
    }

    public func reloadFromStore() {
        let archive = store.load()
        installations = archive.installations
        sites = archive.sites
        settings = archive.settings
        desiredRunningServiceIDs = Set(archive.desiredRunningServiceIDs)
        adminerDesiredRunning = archive.adminerDesiredRunning
    }

    // MARK: 版本目录刷新

    /// 从上游（GitHub Releases、官方索引、下载页）重新发现每个工具的最新版本，
    /// 更新内存里的目录、重建安装器，并把刷新结果写到 catalog.json。
    public func refreshCatalog() async {
        guard !refreshingCatalog else { return }
        refreshingCatalog = true
        defer { refreshingCatalog = false }
        let updater = DevToolsCatalogUpdater()
        let result = await updater.refresh(current: catalog.fileRepresentation)
        let newCatalog = DevToolsCatalog(entries: result.catalogFile.entries,
                                         sourceDescription: L10n.t("已从上游刷新"))
        catalog = newCatalog
        installer = DevToolsInstaller(paths: paths, downloader: downloader, catalog: newCatalog)
        catalogLastRefreshedAt = result.refreshedAt
        do {
            let directory = paths.root
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(result.catalogFile)
            try data.write(to: DevToolsCatalog.userCatalogURL(paths: paths), options: .atomic)
        } catch {
            lastError = L10n.f("刷新结果保存失败：{0}", error.localizedDescription)
            lastPortConflict = nil
        }
        if result.failedKinds.isEmpty {
            if result.addedReleases.isEmpty {
                catalogRefreshSummary = L10n.f("已刷新 {0} 个工具，版本已是最新", result.updatedKinds.count)
            } else {
                catalogRefreshSummary = L10n.f("已刷新 {0} 个工具，新增 {1} 个版本", result.updatedKinds.count, result.addedReleases.count)
            }
        } else {
            let failedNames = result.failedKinds.keys.map { $0.displayName }.sorted().joined(separator: "、")
            catalogRefreshSummary = L10n.f("已刷新 {0} 个工具，{1} 个失败：{2}",
                                           result.updatedKinds.count, result.failedKinds.count, failedNames)
        }
    }

    /// 自动刷新：开关开着且从未刷新过、或者距上次刷新超过间隔时刷新一次。
    /// 用户关闭自动刷新后，只有手动刷新按钮会触发目录更新。
    /// 返回是否真的发起了刷新。
    @discardableResult
    public func refreshCatalogIfStale(now: Date = Date()) async -> Bool {
        guard settings.autoRefreshCatalog else { return false }
        let interval = TimeInterval(DevToolsSettings.autoRefreshCatalogIntervalHours * 3600)
        if let last = catalogLastRefreshedAt, now.timeIntervalSince(last) < interval {
            return false
        }
        await refreshCatalog()
        return true
    }

    // MARK: 查询

    public func installation(_ id: UUID) -> DevInstallation? {
        installations.first { $0.id == id }
    }

    public func state(for id: UUID) -> DevServiceState {
        states[id] ?? DevServiceState(status: .stopped)
    }

    public func isRunning(_ id: UUID) -> Bool {
        state(for: id).status == .running
    }

    public func installedInstallations(of kind: DevToolKind) -> [DevInstallation] {
        installations.filter { $0.kind == kind }.sorted { $0.version.localizedStandardCompare($1.version) == .orderedDescending }
    }

    public func isInstalled(kind: DevToolKind, version: String) -> Bool {
        installations.contains { $0.kind == kind && $0.version == version }
    }

    public func installKey(_ kind: DevToolKind, _ version: String) -> String {
        "\(kind.rawValue)@\(version)"
    }

    public func resolvedConfig(for installation: DevInstallation) -> [String: DevConfigValue] {
        DevConfigValidation.resolvedValues(installation: installation, schema: DevToolSpec.schema(for: installation.kind))
    }

    public func runningCount() -> Int {
        let services = states.values.filter { $0.status == .running || $0.status == .starting }.count
        let adminer = (adminerState.status == .running || adminerState.status == .starting) ? 1 : 0
        return services + adminer
    }

    public func runningInstallations() -> [DevInstallation] {
        installations.filter { isRunning($0.id) }
    }

    // MARK: 安装 / 卸载

    /// 某版本某安装方式主归档的全部候选下载线路（按策略展开，未测速）。
    public func downloadRoutes(kind: DevToolKind, version: String, method: DevInstallMethod) -> [DevRouteCandidate] {
        guard method != .pythonVenv,
              let option = catalog.option(kind: kind, version: version, method: method),
              let part = option.parts.first else { return [] }
        let candidateOption = DevInstallOption(method: .prebuilt, fileName: part.fileName,
                                                archive: part.archive, sizeBytes: part.sizeBytes,
                                                sha256: part.sha256, md5: part.md5,
                                                urls: part.urls, stripRoot: part.stripRoot)
        return DevToolsRoutePlanner.candidates(option: candidateOption,
                                               policy: settings.downloadPolicy,
                                               customProxyPrefix: settings.customGitHubProxyPrefix.isEmpty ? nil : settings.customGitHubProxyPrefix)
    }

    /// 并行测速排序后的线路列表，第一条是推荐线路。没有一条可达时保持原顺序。
    public func rankedDownloadRoutes(kind: DevToolKind, version: String, method: DevInstallMethod) async -> [DevRouteCandidate] {
        let candidates = downloadRoutes(kind: kind, version: version, method: method)
        guard !candidates.isEmpty else { return [] }
        return await downloader.routeSelector.rankedCandidates(candidates, probeLimit: 8)
    }

    public func install(kind: DevToolKind, version: String, method: DevInstallMethod,
                        preferredRouteURL: URL? = nil) async {
        let key = installKey(kind, version)
        guard !installingKeys.contains(key) else { return }
        guard !isInstalled(kind: kind, version: version) else { return }
        installingKeys.insert(key)
        cancellingKeys.remove(key)
        await performInstall(kind: kind, version: version, method: method,
                             preferredRouteURL: preferredRouteURL,
                             phpExtensions: nil, sourceArguments: nil, key: key)
    }

    /// 从界面启动安装并把 Task 记录在服务里，便于之后取消。
    @discardableResult
    public func startInstall(kind: DevToolKind, version: String, method: DevInstallMethod,
                             preferredRouteURL: URL? = nil,
                             phpExtensions: [DevPHPExtension]? = nil,
                             sourceArguments: String? = nil) -> Task<Void, Never>? {
        let key = installKey(kind, version)
        guard !installingKeys.contains(key), !isInstalled(kind: kind, version: version) else { return nil }
        installingKeys.insert(key)
        cancellingKeys.remove(key)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performInstall(kind: kind, version: version, method: method,
                                      preferredRouteURL: preferredRouteURL,
                                      phpExtensions: phpExtensions,
                                      sourceArguments: sourceArguments, key: key)
        }
        installTasks[key] = task
        return task
    }

    /// 取消正在下载或安装的任务；下载器、解压与编译子进程会收到取消并清理临时文件。
    public func cancelInstall(kind: DevToolKind, version: String) {
        let key = installKey(kind, version)
        guard installingKeys.contains(key), !cancellingKeys.contains(key),
              let task = installTasks[key] else { return }
        cancellingKeys.insert(key)
        task.cancel()
    }

    private func performInstall(kind: DevToolKind, version: String, method: DevInstallMethod,
                                preferredRouteURL: URL?, phpExtensions: [DevPHPExtension]?,
                                sourceArguments: String?, key: String) async {
        defer {
            installingKeys.remove(key)
            cancellingKeys.remove(key)
            installProgress[key] = nil
            installTasks[key] = nil
        }
        installErrors[key] = nil
        installProgress[key] = DevInstallProgress(stage: .preparing, detail: "", fraction: 0)

        guard let option = catalog.option(kind: kind, version: version, method: method) else {
            installErrors[key] = L10n.f("目录里找不到 {0} {1} 的安装方式", kind.displayName, version)
            return
        }

        var pythonURL: URL?
        if method == .pythonVenv {
            if let python = installedInstallations(of: .python).first {
                pythonURL = paths.installationDirectory(for: python).appendingPathComponent("bin/python3")
            }
        }

        do {
            let installation = try await installer.install(
                kind: kind, version: version, option: option,
                policy: settings.downloadPolicy,
                customProxyPrefix: settings.customGitHubProxyPrefix.isEmpty ? nil : settings.customGitHubProxyPrefix,
                preferredRouteURL: preferredRouteURL,
                pythonExecutable: pythonURL,
                phpExtensions: phpExtensions,
                sourceArguments: sourceArguments
            ) { [weak self] progress in
                Task { @MainActor [weak self] in
                    guard let self, self.installingKeys.contains(key),
                          !self.cancellingKeys.contains(key) else { return }
                    self.installProgress[key] = progress
                }
            }
            if Task.isCancelled { throw DevToolsError.cancelled }
            installations.append(installation)
            states[installation.id] = DevServiceState(status: .stopped)
            persist()
            refreshShims()
            log("开发者工具：已安装 \(kind.displayName) \(version)（\(method.title)）")
        } catch {
            let cancelled = Task.isCancelled
                || error is CancellationError
                || (error as? DevToolsError) == .cancelled
            installErrors[key] = cancelled ? nil : error.localizedDescription
            if !cancelled {
                log("开发者工具：安装 \(kind.displayName) \(version) 失败：\(error.localizedDescription)", isError: true)
            }
        }
    }

    public func uninstall(_ id: UUID) async {
        guard let installation = installation(id) else { return }
        let name = installation.displayName
        await stop(id)
        let dir = paths.installationDirectory(for: installation)
        if FileManager.default.fileExists(atPath: dir.path) {
            // 删除走废纸篓，误删能捞回来。
            do {
                try FileManager.default.trashItem(at: dir, resultingItemURL: nil)
            } catch {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        installations.removeAll { $0.id == id }
        states[id] = nil
        persist()
        refreshShims()
        log("开发者工具：已卸载 \(name)")
    }

    // MARK: 配置

    public func updateConfig(id: UUID,
                             values: [String: DevConfigValue],
                             rawOverrides: [String: String]) throws {
        guard let index = installations.firstIndex(where: { $0.id == id }) else { return }
        let schema = DevToolSpec.schema(for: installations[index].kind)
        try DevConfigValidation.validate(values: values, schema: schema)
        installations[index].config = values
        installations[index].rawOverrides = rawOverrides
        persist()
    }

    public func resetConfig(id: UUID) {
        guard let index = installations.firstIndex(where: { $0.id == id }) else { return }
        let schema = DevToolSpec.schema(for: installations[index].kind)
        installations[index].config = schema.defaults()
        installations[index].rawOverrides = [:]
        persist()
    }

    // MARK: 全局设置

    public func updateSettings(_ transform: (inout DevToolsSettings) -> Void) {
        var copy = settings
        transform(&copy)
        let zshChanged = copy.zshBlockEnabled != settings.zshBlockEnabled
        settings = copy
        persist()
        if zshChanged { applyZshBlock() }
    }

    // MARK: zsh 托管区块

    public func applyZshBlock() {
        let fm = FileManager.default
        let existing = (try? String(contentsOf: zshrcURL, encoding: .utf8)) ?? ""
        let updated = DevToolsZshBlock.apply(to: existing,
                                             binDirectory: settings.zshBlockEnabled ? paths.binDirectory.path : nil)
        if updated != existing {
            try? fm.createDirectory(at: paths.root, withIntermediateDirectories: true)
            do {
                try updated.write(to: zshrcURL, atomically: true, encoding: .utf8)
            } catch {
                lastError = L10n.f("无法写入 ~/.zshrc：{0}", error.localizedDescription)
                lastPortConflict = nil
            }
        }
    }

    // MARK: PATH 软链接

    /// 在 DevTools/bin 下为每个工具的最新已安装版本创建命令软链接。
    public func refreshShims() {
        let fm = FileManager.default
        try? paths.ensureDirectories()
        let bin = paths.binDirectory
        // 只删除我们自己创建的软链接，不碰真实文件；PHP 的 bin/php 是包装脚本，
        // 即使不是软链接也归我们管（带固定标记的才删）。
        if let entries = try? fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil) {
            for entry in entries {
                let isLink = (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                if isLink { try? fm.removeItem(at: entry); continue }
                if entry.lastPathComponent == "php",
                   let contents = try? String(contentsOf: entry, encoding: .utf8),
                   contents.contains("DEEPSLEEP_PHP_WRAPPER") {
                    try? fm.removeItem(at: entry)
                }
            }
        }
        for kind in DevToolKind.allCases {
            guard let latest = installedInstallations(of: kind).first else { continue }
            let installDir = paths.installationDirectory(for: latest)
            if kind == .php {
                writePHPCliWrapper(installDirectory: installDir, version: latest.version)
                continue
            }
            for relative in DevToolSpec.exposedBinaries(for: kind) {
                let source = installDir.appendingPathComponent(relative)
                guard fm.fileExists(atPath: source.path) else { continue }
                let link = bin.appendingPathComponent(source.lastPathComponent)
                if fm.fileExists(atPath: link.path) { continue }
                try? fm.createSymbolicLink(at: link, withDestinationURL: source)
            }
        }
    }

    /// PHP CLI 的包装脚本与默认 php.ini：让 `DevTools/bin/php` 读 Deep Sleep 自己的
    /// 配置，不落到宿主 /usr/local/etc/php/php.ini（那里的旧指令会在每次调用时刷告警）。
    private func writePHPCliWrapper(installDirectory: URL, version: String) {
        let fm = FileManager.default
        let etc = installDirectory.appendingPathComponent("etc", isDirectory: true)
        let defaultIni = etc.appendingPathComponent("php.ini")
        try? fm.createDirectory(at: etc, withIntermediateDirectories: true)
        if !fm.fileExists(atPath: defaultIni.path) {
            try? DevToolSpec.defaultPHPIni().write(to: defaultIni, atomically: true, encoding: .utf8)
        }
        let binary = installDirectory.appendingPathComponent("bin/php")
        guard fm.isExecutableFile(atPath: binary.path) else { return }
        let configDir = paths.configDirectory(kind: .php, version: version)
        let wrapper = paths.binDirectory.appendingPathComponent("php")
        try? DevToolSpec.phpCLIWrapperScript(installDirectory: installDirectory,
                                             configDirectory: configDir)
            .write(to: wrapper, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: wrapper.path)
    }

    // MARK: 日志

    /// 读取 PHP 安装里的模块：静态编译进二进制的模块（只读）+ 安装目录里可动态加载的 .so 扩展。
    public func phpModules(for installation: DevInstallation) async -> [PHPModuleStatus] {
        guard installation.kind == .php else { return [] }
        let installDir = paths.installationDirectory(for: installation)
        let candidates = ["bin/php", "php"].map { installDir.appendingPathComponent($0) }
        guard let phpBinary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            return []
        }
        let result = await DevToolsProcessRunner.run(executable: phpBinary, arguments: ["-n", "-m"], timeout: 10)
        let builtIns = Self.parsePHPModuleOutput(result.output)
        let shared = Self.discoverSharedPHPExtensions(in: installDir).filter { !builtIns.contains($0) }
        let enabledList = (installation.config["phpEnabledExtensions"]?.stringValue ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let enabledSet = Set(enabledList)
        var modules = builtIns.sorted().map { PHPModuleStatus(name: $0, isBuiltIn: true, isEnabled: true) }
        modules += shared.sorted().map { PHPModuleStatus(name: $0, isBuiltIn: false, isEnabled: enabledSet.contains($0)) }
        return modules
    }

    private static func parsePHPModuleOutput(_ output: String) -> Set<String> {
        var modules = Set<String>()
        var inList = false
        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "[PHP Modules]" { inList = true; continue }
            if inList && line.hasPrefix("[") { break }
            guard inList, !line.isEmpty else { continue }
            modules.insert(line)
        }
        return modules
    }

    private static func discoverSharedPHPExtensions(in installDir: URL) -> [String] {
        let manager = FileManager.default
        var found = Set<String>()
        for root in [installDir.appendingPathComponent("lib/php/extensions"),
                     installDir.appendingPathComponent("lib/php/modules")] {
            guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                      options: [.skipsHiddenFiles], errorHandler: nil) else { continue }
            for case let url as URL in enumerator where url.pathExtension == "so" {
                let name = url.deletingPathExtension().lastPathComponent
                if !name.isEmpty { found.insert(name) }
            }
        }
        return Array(found)
    }

    public func logFileURL(for id: UUID) -> URL? {
        guard let installation = installation(id) else { return nil }
        let dir = paths.logsDirectory(kind: installation.kind, version: installation.version)
        if let plan = try? DevToolsLaunchPlans.plan(
            for: installation, paths: paths,
            context: DevSpecContext(sitesRoot: paths.sitesDirectory)) {
            return plan.logFile
        }
        let candidates = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return candidates.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }.first
    }

    public func readLog(for id: UUID, maxBytes: Int = 64 * 1024) -> String {
        guard let url = logFileURL(for: id) else { return "" }
        return readLogFile(at: url, maxBytes: maxBytes)
    }

    /// 源码编译 / Python 安装的构建日志文件位置（不存在时也可以给出路径，好让 UI 判断）。
    public func buildLogFileURL(kind: DevToolKind, version: String) -> URL {
        paths.logsDirectory.appendingPathComponent("build-\(kind.rawValue)-\(DevToolPathSanitizer.safeComponent(version)).log")
    }

    /// 读日志文件的尾部。只取最后 maxBytes 字节；从半个 UTF-8 字符中间开始时，
    /// 丢掉开头那几个续字节，避免第一行出现替换字符。
    public func readLogFile(at url: URL, maxBytes: Int = 64 * 1024) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        var data = (try? handle.readToEnd()) ?? Data()
        if start > 0 {
            var drop = 0
            while drop < data.count, (data[data.startIndex + drop] & 0xC0) == 0x80 {
                drop += 1
            }
            if drop > 0 { data = data.dropFirst(drop) }
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: 端口占用

    /// 端口占用者（带 PID 的结构化版本）。同一 PID 在 IPv4 / IPv6 或 UDP / TCP
    /// 上有多个套接字时只保留一条。LsofService.port 已只返回本地监听端点。
    public func occupyingOccupants(port: Int) async -> [DevPortOccupant] {
        do {
            let entries = try await LsofService.port(port)
            var seen = Set<Int32>()
            var result: [DevPortOccupant] = []
            for entry in entries {
                let pid = Int32(entry.pid)
                guard seen.insert(pid).inserted else { continue }
                result.append(DevPortOccupant(pid: pid,
                                              name: entry.command,
                                              user: entry.user,
                                              port: port))
            }
            // lsof 只列持有监听套接字的 worker；Master（可能以 root 运行）会由
            // 「worker 的 parentPID」反查出来并一起返回，否则只杀 worker 会被立刻拉起。
            let expanded = DevProcessTree.expandedOccupants(result, port: port)
            return expanded.isEmpty ? result : expanded
        } catch {
            return []
        }
    }

    public func occupyingProcesses(port: Int) async -> [String] {
        await occupyingOccupants(port: port).map(\.summary)
    }

    /// 从启动错误里取出端口占用信息（只有端口冲突才有占用者）。
    private func portConflict(from error: Error) -> DevPortConflict? {
        guard case let DevToolsError.portInUse(port, _, occupants) = error,
              !occupants.isEmpty else { return nil }
        return DevPortConflict(port: port, occupants: occupants)
    }

    /// 用户通过「强制退出」结束了占用者：清掉对应服务 / Adminer / 概览上的
    /// 端口占用错误，避免端口已经空出来还一直显示旧报错和旧按钮。
    public func resolvePortConflict(_ conflict: DevPortConflict) {
        if lastPortConflict == conflict {
            lastPortConflict = nil
            lastError = nil
        }
        for (id, state) in states where state.portConflict == conflict {
            states[id] = DevServiceState(status: state.status,
                                         pid: state.pid,
                                         startedAt: state.startedAt,
                                         lastError: nil,
                                         portConflict: nil)
        }
        if adminerState.portConflict == conflict {
            adminerState = DevServiceState(status: adminerState.status,
                                            pid: adminerState.pid,
                                            startedAt: adminerState.startedAt,
                                            lastError: nil,
                                            portConflict: nil)
            if adminerError != nil { adminerError = nil }
        }
    }

    /// 诊断修复结束端口占用后，按端口清掉各服务 / Adminer / 概览上的旧报错。
    func clearPortConflictState(port: Int) {
        if lastPortConflict?.port == port {
            lastPortConflict = nil
            lastError = nil
        }
        for (id, state) in states where state.portConflict?.port == port {
            states[id] = DevServiceState(status: state.status,
                                         pid: state.pid,
                                         startedAt: state.startedAt,
                                         lastError: nil,
                                         portConflict: nil)
        }
        if adminerState.portConflict?.port == port {
            adminerState = DevServiceState(status: adminerState.status,
                                            pid: adminerState.pid,
                                            startedAt: adminerState.startedAt,
                                            lastError: nil,
                                            portConflict: nil)
            if adminerError != nil { adminerError = nil }
        }
    }

    // MARK: 服务启停

    public func start(_ id: UUID) async {
        guard let installation = installation(id) else { return }
        guard installation.kind.hasService else {
            lastError = L10n.f("{0} 是运行时，没有可以启动的服务", installation.kind.displayName)
            lastPortConflict = nil
            return
        }
        guard state(for: id).status != .running, state(for: id).status != .starting else { return }
        lastError = nil
        lastPortConflict = nil
        states[id] = DevServiceState(status: .starting)
        desiredRunningServiceIDs.insert(id)
        persist()
        do {
            var updated = installation
            let schema = DevToolSpec.schema(for: updated.kind)
            let values = DevConfigValidation.resolvedValues(installation: updated, schema: schema)
            try DevConfigValidation.validate(values: values, schema: schema)

            // 目录
            let dataDir = paths.dataDirectory(kind: updated.kind, version: updated.version)
            let configDir = paths.configDirectory(kind: updated.kind, version: updated.version)
            let logDir = paths.logsDirectory(kind: updated.kind, version: updated.version)
            let runtimeDir = paths.runtimeDirectory(kind: updated.kind, version: updated.version)
            for dir in [dataDir, configDir, logDir, runtimeDir, paths.sitesDirectory] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            // PostgreSQL 要求数据目录权限为 0700 或 0750，否则 postgres 启动即报
            // invalid permissions；应用创建目录的默认权限是 0755，必须显式收紧。
            try DevToolsDataDirectoryPolicy.enforce(for: updated.kind, dataDirectory: dataDir)

            // 数据目录为空但标记仍是 initialised 时（例如目录被清空后重试），
            // 要重新跑 initdb，否则 postgres 找不到 PG_VERSION 还是起不来。
            if updated.kind == .postgres, updated.initialised,
               DevToolsDataDirectoryPolicy.needsPostgresInitialization(dataDirectory: dataDir) {
                updated.initialised = false
                if let index = installations.firstIndex(where: { $0.id == id }) {
                    installations[index].initialised = false
                    persist()
                }
            }

            // 端口占用检查：Web 服务器查实际监听的内部端口，其它服务查配置里的端口
            let forwarding = try await planForwarding(for: updated, values: values)
            let ports: [Int]
            if isWebServer(updated.kind) {
                ports = Array(Set(forwarding.portMap.values)).sorted()
            } else {
                ports = schema.fields.compactMap { field -> Int? in
                    guard case .port = field.type else { return nil }
                    return values[field.key]?.intValue
                }
            }
            for port in ports {
                let occupants = await occupyingOccupants(port: port)
                if !occupants.isEmpty {
                    let conflict = DevPortConflict(port: port, occupants: occupants)
                    throw DevToolsError.portInUse(port: port,
                                                  details: conflict.details,
                                                  occupants: occupants)
                }
            }

            // 首次初始化（initdb / mysql --initialize）
            if !updated.initialised {
                let steps = try DevToolSpec.initSteps(for: updated, paths: paths, values: values)
                for step in steps {
                    let result = await DevToolsProcessRunner.run(executable: step.executable,
                                                                 arguments: step.arguments,
                                                                 workingDirectory: step.workingDirectory,
                                                                 environment: step.environment,
                                                                 timeout: 600,
                                                                 logFile: step.logFile,
                                                                 appendLog: true)
                    if result.cancelled { throw DevToolsError.cancelled }
                    guard result.succeeded else {
                        throw DevToolsError.buildFailed(L10n.f("初始化失败（{0} 退出码 {1}），详情见 {2}",
                                                               step.executable.lastPathComponent,
                                                               Int(result.status),
                                                               step.logFile.path))
                    }
                }
                updated.initialised = true
                if let index = installations.firstIndex(where: { $0.id == id }) {
                    installations[index].initialised = true
                    persist()
                }
            }

            // 生成启动计划（含站点配置）
            let context = try await makeSpecContext(for: updated, forwarding: forwarding)
            let plan = try DevToolsLaunchPlans.plan(for: updated, paths: paths, context: context)

            // 写配置文件（原始覆盖优先）
            let configDirForKind = paths.configDirectory(kind: updated.kind, version: updated.version)
            let sitesConfigDir = configDirForKind.appendingPathComponent("sites", isDirectory: true)
            if FileManager.default.fileExists(atPath: sitesConfigDir.path) {
                let stale = (try? FileManager.default.contentsOfDirectory(at: sitesConfigDir, includingPropertiesForKeys: nil)) ?? []
                for item in stale { try? FileManager.default.removeItem(at: item) }
            }
            for file in plan.configFiles {
                let content = updated.rawOverrides[file.relativePath] ?? file.content
                let target = configDirForKind.appendingPathComponent(file.relativePath)
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(content.utf8).write(to: target, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: file.mode], ofItemAtPath: target.path)
            }

            let launch = DevProcessLaunch(executable: plan.executable,
                                          arguments: plan.arguments,
                                          environment: plan.environment,
                                          workingDirectory: plan.workingDirectory,
                                          logFile: plan.logFile,
                                          readiness: plan.readiness,
                                          requiresPrivilegedServer: forwarding.requiresRoot)
            let pid = try await supervisor.start(id: id, label: updated.displayName, launch: launch)
            states[id] = DevServiceState(status: .running, pid: pid, startedAt: Date())
            log("开发者工具：\(updated.displayName) 已启动（PID \(pid)）")

            if forwarding.directListen {
                directWebPorts[id] = Set(forwarding.portMap.values)
            }
            if !forwarding.rules.isEmpty {
                portForwards[id] = forwarding.rules
                try await applyPortForwards()
            }
        } catch {
            let conflict = portConflict(from: error)
            states[id] = DevServiceState(status: .stopped,
                                         lastError: error.localizedDescription,
                                         portConflict: conflict)
            desiredRunningServiceIDs.remove(id)
            persist()
            lastError = error.localizedDescription
            lastPortConflict = conflict
            log("开发者工具：\(installation.displayName) 启动失败：\(error.localizedDescription)", isError: true)
        }
    }

    public func stop(_ id: UUID) async {
        guard let installation = installation(id) else { return }
        let wasActive = state(for: id).status == .running || state(for: id).status == .starting
        if wasActive {
            states[id] = DevServiceState(status: .stopping)
        }
        await supervisor.stop(id: id)
        states[id] = DevServiceState(status: .stopped)
        desiredRunningServiceIDs.remove(id)
        persist()
        directWebPorts.removeValue(forKey: id)
        if portForwards.removeValue(forKey: id) != nil {
            try? await applyPortForwards()
        }
        if wasActive {
            log("开发者工具：\(installation.displayName) 已停止")
        }
    }

    public func restart(_ id: UUID) async {
        await stop(id)
        await start(id)
    }

    public func stopAllForExit() async {
        await supervisor.stopAll()
        for id in states.keys { states[id] = DevServiceState(status: .stopped) }
        adminerState = DevServiceState(status: .stopped)
        portForwards.removeAll()
        directWebPorts.removeAll()
        try? await applyPortForwards()
    }

    /// 应用启动时恢复上次退出前处于运行状态的服务（包括 Adminer）。
    /// 用户退出前手动停止的服务不会启动；退出应用本身只停进程、不清这里记录的状态。
    public func restoreServicesAfterLaunch() async {
        guard !didRestoreServices else { return }
        didRestoreServices = true
        let targetIDs = DevToolsRestorePlan.serviceIDsToRestore(desiredIDs: desiredRunningServiceIDs,
                                                                installations: installations)
        let targets = installations.filter { targetIDs.contains($0.id) }
        guard !targets.isEmpty || adminerDesiredRunning else { return }
        await waitForHelperIfNeeded(before: targets)
        for installation in targets where desiredRunningServiceIDs.contains(installation.id) {
            await start(installation.id)
        }
        if adminerDesiredRunning {
            await startAdminer()
        }
    }

    /// Web 服务器经助手转发 80/443 时需要助手已就绪，冷启动等一会儿。
    private func waitForHelperIfNeeded(before targets: [DevInstallation]) async {
        guard targets.contains(where: { isWebServer($0.kind) }),
              HelperInstaller.isInstalled else { return }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let probe = await HelperClient.shared.probe()
            if probe.reachable { return }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    private func updateAdminerDesiredRunning(_ running: Bool) {
        guard adminerDesiredRunning != running else { return }
        adminerDesiredRunning = running
        persist()
    }

    private func clearPortForwards(for id: UUID) {
        directWebPorts.removeValue(forKey: id)
        if portForwards.removeValue(forKey: id) != nil {
            Task { try? await self.applyPortForwards() }
        }
    }

    // MARK: 80/443 端口转发

    struct ForwardingPlan {
        var rules: [(external: Int, internal: Int)]
        var portMap: [Int: Int]
        var directListen: Bool = false
        var requiresRoot: Bool = false
    }

    func isWebServer(_ kind: DevToolKind) -> Bool {
        kind == .nginx || kind == .caddy || kind == .apache
    }

    /// 计算这个 Web 服务器（含各站点的自定义端口）用到的外部端口，以及 80/443 等低端口到高端口的映射。
    func planForwarding(for installation: DevInstallation,
                                values: [String: DevConfigValue]) async throws -> ForwardingPlan {
        guard isWebServer(installation.kind) else { return ForwardingPlan(rules: [], portMap: [:]) }
        let reader = DevConfigReader(values)
        let defaultHTTP = reader.int("httpPort", 80)
        let defaultHTTPS = reader.int("httpsPort", 443)
        let mySites = sites.filter { $0.serverInstallationID == installation.id }

        var externals = Set<Int>()
        if mySites.isEmpty {
            externals.insert(defaultHTTP)
        } else {
            for site in mySites {
                if site.protocolMode.servesHTTP { externals.insert(site.httpPort ?? defaultHTTP) }
                if site.protocolMode.servesHTTPS { externals.insert(site.httpsPort ?? defaultHTTPS) }
            }
        }
        for port in externals where !DevToolPathSanitizer.isValidPort(port) {
            throw DevToolsError.validation([L10n.f("端口 {0} 不在 1–65535 范围内", port)])
        }

        // nginx 直接监听：不经过助手转发，低端口由特权助手以 root 启动 nginx 绑定。
        let directMode = installation.kind == .nginx && reader.string("listenMode", "helperForward") == "direct"
        if directMode {
            guard HelperInstaller.isInstalled else {
                throw DevToolsError.unsupported(L10n.t("直接监听 80/443 需要先安装特权助手；请在「完全控制」里安装助手，或改回助手转发"))
            }
            for (otherID, otherRules) in portForwards where otherID != installation.id {
                if let rule = otherRules.first(where: { externals.contains($0.external) }) {
                    let otherName = self.installation(otherID)?.displayName ?? L10n.t("另一个 Web 服务器")
                    throw DevToolsError.portInUse(port: rule.external, details: otherName)
                }
            }
            for (otherID, ports) in directWebPorts where otherID != installation.id {
                if let conflict = ports.intersection(externals).sorted().first {
                    let otherName = self.installation(otherID)?.displayName ?? L10n.t("另一个 Web 服务器")
                    throw DevToolsError.portInUse(port: conflict, details: otherName)
                }
            }
            var directMap: [Int: Int] = [:]
            for port in externals { directMap[port] = port }
            return ForwardingPlan(rules: [], portMap: directMap,
                                  directListen: true,
                                  requiresRoot: externals.contains { $0 < 1024 })
        }

        var portMap: [Int: Int] = [:]
        var usedInternal = Set<Int>()
        for port in externals where port >= 1024 {
            portMap[port] = port
            usedInternal.insert(port)
        }
        let helperReady = HelperInstaller.isInstalled
        let activeInternal = Dictionary(
            (portForwards[installation.id] ?? []).map { ($0.external, $0.internal) },
            uniquingKeysWith: { _, latest in latest })
        var rules: [(external: Int, internal: Int)] = []
        // 其它运行中的 Web 服务器已占用的内部端口也算占用，不能把新服务映射过去。
        var occupiedInternal = Set<Int>()
        for (otherID, otherRules) in portForwards where otherID != installation.id {
            for rule in otherRules {
                occupiedInternal.insert(rule.internal)
            }
        }
        for port in externals.sorted() where port < 1024 {
            guard helperReady else {
                throw DevToolsError.unsupported(L10n.f("端口 {0} 需要管理员权限：请先在「完全控制」安装助手，或把端口改到 1024 以上", port))
            }
            // 正在运行的服务器已经有一条生效的转发规则时沿用它的内部端口。
            // 不能重新做占用探测：服务器自己的 worker 正监听着那个端口，探测会把
            // 它当成“被占用”，于是诊断算出一个不同的端口，既误报配置漂移，
            // 又拿没在监听的候选端口去检查“是否在监听”。
            if let active = DevToolsPortPlanner.reusableInternalPort(active: activeInternal[port],
                                                                    used: usedInternal,
                                                                    externals: externals) {
                portMap[port] = active
                usedInternal.insert(active)
                rules.append((port, active))
                continue
            }
            // 候选内部端口被别的程序占用时（比如 8080 被本机其它服务监听了），
            // 顺延到下一个空闲端口；不能因为 8080 被占就让用户配置的 80 端口起不来。
            var candidate: Int?
            while true {
                guard let next = DevToolsPortPlanner.internalPort(external: port,
                                                                    used: usedInternal,
                                                                    externals: externals,
                                                                    occupied: occupiedInternal) else {
                    throw DevToolsError.portInUse(port: port, details: L10n.t("找不到可用的内部转发端口"))
                }
                if await occupyingOccupants(port: next).isEmpty {
                    candidate = next
                    break
                }
                occupiedInternal.insert(next)
            }
            guard let candidate else {
                throw DevToolsError.portInUse(port: port, details: L10n.t("找不到可用的内部转发端口"))
            }
            portMap[port] = candidate
            usedInternal.insert(candidate)
            rules.append((port, candidate))
        }
        // 其它正在运行的 Web 服务器不能占同一个外部端口
        for (otherID, otherRules) in portForwards where otherID != installation.id {
            for rule in rules where otherRules.contains(where: { $0.external == rule.external }) {
                let otherName = self.installation(otherID)?.displayName ?? L10n.t("另一个 Web 服务器")
                throw DevToolsError.portInUse(port: rule.external, details: otherName)
            }
        }
        for (otherID, ports) in directWebPorts where otherID != installation.id {
            if let rule = rules.first(where: { ports.contains($0.external) }) {
                let otherName = self.installation(otherID)?.displayName ?? L10n.t("另一个 Web 服务器")
                throw DevToolsError.portInUse(port: rule.external, details: otherName)
            }
        }
        return ForwardingPlan(rules: rules, portMap: portMap)
    }

    /// 把所有运行中的 Web 服务器需要的转发一次性发给助手；没有规则就清空。
    private func applyPortForwards() async throws {
        var merged: [String] = []
        var seen = Set<Int>()
        for rules in portForwards.values {
            for rule in rules where !seen.contains(rule.external) {
                seen.insert(rule.external)
                merged.append("\(rule.external)=\(rule.internal)")
            }
        }
        let request = HelperRequest(command: .setPortForwards,
                                    arguments: ["rules": merged.joined(separator: ",")])
        do {
            _ = try await HelperClient.shared.send(request)
        } catch {
            // 助手没装/断开时，端口转发不可用；服务本身仍可能跑在高端口。
            lastError = L10n.f("端口转发设置失败：{0}", error.localizedDescription)
            lastPortConflict = nil
        }
    }

    // MARK: 启动计划上下文（站点 + 证书 + PHP）

    func makeSpecContext(for installation: DevInstallation,
                                 forwarding: ForwardingPlan) async throws -> DevSpecContext {
        var context = DevSpecContext(sites: [], siteCertificates: [:], phpFPMEndpoint: nil,
                                     phpEndpointBySite: [:], sitesRoot: paths.sitesDirectory,
                                     portMap: forwarding.portMap,
                                     directListen: forwarding.directListen,
                                     postgresPasswordRequired: installation.kind == .postgres
                                         && databaseAccounts.hasRootPassword(for: installation.id))
        guard isWebServer(installation.kind) else { return context }

        let mySites = sites.filter { $0.serverInstallationID == installation.id }
        context.sites = mySites

        // 每个 PHP 站点各自的 PHP-FPM 端点
        for site in mySites where site.siteType == .php {
            guard let phpID = site.phpInstallationID,
                  let phpInstallation = self.installation(phpID) else {
                throw DevToolsError.configError(L10n.f("站点 {0} 是 PHP 网站，但没有选择 PHP 版本", site.domain))
            }
            let values = resolvedConfig(for: phpInstallation)
            let reader = DevConfigReader(values)
            let bind = reader.string("bind", "127.0.0.1")
            let port = reader.int("port", 9000)
            context.phpEndpointBySite[site.id] = "\(bind == "0.0.0.0" ? "127.0.0.1" : bind):\(port)"
        }
        if context.phpFPMEndpoint == nil {
            context.phpFPMEndpoint = context.phpEndpointBySite.values.first
        }

        // HTTPS 证书文件
        let certDir = paths.configDirectory(kind: installation.kind, version: installation.version)
            .appendingPathComponent("certs", isDirectory: true)
        try? FileManager.default.createDirectory(at: certDir, withIntermediateDirectories: true)
        for site in mySites where site.protocolMode.servesHTTPS {
            guard let certID = site.certificateID else {
                throw DevToolsError.configError(L10n.f("站点 {0} 启用了 HTTPS 但没有选择证书", site.domain))
            }
            let pem: String
            do {
                pem = try CertificateService.shared.exportCertificatePEM(id: certID, includePrivateKey: true)
            } catch {
                throw DevToolsError.configError(
                    L10n.f("站点 {0} 的证书读取失败：{1}", site.domain, error.localizedDescription))
            }
            let parts = DevToolsPEM.split(pem)
            guard let certPEM = parts.certificate, let keyPEM = parts.privateKey else {
                throw DevToolsError.configError(L10n.f("站点 {0} 的证书文件不完整", site.domain))
            }
            let certURL = certDir.appendingPathComponent("\(site.id.uuidString).crt")
            let keyURL = certDir.appendingPathComponent("\(site.id.uuidString).key")
            try? Data(certPEM.utf8).write(to: certURL, options: .atomic)
            try? Data(keyPEM.utf8).write(to: keyURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
            context.siteCertificates[site.id] = DevSiteCertificateFiles(certificatePath: certURL.path,
                                                                      privateKeyPath: keyURL.path)
        }
        return context
    }

    // MARK: 站点

    /// 证书中心里可选的 TLS 证书（供站点选择）。
    public func selectableCertificates() -> [(id: UUID, name: String, commonName: String)] {
        let service = CertificateService.shared
        service.loadIfNeeded()
        return service.certificates
            .filter { $0.purpose == .tlsServer }
            .map { (id: $0.id, name: $0.name, commonName: $0.subject.commonName) }
    }

    public func addSite(_ site: DevSite) async throws -> DevSite {
        var cleaned = try await validatedSite(site, existingID: nil)
        cleaned.createdAt = Date()
        sites.append(cleaned)
        persist()
        do { try await syncHostsEntries() } catch { hostsWarning = error.localizedDescription }
        await reloadWebServerIfRunning(cleaned.serverInstallationID)
        return cleaned
    }

    public func updateSite(_ site: DevSite) async throws {
        guard let index = sites.firstIndex(where: { $0.id == site.id }) else { return }
        let cleaned = try await validatedSite(site, existingID: site.id)
        let oldServer = sites[index].serverInstallationID
        sites[index] = cleaned
        persist()
        do { try await syncHostsEntries() } catch { hostsWarning = error.localizedDescription }
        await reloadWebServerIfRunning(oldServer)
        if cleaned.serverInstallationID != oldServer {
            await reloadWebServerIfRunning(cleaned.serverInstallationID)
        }
    }

    public func deleteSite(_ id: UUID) async {
        guard let site = sites.first(where: { $0.id == id }) else { return }
        sites.removeAll { $0.id == id }
        persist()
        do { try await syncHostsEntries() } catch { hostsWarning = error.localizedDescription }
        await reloadWebServerIfRunning(site.serverInstallationID)
    }

    private func reloadWebServerIfRunning(_ serverID: UUID) async {
        guard isRunning(serverID) else { return }
        await restart(serverID)
    }

    /// 某张站点证书续期后调用：使用它的站点所在 Web 服务器如果在运行就重启，
    /// 让重新导出的证书文件真正生效（不然旧进程中还是过期的那张）。
    public func refreshRunningWebServers(usingCertificate id: UUID) async {
        let serverIDs = Set(sites
            .filter { $0.certificateID == id && $0.protocolMode.servesHTTPS }
            .map(\.serverInstallationID))
        for serverID in serverIDs {
            guard isRunning(serverID) else { continue }
            let name = installation(serverID)?.displayName ?? L10n.t("Web 服务器")
            log("开发者工具：证书已续期，重新加载 \(name)")
            await reloadWebServerIfRunning(serverID)
        }
    }

    /// 校验并补全站点（域名、目录、类型字段、端口、正则、证书）。
    private func validatedSite(_ input: DevSite, existingID: UUID?) async throws -> DevSite {
        var site = input
        var issues: [String] = []
        site.name = site.name.trimmingCharacters(in: .whitespacesAndNewlines)
        site.domain = site.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard DevToolPathSanitizer.isValidDomain(site.domain) else {
            throw DevToolsError.validation([L10n.t("域名格式不正确，例如 myapp.test 或 demo.deepsleep.host")])
        }
        guard !sites.contains(where: { $0.id != existingID && $0.domain == site.domain }) else {
            throw DevToolsError.validation([L10n.f("域名 {0} 已经被其它站点使用", site.domain)])
        }
        if site.name.isEmpty { site.name = site.domain }
        guard let server = installation(site.serverInstallationID), isWebServer(server.kind) else {
            throw DevToolsError.validation([L10n.t("请选择已安装的 Nginx、Caddy 或 Apache")])
        }
        if let httpPort = site.httpPort, !DevToolPathSanitizer.isValidPort(httpPort) {
            issues.append(L10n.t("HTTP 端口必须是 1–65535 之间的数字"))
        }
        if let httpsPort = site.httpsPort, !DevToolPathSanitizer.isValidPort(httpsPort) {
            issues.append(L10n.t("HTTPS 端口必须是 1–65535 之间的数字"))
        }
        switch site.siteType {
        case .staticSite, .php:
            let root = (site.documentRoot as NSString).expandingTildeInPath
            if root.isEmpty {
                issues.append(L10n.t("站点目录不能为空"))
            } else {
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: root, isDirectory: &isDir) {
                    if !isDir.boolValue { issues.append(L10n.t("站点目录不是文件夹")) }
                } else {
                    do {
                        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
                    } catch {
                        issues.append(L10n.f("无法创建站点目录：{0}", error.localizedDescription))
                    }
                }
                site.documentRoot = root
            }
            if site.siteType == .php {
                guard let phpID = site.phpInstallationID, let php = installation(phpID), php.kind == .php else {
                    issues.append(L10n.t("PHP 网站需要选择已安装的 PHP 版本"))
                    break
                }
            }

        case .reverseProxy:
            let upstream = (site.upstreamURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !(upstream.hasPrefix("http://") || upstream.hasPrefix("https://")) || URL(string: upstream)?.host == nil {
                issues.append(L10n.t("反向代理需要填写以 http:// 或 https:// 开头的目标地址"))
            }
            site.upstreamURL = upstream
            site.documentRoot = ""

        case .redirect:
            let target = (site.redirectTarget ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if target.isEmpty || !(target.hasPrefix("http://") || target.hasPrefix("https://") || target.hasPrefix("/")) {
                issues.append(L10n.t("重定向需要填写目标地址（http://… 或 /path）"))
            }
            site.redirectTarget = target
            if site.redirectStatus != 301 && site.redirectStatus != 302 { site.redirectStatus = 301 }
            site.documentRoot = ""
        }

        // rewrite 规则：选了规则文件时由文件提供规则，旧站点保留自定义规则
        if let fileID = site.rewriteRuleFileID {
            if let file = DevRewriteRuleFiles.builtIn.first(where: { $0.id == fileID }) {
                site.rewriteRules = file.makeRules()
            } else {
                issues.append(L10n.t("找不到所选的重写规则文件，请重新选择"))
            }
        }
        for (index, rule) in site.rewriteRules.enumerated() {
            let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            if rule.enabled && pattern.isEmpty {
                issues.append(L10n.f("第 {0} 条重写规则缺少匹配正则", index + 1))
                continue
            }
            if !pattern.isEmpty, (try? NSRegularExpression(pattern: pattern)) == nil {
                issues.append(L10n.f("第 {0} 条重写规则的正则表达式无效", index + 1))
            }
            if rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(L10n.f("第 {0} 条重写规则缺少替换内容", index + 1))
            }
        }

        // CORS
        if site.cors.mode == .list {
            let origins = site.cors.origins
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if origins.isEmpty {
                issues.append(L10n.t("允许指定来源时至少填写一个来源"))
            }
        }

        // 手动配置
        if site.manualConfig && (site.rawConfig ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            issues.append(L10n.t("手动配置模式下需要填写配置内容"))
        }

        guard issues.isEmpty else { throw DevToolsError.validation(issues) }

        // 证书
        if site.protocolMode.servesHTTPS {
            if site.certificateMode == .custom {
                guard let certID = site.certificateID,
                      selectableCertificates().contains(where: { $0.id == certID }) else {
                    throw DevToolsError.validation([L10n.t("请选择一张已签发的 TLS 证书，或改为自动签发自签名证书")])
                }
                site.certificateCAID = nil
            } else {
                let previous = existingID.flatMap { id in sites.first(where: { $0.id == id }) }
                let previousDomain = previous?.domain
                let previousCA = previous?.certificateCAID
                if let caID = site.certificateCAID {
                    let certService = CertificateService.shared
                    certService.loadIfNeeded()
                    guard let ca = certService.authorities.first(where: { $0.id == caID }) else {
                        throw DevToolsError.validation([L10n.t("找不到所选的 CA，请重新选择")])
                    }
                    if let reason = certService.signingUnavailableReason(for: ca) {
                        throw DevToolsError.validation([reason])
                    }
                }
                if site.certificateID == nil
                    || previousDomain != site.domain
                    || previousCA != site.certificateCAID
                    || !selectableCertificates().contains(where: { $0.id == site.certificateID }) {
                    let issued = try await ensureTLSCertificate(domain: site.domain, caID: site.certificateCAID)
                    site.certificateID = issued.certificateID
                }
            }
        } else {
            site.certificateMode = .automatic
            site.certificateCAID = nil
            site.certificateID = nil
        }
        return site
    }

    /// 可用来给站点自动签发证书的 CA（只列有效、带私钥的）。
    public func selectableAuthorities() -> [(id: UUID, title: String)] {
        let service = CertificateService.shared
        service.loadIfNeeded()
        return service.authorities.compactMap { authority in
            guard service.signingUnavailableReason(for: authority) == nil else { return nil }
            return (authority.id, "\(authority.displayName)（\(authority.subject.commonName)）")
        }
    }

    /// 为站点签发一张 TLS 证书。指定 caID 时必须存在且可用；否则使用第一张可用 CA，
    /// 没有可用 CA 时先创建一个本地开发 CA。
    public func ensureTLSCertificate(domain: String,
                                     caID: UUID? = nil) async throws -> (certificateID: UUID, caID: UUID) {
        let service = CertificateService.shared
        service.loadIfNeeded()
        let ca: CertificateAuthority?
        if let caID {
            guard let found = service.authorities.first(where: { $0.id == caID }) else {
                throw DevToolsError.configError(L10n.t("找不到所选的 CA，请重新选择"))
            }
            if let reason = service.signingUnavailableReason(for: found) {
                throw DevToolsError.configError(reason)
            }
            ca = found
        } else if let available = service.authorities.first(where: { service.signingUnavailableReason(for: $0) == nil }) {
            ca = available
        } else {
            ca = try await service.createAuthority(
                name: "DeepSleep 本地开发 CA",
                subject: CertificateSubject(commonName: "DeepSleep Local Dev CA", organization: "DeepSleep"),
                keyAlgorithm: .rsa2048,
                validityDays: 3650,
                renewBeforeDays: 30,
                autoRenew: true)
        }
        guard let ca else {
            throw DevToolsError.configError(L10n.t("无法创建本地 CA"))
        }
        let certificate = try await service.issueCertificate(
            caID: ca.id,
            name: "\(domain) 网站证书",
            purpose: .tlsServer,
            subject: CertificateSubject(commonName: domain),
            sanDNS: [domain],
            sanIP: [],
            sanEmails: [],
            validityDays: 365,
            renewBeforeDays: 30,
            autoRenew: true)
        return (certificate.id, ca.id)
    }

    // MARK: Hosts 同步

    public func syncHostsEntries() async throws {
        guard HelperInstaller.isInstalled else {
            hostsWarning = L10n.t("未安装特权助手，无法写入 /etc/hosts；域名暂时无法解析到本机")
            throw DevToolsError.unsupported(L10n.t("写入 hosts 需要先在「完全控制」安装助手"))
        }
        let snapshot = try await HostsService.shared.read()
        let domains = sites.map { $0.domain }
        let updated = DevToolsHostsBlock.apply(to: snapshot.content, domains: domains)
        if updated == snapshot.content {
            hostsWarning = nil
            return
        }
        _ = try await HostsService.shared.write(updated)
        hostsWarning = nil
    }

    // MARK: - Adminer（数据库 Web 管理）

    public struct DevDatabaseEndpoint: Identifiable, Hashable, Sendable {
        public var id: UUID
        public var kind: DevToolKind
        public var displayName: String
        public var host: String
        public var port: Int
        /// Adminer 的驱动参数名：mysql / pgsql。
        public var driver: String
        public var username: String
        public var passwordIsEmpty: Bool
    }

    /// 正在运行的数据库服务，供数据库管理页给出“登录”入口。
    public func runningDatabases() -> [DevDatabaseEndpoint] {
        installations
            .filter { ($0.kind == .mysql || $0.kind == .postgres) && isRunning($0.id) }
            .map { inst in
                let reader = DevConfigReader(resolvedConfig(for: inst))
                let port = reader.int("port", inst.kind == .mysql ? 3306 : 5432)
                let bindRaw = reader.string(inst.kind == .mysql ? "bind" : "listen", "127.0.0.1")
                let host = (bindRaw == "0.0.0.0" || bindRaw == "*" || bindRaw.isEmpty) ? "127.0.0.1" : bindRaw
                return DevDatabaseEndpoint(id: inst.id,
                                           kind: inst.kind,
                                           displayName: inst.displayName,
                                           host: host,
                                           port: port,
                                           driver: inst.kind == .mysql ? "mysql" : "pgsql",
                                           username: inst.kind == .mysql ? "root" : "postgres",
                                           passwordIsEmpty: !databaseAccounts.hasRootPassword(for: inst.id))
            }
    }

    public func adminerHomeURL() -> URL {
        adminerManager.loginURL(port: settings.adminerPort)
    }

    public func adminerLoginURL(for db: DevDatabaseEndpoint) -> URL {
        adminerManager.loginURL(port: settings.adminerPort,
                                driver: db.driver, host: db.host, port: db.port)
    }

    // MARK: 数据库密码与账号

    public func hasDatabasePassword(for id: UUID) -> Bool {
        databaseAccounts.hasRootPassword(for: id)
    }

    public func databasePort(for id: UUID) -> Int? {
        guard let inst = installation(id), inst.kind == .mysql || inst.kind == .postgres else { return nil }
        let reader = DevConfigReader(resolvedConfig(for: inst))
        return reader.int("port", inst.kind == .mysql ? 3306 : 5432)
    }

    /// 查看 root / postgres 密码；服务层会先要求 Touch ID（或系统登录密码）确认。
    public func revealDatabasePassword(for id: UUID) async throws -> String {
        guard let inst = installation(id), inst.kind == .mysql || inst.kind == .postgres else {
            throw DevDatabaseAccountError(L10n.t("该数据库类型不支持密码管理"))
        }
        return try await databaseAccounts.revealRootPassword(
            for: inst.id, reason: L10n.t("验证身份以查看数据库密码"))
    }

    /// 修改 root / postgres 密码；服务层会先要求 Touch ID（或系统登录密码）确认。
    public func changeDatabasePassword(for id: UUID, newPassword: String) async throws {
        guard let inst = installation(id), inst.kind == .mysql || inst.kind == .postgres,
              let port = databasePort(for: id) else {
            throw DevDatabaseAccountError(L10n.t("该数据库类型不支持密码管理"))
        }
        guard isRunning(id) else {
            throw DevDatabaseAccountError(L10n.t("请先启动数据库服务"))
        }
        try await databaseAccounts.changeRootPassword(
            installation: inst, port: port, newPassword: newPassword,
            reason: L10n.t("验证身份以修改数据库密码"))
        databaseAccountsRevision += 1
    }

    private func requireRunningMySQL(_ id: UUID) throws -> DevInstallation {
        guard let inst = installation(id), inst.kind == .mysql else {
            throw DevDatabaseAccountError(L10n.t("只有 MySQL 支持用户与权限管理"))
        }
        guard isRunning(id) else {
            throw DevDatabaseAccountError(L10n.t("请先启动数据库服务"))
        }
        return inst
    }

    public func mysqlUsers(for id: UUID) async throws -> [DevMySQLUser] {
        let inst = try requireRunningMySQL(id)
        return try await databaseAccounts.mysqlUsers(
            installation: inst, reason: L10n.t("验证身份以管理 MySQL 用户与权限"))
    }

    public func createMySQLUser(for id: UUID, user: String, host: String, password: String,
                                database: String, privileges: Set<DevMySQLPrivilege>) async throws -> [DevMySQLUser] {
        let inst = try requireRunningMySQL(id)
        return try await databaseAccounts.createMySQLUser(
            installation: inst, user: user, host: host, password: password,
            database: database, privileges: privileges,
            reason: L10n.t("验证身份以管理 MySQL 用户与权限"))
    }

    public func updateMySQLUserPrivileges(for id: UUID, user: String, host: String,
                                          database: String,
                                          privileges: Set<DevMySQLPrivilege>) async throws -> [DevMySQLUser] {
        let inst = try requireRunningMySQL(id)
        return try await databaseAccounts.updateMySQLUserPrivileges(
            installation: inst, user: user, host: host, database: database,
            privileges: privileges,
            reason: L10n.t("验证身份以管理 MySQL 用户与权限"))
    }

    public func deleteMySQLUser(for id: UUID, user: String, host: String) async throws -> [DevMySQLUser] {
        let inst = try requireRunningMySQL(id)
        return try await databaseAccounts.deleteMySQLUser(
            installation: inst, user: user, host: host,
            reason: L10n.t("验证身份以管理 MySQL 用户与权限"))
    }

    public func adminerPHPExecutable() -> URL? {
        guard let php = installedInstallations(of: .php).first else { return nil }
        let url = paths.installationDirectory(for: php).appendingPathComponent("bin/php")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    public func installAdminer() async {
        guard !adminerInstalling else { return }
        adminerInstalling = true
        adminerError = nil
        do {
            adminerVersion = try await adminerManager.install(
                downloader: downloader,
                policy: settings.downloadPolicy,
                customProxyPrefix: settings.customGitHubProxyPrefix.isEmpty ? nil : settings.customGitHubProxyPrefix)
        } catch {
            adminerError = error.localizedDescription
        }
        adminerInstalling = false
    }

    public func startAdminer() async {
        guard adminerState.status != .running, adminerState.status != .starting else { return }
        guard adminerManager.isInstalled else {
            adminerError = L10n.t("请先安装 Adminer")
            updateAdminerDesiredRunning(false)
            return
        }
        guard let php = adminerPHPExecutable() else {
            adminerError = L10n.t("数据库管理需要先安装 PHP 运行时")
            updateAdminerDesiredRunning(false)
            return
        }
        let port = settings.adminerPort
        guard DevToolPathSanitizer.isValidPort(port) else {
            adminerError = L10n.t("Adminer 端口必须是 1–65535 之间的数字")
            updateAdminerDesiredRunning(false)
            return
        }
        adminerError = nil
        adminerState = DevServiceState(status: .starting)
        updateAdminerDesiredRunning(true)
        do {
            let occupants = await occupyingOccupants(port: port)
            if !occupants.isEmpty {
                let conflict = DevPortConflict(port: port, occupants: occupants)
                throw DevToolsError.portInUse(port: port,
                                              details: conflict.details,
                                              occupants: occupants)
            }
            let plan = try adminerManager.launchPlan(phpExecutable: php, port: port)
            let launch = DevProcessLaunch(executable: plan.executable,
                                          arguments: plan.arguments,
                                          environment: plan.environment,
                                          workingDirectory: plan.workingDirectory,
                                          logFile: plan.logFile,
                                          readiness: plan.readiness)
            let pid = try await supervisor.start(id: adminerServiceID, label: "Adminer", launch: launch)
            adminerState = DevServiceState(status: .running, pid: pid, startedAt: Date())
            log("开发者工具：Adminer 已启动（PID \(pid)，端口 \(port)）")
        } catch {
            let conflict = portConflict(from: error)
            adminerState = DevServiceState(status: .stopped,
                                           lastError: error.localizedDescription,
                                           portConflict: conflict)
            adminerError = error.localizedDescription
            updateAdminerDesiredRunning(false)
            log("开发者工具：Adminer 启动失败：\(error.localizedDescription)", isError: true)
        }
    }

    public func stopAdminer() async {
        let wasActive = adminerState.status == .running || adminerState.status == .starting
        let previousPID = adminerState.pid
        await supervisor.stop(id: adminerServiceID)
        adminerState = DevServiceState(status: .stopped)
        updateAdminerDesiredRunning(false)
        if wasActive {
            let pidText = previousPID.map { "（PID \($0)）" } ?? ""
            log("开发者工具：Adminer 已停止\(pidText)")
        }
    }

    // MARK: 退出确认

    public var shouldConfirmQuit: Bool {
        settings.confirmQuitWithServices && runningCount() > 0
    }
}
