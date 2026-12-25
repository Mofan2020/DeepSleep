//
//  CloudflareTunnelService.swift
//  Deep Sleep
//
//  Cloudflare Tunnel（cloudflared）的界面逻辑：登录授权、隧道列表、映射表、
//  写入 cloudflared 配置并启动/重启服务。
//
//  登录与 DNS 路由都走已安装的 cloudflared 可执行文件（DevTools 软件包里装的），
//  配置文件放在 DevTools 根目录下 cloudflared/config.yml，启动计划通过 --config 引用它。
//

import Foundation
import Combine

public struct CloudflareTunnelError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

@MainActor
public final class CloudflareTunnelService: ObservableObject {

    public static let shared = CloudflareTunnelService()

    @Published public var state = CloudflareTunnelState()
    @Published public private(set) var authorized = false
    @Published public private(set) var tunnels: [CloudflareTunnelInfo] = []
    @Published public private(set) var busy = false
    @Published public var statusMessage: String?
    @Published public var lastError: String?

    private let service: DevToolsService
    private let paths: DevToolsPaths
    private let homeDirectory: URL
    private let stateFile: URL
    private let configDirectory: URL
    private let certFile: URL

    public init(service: DevToolsService = .shared,
                paths: DevToolsPaths = .default(),
                homeDirectory: URL = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)) {
        self.service = service
        self.paths = paths
        self.homeDirectory = homeDirectory
        self.stateFile = paths.root.appendingPathComponent("cloudflare-tunnel.json")
        self.configDirectory = paths.root.appendingPathComponent("cloudflared", isDirectory: true)
        self.certFile = homeDirectory.appendingPathComponent(".cloudflared/cert.pem")
        self.state = Self.loadState(from: stateFile)
        self.authorized = FileManager.default.fileExists(atPath: certFile.path)
    }

    private static func loadState(from url: URL) -> CloudflareTunnelState {
        guard let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(CloudflareTunnelState.self, from: data) else {
            return CloudflareTunnelState()
        }
        return state
    }

    private func saveState() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? encoder.encode(state) {
            try? data.write(to: stateFile, options: .atomic)
        }
    }

    public var configFileURL: URL { configDirectory.appendingPathComponent("config.yml") }

    /// 当前安装的 cloudflared（多个版本取版本最高的）。
    public var installation: DevInstallation? {
        service.installedInstallations(of: .cloudflared).sorted {
            (SemanticVersion.compare($0.version, $1.version) ?? 0) > 0
        }.first
    }

    public var binaryURL: URL? {
        guard let installation else { return nil }
        return DevToolSpec.resolveBinary(for: .cloudflared,
                                         in: paths.installationDirectory(for: installation))
    }

    public var isInstalled: Bool { installation != nil }

    public var isRunning: Bool {
        guard let installation else { return false }
        return service.isRunning(installation.id)
    }

    public func refresh() {
        authorized = FileManager.default.fileExists(atPath: certFile.path)
    }

    // MARK: - 安装

    public func installCloudflared() {
        lastError = nil
        let releases = service.catalog.releases(for: .cloudflared)
        guard let release = releases.max(by: { (SemanticVersion.compare($0.version, $1.version) ?? 0) < 0 }) else {
            lastError = L10n.t("软件目录里没有 Cloudflared 的版本信息，请先到「软件包」里刷新版本目录。")
            return
        }
        let methods = service.catalog.availableMethods(kind: .cloudflared, version: release.version)
        guard let method = methods.first else {
            lastError = L10n.t("当前架构没有可用的 Cloudflared 安装包。")
            return
        }
        statusMessage = L10n.f("正在下载并安装 Cloudflared {0}…", release.version)
        _ = service.startInstall(kind: .cloudflared, version: release.version, method: method)
    }

    // MARK: - 登录与隧道

    /// 调用 `cloudflared tunnel login`，浏览器完成授权后会写出 ~/.cloudflared/cert.pem。
    public func login() async {
        guard !busy else { return }
        guard let binary = binaryURL else {
            lastError = L10n.t("请先安装 Cloudflared。")
            return
        }
        busy = true
        lastError = nil
        statusMessage = L10n.t("请在浏览器里完成 Cloudflare 授权，完成后回到这里。")
        defer { busy = false }

        let result = await DevToolsProcessRunner.run(
            executable: binary,
            arguments: ["tunnel", "login"],
            workingDirectory: homeDirectory,
            timeout: 300)
        refresh()
        if authorized {
            statusMessage = L10n.t("Cloudflare 授权完成")
            await refreshTunnels()
        } else if result.timedOut {
            lastError = L10n.t("等待登录授权超时，请重新点「登录授权」。")
        } else {
            let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            lastError = L10n.f("登录授权没有完成：{0}",
                               output.isEmpty ? L10n.f("退出码 {0}", Int(result.status)) : output)
        }
    }

    public func refreshTunnels() async {
        guard let binary = binaryURL else { return }
        let result = await DevToolsProcessRunner.run(
            executable: binary,
            arguments: ["tunnel", "list", "--output", "json"],
            timeout: 45)
        guard result.status == 0 else {
            let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            lastError = L10n.f("读取隧道列表失败：{0}", text.isEmpty ? "exit \(result.status)" : text)
            return
        }
        guard let data = Self.extractJSONArray(from: result.output),
              let infos = CloudflareTunnelConfig.parseTunnelList(data) else {
            lastError = L10n.t("隧道列表返回的内容不是有效的 JSON。")
            return
        }
        tunnels = infos
        if let current = state.tunnelID, let match = infos.first(where: { $0.id == current }) {
            state.tunnelName = match.name
            saveState()
        } else if let match = infos.first(where: { $0.name == state.tunnelName }) {
            state.tunnelID = match.id
            saveState()
        }
    }

    /// 从命令输出里截出 JSON 数组（cloudflared 可能把提示信息混在前后）。
    static func extractJSONArray(from text: String) -> Data? {
        guard let start = text.firstIndex(of: "["),
              let end = text.lastIndex(of: "]"),
              start <= end else { return nil }
        return String(text[start...end]).data(using: .utf8)
    }

    private func ensureTunnel() async throws -> CloudflareTunnelInfo {
        await refreshTunnels()
        if let id = state.tunnelID, let existing = tunnels.first(where: { $0.id == id }) {
            return existing
        }
        if let existing = tunnels.first(where: { $0.name == state.tunnelName }) {
            state.tunnelID = existing.id
            saveState()
            return existing
        }
        guard let binary = binaryURL else {
            throw CloudflareTunnelError(L10n.t("请先安装 Cloudflared。"))
        }
        statusMessage = L10n.f("正在创建隧道 {0}…", state.tunnelName)
        _ = await DevToolsProcessRunner.run(
            executable: binary,
            arguments: ["tunnel", "create", state.tunnelName],
            timeout: 60)
        await refreshTunnels()
        guard let created = tunnels.first(where: { $0.name == state.tunnelName }) else {
            throw CloudflareTunnelError(L10n.t("创建隧道失败，请确认已经完成登录授权并且网络可以访问 Cloudflare。"))
        }
        state.tunnelID = created.id
        saveState()
        return created
    }

    // MARK: - 映射表

    @discardableResult
    public func addRoute(localDomain: String, subdomain: String) -> Bool {
        lastError = nil
        let trimmedLocal = localDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLocal.isEmpty else {
            lastError = L10n.t("请选择本地域名。")
            return false
        }
        let zone = CloudflareTunnelConfig.normalizeZone(state.zone)
        guard CloudflareTunnelConfig.isValidZone(zone) else {
            lastError = L10n.t("请先填写 Cloudflare 根域名，例如 example.com。")
            return false
        }
        let normalizedSub = CloudflareTunnelConfig.normalizeSubdomain(subdomain)
        guard CloudflareTunnelConfig.isValidSubdomain(normalizedSub) else {
            lastError = L10n.t("子域名只能包含小写字母、数字和连字符，例如 blog。")
            return false
        }
        let host = CloudflareTunnelConfig.hostname(subdomain: normalizedSub, zone: zone)
        guard !state.routes.contains(where: { $0.hostname(zone: zone) == host }) else {
            lastError = L10n.f("{0} 已经在映射表里了。", host)
            return false
        }
        state.routes.append(CloudflareRoute(localDomain: trimmedLocal, subdomain: normalizedSub))
        saveState()
        statusMessage = L10n.f("已添加映射 {0} → {1}", host, trimmedLocal)
        return true
    }

    public func removeRoute(_ route: CloudflareRoute) {
        state.routes.removeAll { $0.id == route.id }
        saveState()
    }

    public func updateZone(_ zone: String) {
        state.zone = CloudflareTunnelConfig.normalizeZone(zone)
        saveState()
    }

    // MARK: - 应用配置并启动

    public func applyAndStart() async {
        guard !busy else { return }
        lastError = nil
        guard let installation, let binary = binaryURL else {
            lastError = L10n.t("请先安装 Cloudflared。")
            return
        }
        guard authorized, FileManager.default.fileExists(atPath: certFile.path) else {
            lastError = L10n.t("请先点「登录授权」完成 Cloudflare 账号授权。")
            return
        }
        let zone = CloudflareTunnelConfig.normalizeZone(state.zone)
        guard CloudflareTunnelConfig.isValidZone(zone) else {
            lastError = L10n.t("请先填写 Cloudflare 根域名，例如 example.com。")
            return
        }
        state.zone = zone
        guard !state.routes.isEmpty else {
            lastError = L10n.t("至少添加一条映射（本地域名 → 子域名）。")
            return
        }
        for route in state.routes where !CloudflareTunnelConfig.isValidSubdomain(route.subdomain) {
            lastError = L10n.f("子域名不合法：{0}", route.subdomain)
            return
        }

        busy = true
        defer { busy = false }
        do {
            let tunnel = try await ensureTunnel()
            let credentials = homeDirectory.appendingPathComponent(".cloudflared/\(tunnel.id).json")
            guard FileManager.default.fileExists(atPath: credentials.path) else {
                throw CloudflareTunnelError(L10n.f("证书文件不存在：{0}", credentials.path))
            }
            try FileManager.default.createDirectory(at: configDirectory, withIntermediateDirectories: true)
            let yaml = CloudflareTunnelConfig.yaml(state: state, credentialsFile: credentials.path)
            try yaml.write(to: configFileURL, atomically: true, encoding: .utf8)
            saveState()

            statusMessage = L10n.t("正在创建 Cloudflare DNS 路由…")
            var dnsIssues: [String] = []
            for route in state.routes {
                let host = route.hostname(zone: zone)
                let result = await DevToolsProcessRunner.run(
                    executable: binary,
                    arguments: ["tunnel", "route", "dns", tunnel.name, host],
                    timeout: 45)
                if result.status != 0 {
                    let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                    dnsIssues.append("\(host): \(text.isEmpty ? "exit \(result.status)" : text)")
                }
            }

            statusMessage = L10n.t("正在启动 Cloudflared 服务…")
            if service.isRunning(installation.id) {
                await service.restart(installation.id)
            } else {
                await service.start(installation.id)
            }
            let stateAfter = service.state(for: installation.id)
            guard stateAfter.status == .running else {
                throw CloudflareTunnelError(stateAfter.lastError
                    ?? L10n.t("Cloudflared 启动失败，请查看服务日志。"))
            }
            if dnsIssues.isEmpty {
                statusMessage = L10n.t("Cloudflare Tunnel 已启动")
            } else {
                statusMessage = L10n.t("Cloudflare Tunnel 已启动，部分 DNS 路由需要检查")
                lastError = L10n.f("DNS 路由创建失败（已有记录或权限不足时会失败，不影响隧道启动）：{0}",
                                   dnsIssues.joined(separator: "；"))
            }
        } catch {
            lastError = error.localizedDescription
            statusMessage = nil
        }
    }

    public func stopService() async {
        guard let installation else { return }
        await service.stop(installation.id)
        statusMessage = L10n.t("Cloudflared 已停止")
    }
}
