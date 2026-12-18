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

// MARK: - DevToolsService

@MainActor
public final class DevToolsService: ObservableObject {

    public static let shared = DevToolsService()

    // MARK: 发布状态

    @Published public private(set) var installations: [DevInstallation] = []
    @Published public private(set) var sites: [DevSite] = []
    @Published public private(set) var settings: DevToolsSettings = DevToolsSettings()
    @Published public private(set) var states: [UUID: DevServiceState] = [:]
    @Published public private(set) var installProgress: [String: DevInstallProgress] = [:]
    @Published public private(set) var installErrors: [String: String] = [:]
    @Published public private(set) var installingKeys: Set<String> = []
    @Published public private(set) var hostsWarning: String?
    @Published public var lastError: String?

    // MARK: 依赖

    private let paths: DevToolsPaths
    private let store: DevToolsArchiveStoring
    private let catalog: DevToolsCatalog
    private let supervisor = DevToolsSupervisor()
    private let downloader: DevToolsDownloader
    private let installer: DevToolsInstaller

    private var portForwards: [UUID: [(external: Int, internal: Int)]] = [:]
    private var zshrcURL: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".zshrc") }

    // MARK: 初始化

    public init(paths: DevToolsPaths = .default(),
                store: DevToolsArchiveStoring? = nil,
                catalog: DevToolsCatalog = .shared,
                downloader: DevToolsDownloader = DevToolsDownloader()) {
        self.paths = paths
        self.store = store ?? DevToolsPersistence(directory: paths.root)
        self.catalog = catalog
        self.downloader = downloader
        self.installer = DevToolsInstaller(paths: paths, downloader: downloader, catalog: catalog)
        let archive = self.store.load()
        self.installations = archive.installations
        self.sites = archive.sites
        self.settings = archive.settings
        for installation in archive.installations where !installation.kind.hasService {
            states[installation.id] = DevServiceState(status: .stopped)
        }
        supervisor.onUnexpectedExit = { [weak self] id, code in
            guard let self else { return }
            self.states[id] = DevServiceState(status: .stopped,
                                              lastError: L10n.f("进程意外退出（退出码 {0}）", Int(code)))
            self.clearPortForwards(for: id)
        }
    }

    // MARK: 存档

    private func persist() {
        let archive = DevToolsArchive(installations: installations, sites: sites, settings: settings)
        do {
            try store.save(archive)
        } catch {
            lastError = error.localizedDescription
        }
    }

    public func reloadFromStore() {
        let archive = store.load()
        installations = archive.installations
        sites = archive.sites
        settings = archive.settings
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
        states.values.filter { $0.status == .running || $0.status == .starting }.count
    }

    public func runningInstallations() -> [DevInstallation] {
        installations.filter { isRunning($0.id) }
    }

    // MARK: 安装 / 卸载

    public func install(kind: DevToolKind, version: String, method: DevInstallMethod) async {
        let key = installKey(kind, version)
        guard !installingKeys.contains(key) else { return }
        guard !isInstalled(kind: kind, version: version) else { return }
        guard let option = catalog.option(kind: kind, version: version, method: method) else {
            installErrors[key] = L10n.f("目录里找不到 {0} {1} 的安装方式", kind.displayName, version)
            return
        }
        installingKeys.insert(key)
        installErrors[key] = nil
        installProgress[key] = DevInstallProgress(stage: .preparing, detail: "", fraction: 0)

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
                pythonExecutable: pythonURL
            ) { [weak self] progress in
                Task { @MainActor in
                    self?.installProgress[key] = progress
                }
            }
            installations.append(installation)
            states[installation.id] = DevServiceState(status: .stopped)
            persist()
            refreshShims()
            installingKeys.remove(key)
            installProgress[key] = nil
        } catch {
            installingKeys.remove(key)
            installProgress[key] = nil
            installErrors[key] = error.localizedDescription
        }
    }

    public func uninstall(_ id: UUID) async {
        guard let installation = installation(id) else { return }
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
            }
        }
    }

    // MARK: PATH 软链接

    /// 在 DevTools/bin 下为每个工具的最新已安装版本创建命令软链接。
    public func refreshShims() {
        let fm = FileManager.default
        try? paths.ensureDirectories()
        let bin = paths.binDirectory
        // 只删除我们自己创建的软链接，不碰真实文件。
        if let entries = try? fm.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil) {
            for entry in entries {
                let isLink = (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                if isLink { try? fm.removeItem(at: entry) }
            }
        }
        for kind in DevToolKind.allCases {
            guard let latest = installedInstallations(of: kind).first else { continue }
            let installDir = paths.installationDirectory(for: latest)
            for relative in DevToolSpec.exposedBinaries(for: kind) {
                let source = installDir.appendingPathComponent(relative)
                guard fm.fileExists(atPath: source.path) else { continue }
                let link = bin.appendingPathComponent(source.lastPathComponent)
                if fm.fileExists(atPath: link.path) { continue }
                try? fm.createSymbolicLink(at: link, withDestinationURL: source)
            }
        }
    }

    // MARK: 日志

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
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: 端口占用

    public func occupyingProcesses(port: Int) async -> [String] {
        do {
            let entries = try await LsofService.port(port)
            var seen = Set<String>()
            var result: [String] = []
            for entry in entries {
                let desc = "\(entry.command) (PID \(entry.pid), \(entry.user))"
                if seen.insert(desc).inserted { result.append(desc) }
            }
            return result
        } catch {
            return []
        }
    }

    // MARK: 服务启停

    public func start(_ id: UUID) async {
        guard let installation = installation(id) else { return }
        guard installation.kind.hasService else {
            lastError = L10n.f("{0} 是运行时，没有可以启动的服务", installation.kind.displayName)
            return
        }
        guard state(for: id).status != .running, state(for: id).status != .starting else { return }
        states[id] = DevServiceState(status: .starting)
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

            // 端口占用检查（外部端口由助手转发时跳过）
            let forwarding = try planForwarding(for: updated, values: values)
            let ports = schema.fields.compactMap { field -> Int? in
                guard case .port = field.type else { return nil }
                return values[field.key]?.intValue
            }
            let forwardedPorts = Set(forwarding.rules.map { $0.external })
            for port in ports where !forwardedPorts.contains(port) {
                if let occupant = await occupyingProcesses(port: port).first {
                    throw DevToolsError.portInUse(port: port, details: occupant)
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
                                          readiness: plan.readiness)
            let pid = try await supervisor.start(id: id, label: updated.displayName, launch: launch)
            states[id] = DevServiceState(status: .running, pid: pid, startedAt: Date())

            if !forwarding.rules.isEmpty {
                portForwards[id] = forwarding.rules
                try await applyPortForwards()
            }
        } catch {
            states[id] = DevServiceState(status: .stopped, lastError: error.localizedDescription)
            lastError = error.localizedDescription
        }
    }

    public func stop(_ id: UUID) async {
        guard installation(id) != nil else { return }
        if state(for: id).status == .running || state(for: id).status == .starting {
            states[id] = DevServiceState(status: .stopping)
        }
        await supervisor.stop(id: id)
        states[id] = DevServiceState(status: .stopped)
        if portForwards.removeValue(forKey: id) != nil {
            try? await applyPortForwards()
        }
    }

    public func restart(_ id: UUID) async {
        await stop(id)
        await start(id)
    }

    public func stopAllForExit() async {
        await supervisor.stopAll()
        for id in states.keys { states[id] = DevServiceState(status: .stopped) }
        portForwards.removeAll()
        try? await applyPortForwards()
    }

    private func clearPortForwards(for id: UUID) {
        if portForwards.removeValue(forKey: id) != nil {
            Task { try? await self.applyPortForwards() }
        }
    }

    // MARK: 80/443 端口转发

    private struct ForwardingPlan {
        var rules: [(external: Int, internal: Int)]
        var httpOverride: Int?
        var httpsOverride: Int?
    }

    private func isWebServer(_ kind: DevToolKind) -> Bool {
        kind == .nginx || kind == .caddy || kind == .apache
    }

    private func planForwarding(for installation: DevInstallation,
                                values: [String: DevConfigValue]) throws -> ForwardingPlan {
        guard isWebServer(installation.kind) else { return ForwardingPlan(rules: [], httpOverride: nil, httpsOverride: nil) }
        let reader = DevConfigReader(values)
        let externalHTTP = reader.int("httpPort", 80)
        let externalHTTPS = reader.int("httpsPort", 443)
        var rules: [(external: Int, internal: Int)] = []
        var httpOverride: Int?
        var httpsOverride: Int?

        let helperReady = HelperInstaller.isInstalled

        if externalHTTP > 0 && externalHTTP < 1024 {
            guard helperReady, settings.helperPortForwardEnabled else {
                throw DevToolsError.unsupported(L10n.f("端口 {0} 需要管理员权限：请先在「完全控制」安装助手，或把端口改到 1024 以上", externalHTTP))
            }
            let internalPort = externalHTTP + 8000
            rules.append((externalHTTP, internalPort))
            httpOverride = internalPort
        }
        if externalHTTPS > 0 && externalHTTPS < 1024 {
            guard helperReady, settings.helperPortForwardEnabled else {
                throw DevToolsError.unsupported(L10n.f("端口 {0} 需要管理员权限：请先在「完全控制」安装助手，或把端口改到 1024 以上", externalHTTPS))
            }
            let internalPort = externalHTTPS + 8000
            rules.append((externalHTTPS, internalPort))
            httpsOverride = internalPort
        }
        // 其它正在运行的 Web 服务器不能占同一组外部端口
        if !rules.isEmpty {
            for (otherID, otherRules) in portForwards where otherID != installation.id {
                for rule in rules {
                    if otherRules.contains(where: { $0.external == rule.external }) {
                        let otherName = self.installation(otherID)?.displayName ?? L10n.t("另一个 Web 服务器")
                        throw DevToolsError.portInUse(port: rule.external, details: otherName)
                    }
                }
            }
        }
        return ForwardingPlan(rules: rules, httpOverride: httpOverride, httpsOverride: httpsOverride)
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
        }
    }

    // MARK: 启动计划上下文（站点 + 证书 + PHP）

    private func makeSpecContext(for installation: DevInstallation,
                                 forwarding: ForwardingPlan) async throws -> DevSpecContext {
        var context = DevSpecContext(sites: [], siteCertificates: [:], phpFPMEndpoint: nil,
                                     sitesRoot: paths.sitesDirectory)
        context.httpPortOverride = forwarding.httpOverride
        context.httpsPortOverride = forwarding.httpsOverride
        guard isWebServer(installation.kind) else { return context }

        let mySites = sites.filter { $0.serverInstallationID == installation.id }
        context.sites = mySites

        // PHP-FPM 端点：取第一个关联到站点且在运行的 PHP 安装
        if let phpID = mySites.compactMap({ $0.phpInstallationID }).first(where: { isRunning($0) }),
           let phpInstallation = self.installation(phpID) {
            let values = resolvedConfig(for: phpInstallation)
            let reader = DevConfigReader(values)
            let bind = reader.string("bind", "127.0.0.1")
            let port = reader.int("port", 9000)
            context.phpFPMEndpoint = "\(bind == "0.0.0.0" ? "127.0.0.1" : bind):\(port)"
        }

        // HTTPS 证书文件
        let certDir = paths.configDirectory(kind: installation.kind, version: installation.version)
            .appendingPathComponent("certs", isDirectory: true)
        try? FileManager.default.createDirectory(at: certDir, withIntermediateDirectories: true)
        for site in mySites where site.httpsEnabled {
            guard let certID = site.certificateID,
                  let pem = try? CertificateService.shared.exportCertificatePEM(id: certID, includePrivateKey: true) else {
                continue
            }
            let parts = DevToolsPEM.split(pem)
            guard let certPEM = parts.certificate, let keyPEM = parts.privateKey else { continue }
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

    public func addSite(name: String,
                        domain: String,
                        documentRoot: String,
                        serverInstallationID: UUID,
                        phpInstallationID: UUID?,
                        httpsEnabled: Bool) async throws -> DevSite {
        let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard DevToolPathSanitizer.isValidDomain(trimmedDomain) else {
            throw DevToolsError.validation([L10n.t("域名格式不正确，例如 myapp.test 或 demo.deepsleep.host")])
        }
        guard !sites.contains(where: { $0.domain == trimmedDomain }) else {
            throw DevToolsError.validation([L10n.f("域名 {0} 已经被其它站点使用", trimmedDomain)])
        }
        guard let server = installation(serverInstallationID), isWebServer(server.kind) else {
            throw DevToolsError.validation([L10n.t("请选择已安装的 Nginx、Caddy 或 Apache")])
        }
        let root = (documentRoot as NSString).expandingTildeInPath
        guard !root.isEmpty else {
            throw DevToolsError.validation([L10n.t("站点目录不能为空")])
        }
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: root, isDirectory: &isDir) {
            try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        } else if !isDir.boolValue {
            throw DevToolsError.validation([L10n.t("站点目录不是文件夹")])
        }
        var site = DevSite(name: name.trimmingCharacters(in: .whitespaces).isEmpty ? trimmedDomain : name,
                           domain: trimmedDomain,
                           documentRoot: root,
                           serverInstallationID: serverInstallationID,
                           phpInstallationID: phpInstallationID,
                           httpsEnabled: httpsEnabled)
        if httpsEnabled {
            site.certificateID = try await ensureTLSCertificate(domain: trimmedDomain)
        }
        sites.append(site)
        persist()
        try await syncHostsEntries()
        await reloadWebServerIfRunning(serverInstallationID)
        return site
    }

    public func updateSite(_ site: DevSite) async throws {
        guard let index = sites.firstIndex(where: { $0.id == site.id }) else { return }
        let trimmedDomain = site.domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard DevToolPathSanitizer.isValidDomain(trimmedDomain) else {
            throw DevToolsError.validation([L10n.t("域名格式不正确，例如 myapp.test 或 demo.deepsleep.host")])
        }
        guard !sites.contains(where: { $0.id != site.id && $0.domain == trimmedDomain }) else {
            throw DevToolsError.validation([L10n.f("域名 {0} 已经被其它站点使用", trimmedDomain)])
        }
        var updated = site
        updated.domain = trimmedDomain
        if updated.httpsEnabled && updated.certificateID == nil {
            updated.certificateID = try await ensureTLSCertificate(domain: trimmedDomain)
        }
        if !updated.httpsEnabled { updated.certificateID = nil }
        let oldServer = sites[index].serverInstallationID
        sites[index] = updated
        persist()
        try await syncHostsEntries()
        await reloadWebServerIfRunning(oldServer)
        if updated.serverInstallationID != oldServer {
            await reloadWebServerIfRunning(updated.serverInstallationID)
        }
    }

    public func deleteSite(_ id: UUID) async {
        guard let site = sites.first(where: { $0.id == id }) else { return }
        sites.removeAll { $0.id == id }
        persist()
        try? await syncHostsEntries()
        await reloadWebServerIfRunning(site.serverInstallationID)
    }

    private func reloadWebServerIfRunning(_ serverID: UUID) async {
        guard isRunning(serverID) else { return }
        await restart(serverID)
    }

    /// 为站点签发一张 TLS 证书（没有 CA 时先建一个本地开发 CA）。
    public func ensureTLSCertificate(domain: String) async throws -> UUID {
        let service = CertificateService.shared
        service.loadIfNeeded()
        var ca = service.authorities.first
        if ca == nil {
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
        return certificate.id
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

    // MARK: 退出确认

    public var shouldConfirmQuit: Bool {
        settings.confirmQuitWithServices && runningCount() > 0
    }
}
