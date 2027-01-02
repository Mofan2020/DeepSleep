//
//  DevToolsCatalog.swift
//  Deep Sleep
//
//  内置软件包目录：从打包进应用的 `devtools-catalog.json` 读取全部工具的
//  版本、下载地址（官方 / 国内镜像 / GitHub 加速）、校验值与安装方式。
//
//  这份目录是「已验证可下载」的快照；不联网也能安装。设置里可以以后再刷新。
//

import Foundation

public struct DevToolsCatalogFile: Codable, Sendable {
    public var version: Int
    public var generatedAt: String?
    public var entries: [DevToolCatalogEntry]

    public init(version: Int = 1, generatedAt: String? = nil, entries: [DevToolCatalogEntry]) {
        self.version = version
        self.generatedAt = generatedAt
        self.entries = entries
    }
}

public final class DevToolsCatalog: @unchecked Sendable {

    public let entries: [DevToolCatalogEntry]
    public let sourceDescription: String

    public init(entries: [DevToolCatalogEntry], sourceDescription: String = "内置") {
        self.entries = entries
        self.sourceDescription = sourceDescription
    }

    public static let bundledResourceName = "devtools-catalog"

    public static func load(from url: URL) throws -> DevToolsCatalog {
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        let file = try decoder.decode(DevToolsCatalogFile.self, from: data)
        return DevToolsCatalog(entries: file.entries, sourceDescription: url.path)
    }

    /// 依次尝试：环境变量 DEEPSLEEP_DEVTOOLS_CATALOG → 用户刷新过的目录（仅 .app 里）
    /// → 应用包资源 → 源码树相对路径（测试用）。
    public static func loadBundled() -> DevToolsCatalog {
        if let override = ProcessInfo.processInfo.environment["DEEPSLEEP_DEVTOOLS_CATALOG"],
           !override.isEmpty,
           let catalog = try? load(from: URL(fileURLWithPath: override)) {
            return catalog
        }
        // 刷新过的目录只对真正的 .app 生效；测试二进制（不在 .app 里）不该读到本机用户数据。
        if Bundle.main.bundleURL.pathExtension == "app",
           let bundled = bundledCatalog() {
            let userURL = userCatalogURL()
            if FileManager.default.fileExists(atPath: userURL.path),
               let user = try? load(from: userURL) {
                // 用户目录可能是旧版本写的：新版新增的工具不在里面，只信它会让新工具
                // 一个版本都看不到。以打包目录为准补齐缺失的种类，同一种类优先用户
                // 刷新过的版本（如果它没有版本就退回内置的）。
                return DevToolsCatalog(entries: mergedEntries(user: user.entries, bundled: bundled.entries),
                                       sourceDescription: userURL.path)
            }
            return bundled
        }
        if let bundled = bundledCatalog() { return bundled }
        return DevToolsCatalog(entries: [], sourceDescription: L10n.t("目录缺失"))
    }

