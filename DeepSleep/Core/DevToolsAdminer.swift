//
//  DevToolsAdminer.swift
//  Deep Sleep
//
//  数据库 Web 管理（Adminer）：下载官方单文件 PHP，用已安装的 PHP 内置服务器
//  以当前用户身份在 127.0.0.1 上跑起来，不依赖 Web 服务器与 PHP-FPM。
//

import Foundation

public struct DevAdminerRelease: Sendable {
    public let version: String
    public let fileName: String
    public let sizeBytes: Int64?
    public let sha256: String
    public let urls: [DevDownloadURL]
}

public enum DevAdminerSpec {

    /// Adminer 是单文件 PHP 应用；这里钉一个已验证的版本，下载走与其他软件包相同的线路选择。
    public static let release = DevAdminerRelease(
        version: "6.3.3",
        fileName: "adminer-6.3.3.php",
        sizeBytes: 593_945,
        sha256: "3ee6992bb46e04472c8f1d6e9282791a753b9db5c01182145fc763720795b24b",
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/vrana/adminer/releases/download/v6.3.3/adminer-6.3.3.php")])

    public static func part() -> DevInstallPart {
        DevInstallPart(fileName: release.fileName,
                       archive: .raw,
                       sizeBytes: release.sizeBytes,
                       sha256: release.sha256,
                       md5: nil,
                       urls: release.urls,
                       stripRoot: false)
    }
}

public final class DevAdminerManager {

    private let paths: DevToolsPaths

    public init(paths: DevToolsPaths = .default()) {
        self.paths = paths
    }

    public var directory: URL { paths.root.appendingPathComponent("Adminer", isDirectory: true) }
    public var scriptURL: URL { directory.appendingPathComponent("index.php") }
    public var metaURL: URL { directory.appendingPathComponent("meta.json") }
    public var logURL: URL { paths.logsDirectory.appendingPathComponent("adminer.log") }

    public func installedVersion() -> String? {
        guard FileManager.default.fileExists(atPath: scriptURL.path),
              let data = try? Data(contentsOf: metaURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let version = object["version"] as? String else {
            return nil
        }
        return version
    }

    public var isInstalled: Bool { installedVersion() != nil }

    /// 下载并安装 Adminer。返回安装的版本号。
    public func install(downloader: DevToolsDownloader,
                        policy: DevDownloadPolicy = .automatic,
                        customProxyPrefix: String? = nil,
                        progress: (@Sendable (DevDownloadProgress) -> Void)? = nil) async throws -> String {
        let fm = FileManager.default
        try paths.ensureDirectories()
        let release = DevAdminerSpec.release
        let downloadURL = paths.downloadsDirectory.appendingPathComponent(release.fileName)
        let part = DevAdminerSpec.part()
        _ = try await downloader.download(part: part, destination: downloadURL,
                                          policy: policy, customProxyPrefix: customProxyPrefix,
                                          progress: progress)
        // 二次校验：文件大小与 SHA-256，且必须是 PHP 源码。
        let data = try Data(contentsOf: downloadURL)
        if let size = release.sizeBytes, Int64(data.count) != size {
            throw DevToolsError.validation([L10n.f("Adminer 下载不完整：期望 {0} 字节，实际 {1} 字节", Int(size), data.count)])
        }
        let digest = (try? DevToolsFileHasher.sha256Hex(of: downloadURL)) ?? ""
        guard digest.lowercased() == release.sha256.lowercased() else {
            throw DevToolsError.checksumMismatch(expected: release.sha256, actual: digest)
        }
        guard let head = String(data: data.prefix(5), encoding: .utf8), head.hasPrefix("<?php") else {
            throw DevToolsError.validation([L10n.t("下载到的 Adminer 不是 PHP 文件")])
        }

        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent("index.php.tmp")
        try data.write(to: staging, options: .atomic)
        if fm.fileExists(atPath: scriptURL.path) { try fm.removeItem(at: scriptURL) }
        try fm.moveItem(at: staging, to: scriptURL)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: scriptURL.path)

        let meta: [String: Any] = ["version": release.version, "sha256": release.sha256, "installedAt": ISO8601DateFormatter().string(from: Date())]
        if let metaData = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? metaData.write(to: metaURL, options: .atomic)
        }
        return release.version
    }

    /// 用 PHP 内置服务器跑 Adminer 的启动计划。
    public func launchPlan(phpExecutable: URL, port: Int) throws -> DevLaunchPlan {
        guard isInstalled else {
            throw DevToolsError.notInstalled("Adminer")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        return DevLaunchPlan(
            executable: phpExecutable,
            arguments: ["-S", "127.0.0.1:\(port)", "-t", directory.path],
            workingDirectory: directory,
            logFile: logURL,
            readiness: .tcp(host: "127.0.0.1", port: port, timeout: 15))
    }

    /// Adminer 登录页地址；带上 driver/host/port 时预填服务器地址（Adminer 6 不允许用 GET 预填用户名，会回 403）。
    public func loginURL(port adminerPort: Int,
                         driver: String? = nil,
                         host: String? = nil,
                         port: Int? = nil) -> URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = adminerPort
        components.path = "/"
        if let driver, let host, let port {
            let key = driver == "mysql" ? "server" : driver
            components.queryItems = [URLQueryItem(name: key, value: "\(host):\(port)")]
        }
        return components.url ?? URL(string: "http://127.0.0.1:\(adminerPort)/")!
    }
}