    /// 打包进应用的目录（.app 资源或源码树相对路径）。
    private static func bundledCatalog() -> DevToolsCatalog? {
        if let url = Bundle.main.url(forResource: bundledResourceName, withExtension: "json"),
           let catalog = try? load(from: url) {
            return catalog
        }
        // 测试二进制不在 .app 里时，按仓库相对路径找。
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let candidates = [
            cwd.appendingPathComponent("DeepSleep/Resources/\(bundledResourceName).json"),
            cwd.appendingPathComponent("Resources/\(bundledResourceName).json")
        ]
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            if let catalog = try? load(from: url) { return catalog }
        }
        return nil
    }

    /// 合并用户刷新过的目录与内置目录：种类与顺序跟内置目录走；同一种类里按版本取并集，
    /// 用户那份的版本优先（保留刷新出的新版本），内置目录里其余历史版本继续保留，
    /// 避免旧用户目录把版本列表缩回只剩几个。
    public static func mergedEntries(user: [DevToolCatalogEntry],
                                     bundled: [DevToolCatalogEntry]) -> [DevToolCatalogEntry] {
        var userByKind: [DevToolKind: DevToolCatalogEntry] = [:]
        for entry in user { userByKind[entry.kind] = entry }
        var merged: [DevToolCatalogEntry] = []
        for entry in bundled {
            guard let cached = userByKind[entry.kind], !cached.releases.isEmpty else {
                merged.append(entry)
                continue
            }
            let cachedByVersion = Dictionary(uniqueKeysWithValues: cached.releases.map { ($0.version, $0) })
            let bundledVersions = Set(entry.releases.map(\.version))
            let userOnly = cached.releases.filter { !bundledVersions.contains($0.version) }
            let base = entry.releases.map { bundledRelease -> DevToolRelease in
                guard let cachedRelease = cachedByVersion[bundledRelease.version] else {
                    return bundledRelease
                }
                // 同版本时保留用户刷新出的方案，同时补回内置目录里该版本缺失的
                // 源码编译方案（老刷新器生成的条目只有预编译方案）。
                var options = cachedRelease.options
                for option in bundledRelease.options where !options.contains(where: {
                    $0.method == option.method && $0.fileName == option.fileName
                }) {
                    if option.method == .sourceBuild && options.contains(where: { $0.method == .sourceBuild }) {
                        continue
                    }
                    options.append(option)
                }
                return DevToolRelease(version: bundledRelease.version,
                                      channelLabel: cachedRelease.channelLabel ?? bundledRelease.channelLabel,
                                      options: options)
            }
            merged.append(DevToolCatalogEntry(kind: entry.kind, releases: userOnly + base))
        }
        // 内置目录里没有、用户目录里多出来的旧种类不保留（它已经没有对应的安装器）。
        return merged
    }

    public static let shared: DevToolsCatalog = DevToolsCatalog.loadBundled()

    /// 用户刷新目录后的保存位置。
    public static func userCatalogURL(paths: DevToolsPaths = .default()) -> URL {
        paths.root.appendingPathComponent("catalog.json")
    }

    /// 编码回 JSON 文件结构（用于写入 catalog.json 与再次刷新）。
    public var fileRepresentation: DevToolsCatalogFile {
        DevToolsCatalogFile(entries: entries)
    }

    public func entry(for kind: DevToolKind) -> DevToolCatalogEntry? {
        entries.first { $0.kind == kind }
    }

    public func releases(for kind: DevToolKind) -> [DevToolRelease] {
        entry(for: kind)?.releases ?? []
    }

    public func release(kind: DevToolKind, version: String) -> DevToolRelease? {
        releases(for: kind).first { $0.version == version }
    }

    public func option(kind: DevToolKind,
                       version: String,
                       method: DevInstallMethod,
                       arch: DevCPUArch = .current) -> DevInstallOption? {
        guard let release = release(kind: kind, version: version) else { return nil }
        let matchingMethod = release.options.filter { $0.method == method }
        return matchingMethod.first { $0.arch == arch }
            ?? matchingMethod.first { $0.arch == nil }
    }

    public func availableMethods(kind: DevToolKind, version: String, arch: DevCPUArch = .current) -> [DevInstallMethod] {
        guard let release = release(kind: kind, version: version) else { return [] }
        var methods: [DevInstallMethod] = []
        for option in release.options where option.arch == arch || option.arch == nil {
            if !methods.contains(option.method) { methods.append(option.method) }
        }
        return methods
    }

    /// 某个版本 + 架构下所有可安装方式及其人读说明。
    public func installChoices(kind: DevToolKind, version: String, arch: DevCPUArch = .current) -> [DevInstallChoice] {
        guard let release = release(kind: kind, version: version) else { return [] }
        return release.options
            .filter { $0.arch == arch || $0.arch == nil }
            .map { option in
                DevInstallChoice(option: option,
                                 title: option.method.title,
                                 subtitle: option.method.detail)
            }
    }
}

public struct DevInstallChoice: Hashable, Sendable {
    public var option: DevInstallOption
    public var title: String
    public var subtitle: String

    public init(option: DevInstallOption, title: String, subtitle: String) {
        self.option = option
        self.title = title
        self.subtitle = subtitle
    }
}
