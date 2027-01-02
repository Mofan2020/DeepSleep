//
//  DevToolsCatalogUpdater.swift
//  Deep Sleep
//
//  从上游刷新开发者工具的版本目录：
//    - 每个工具按各自可用的公开接口（GitHub Releases API、官方 JSON 索引、
//      下载页列表）发现最新三个版本；
//    - 以当前目录里最新版本作为模板，替换版本号得到文件名 / 镜像地址，
//      再用上游返回的大小与 SHA-256 填上校验值；
//    - 所有网络请求通过 DevCatalogHTTPFetching 注入，回归测试不连公网。
//

import Foundation

// MARK: - HTTP 抽象

public struct DevCatalogHTTPResponse: Sendable {
    public var statusCode: Int
    public var data: Data
    public var contentLength: Int64?

    public init(statusCode: Int, data: Data = Data(), contentLength: Int64? = nil) {
        self.statusCode = statusCode
        self.data = data
        self.contentLength = contentLength
    }
}

public protocol DevCatalogHTTPFetching: Sendable {
    func fetch(_ url: URL, method: String, headers: [String: String]) async throws -> DevCatalogHTTPResponse
}

public struct URLSessionCatalogFetcher: DevCatalogHTTPFetching {
    public init() {}

    public func fetch(_ url: URL, method: String, headers: [String: String]) async throws -> DevCatalogHTTPResponse {
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.httpMethod = method
        request.setValue("DeepSleep/1.0", forHTTPHeaderField: "User-Agent")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let length = http?.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
        return DevCatalogHTTPResponse(statusCode: http?.statusCode ?? 0, data: data, contentLength: length)
    }
}

// MARK: - 结果

public enum DevCatalogUpdateError: LocalizedError, Equatable {
    case http(Int, String)
    case parse(String)

    public var errorDescription: String? {
        switch self {
        case .http(let status, let url):
            return L10n.f("HTTP {0}：{1}", status, url)
        case .parse(let detail):
            return L10n.f("无法解析上游数据：{0}", detail)
        }
    }
}

public struct DevCatalogUpdateResult: Sendable {
    public var catalogFile: DevToolsCatalogFile
    public var updatedKinds: [DevToolKind]
    public var failedKinds: [DevToolKind: String]
    public var addedReleases: [String]
    public var refreshedAt: Date

    public init(catalogFile: DevToolsCatalogFile,
                updatedKinds: [DevToolKind],
                failedKinds: [DevToolKind: String],
                addedReleases: [String],
                refreshedAt: Date = Date()) {
        self.catalogFile = catalogFile
        self.updatedKinds = updatedKinds
        self.failedKinds = failedKinds
        self.addedReleases = addedReleases
        self.refreshedAt = refreshedAt
    }
}

// MARK: - 刷新器

public final class DevToolsCatalogUpdater: @unchecked Sendable {

    private let fetcher: any DevCatalogHTTPFetching
    private let maxReleasesPerKind: Int

    public init(fetcher: any DevCatalogHTTPFetching = URLSessionCatalogFetcher(),
                maxReleasesPerKind: Int = 12) {
        self.fetcher = fetcher
        self.maxReleasesPerKind = maxReleasesPerKind
    }

    /// 刷新整个目录（或指定工具）。各工具并行拉取，失败的工具有错误信息，原目录内容保持不动。
    public func refresh(current: DevToolsCatalogFile,
                        kinds: [DevToolKind]? = nil) async -> DevCatalogUpdateResult {
        var entries = current.entries
        let targets = kinds ?? entries.map { $0.kind }
        var updated: [DevToolKind] = []
        var failures: [DevToolKind: String] = [:]
        var added: [String] = []

        var existingByKind: [DevToolKind: DevToolCatalogEntry] = [:]
        for entry in entries { existingByKind[entry.kind] = entry }

        // 各工具相互独立：并行刷新，总耗时取决于最慢的那个工具，而不是 17 个相加。
        var outcomes: [DevToolKind: Result<[DevToolRelease], Error>] = [:]
        await withTaskGroup(of: (DevToolKind, Result<[DevToolRelease], Error>).self) { group in
            for kind in targets {
                guard let existing = existingByKind[kind] else { continue }
                group.addTask { [self] in
                    do {
                        let fresh = try await refreshKind(kind, entry: existing)
                        return (kind, .success(fresh ?? []))
                    } catch {
                        return (kind, .failure(error))
                    }
                }
            }
            for await (kind, result) in group {
                outcomes[kind] = result
            }
        }

        for kind in targets {
            guard let index = entries.firstIndex(where: { $0.kind == kind }),
                  let outcome = outcomes[kind] else { continue }
            let existing = entries[index]
            do {
                let fresh = try outcome.get()
                guard !fresh.isEmpty else {
                    throw DevCatalogUpdateError.parse(L10n.t("没有识别到可用版本"))
                }
                for release in fresh where !existing.releases.contains(where: { $0.version == release.version }) {
                    added.append("\(kind.displayName) \(release.version)")
                }
                let freshVersions = fresh.map { $0.version }
                var merged = fresh
                for old in existing.releases where !freshVersions.contains(old.version) {
                    merged.append(old)
                }
                if merged.count > maxReleasesPerKind {
                    merged = Array(merged.prefix(maxReleasesPerKind))
                }
                entries[index].releases = merged
                updated.append(kind)
            } catch {
                failures[kind] = error.localizedDescription
            }
        }

        var file = current
        file.entries = entries
        file.generatedAt = ISO8601DateFormatter().string(from: Date())
        return DevCatalogUpdateResult(catalogFile: file,
                                      updatedKinds: updated,
                                      failedKinds: failures,
                                      addedReleases: added)
    }

    // MARK: - 并行小工具

    /// 保序并行 map（不抛错）。
    private func concurrently<T: Sendable, R: Sendable>(_ items: [T],
                                                        _ operation: @escaping @Sendable (T) async -> R) async -> [R] {
        await withTaskGroup(of: (Int, R).self) { group in
            for (index, item) in items.enumerated() {
                group.addTask { (index, await operation(item)) }
            }
            var results = [R?](repeating: nil, count: items.count)
            for await (index, value) in group {
                results[index] = value
            }
            return results.compactMap { $0 }
        }
    }

    /// 保序并行 map（可抛错）。
    private func concurrentlyThrowing<T: Sendable, R: Sendable>(_ items: [T],
                                                                _ operation: @escaping @Sendable (T) async throws -> R) async throws -> [R] {
        try await withThrowingTaskGroup(of: (Int, R).self) { group in
            for (index, item) in items.enumerated() {
                group.addTask { (index, try await operation(item)) }
            }
            var results = [R?](repeating: nil, count: items.count)
            for try await (index, value) in group {
                results[index] = value
            }
            return results.compactMap { $0 }
        }
    }

    private func refreshKind(_ kind: DevToolKind, entry: DevToolCatalogEntry) async throws -> [DevToolRelease]? {
        guard let template = entry.releases.first else { return nil }
        switch kind {
        case .node:        return try await refreshNode(template: template)
        case .go:          return try await refreshGo(template: template)
        case .python:      return try await refreshPython(template: template)
        case .dotnet:      return try await refreshDotnet(template: template)
        case .postgres:    return try await refreshPostgres(template: template)
        case .mysql:       return try await refreshMySQL(template: template)
        case .mailpit:     return try await refreshGitHubPattern(template: template, repo: "axllent/mailpit", stripV: true)
        case .llamaCpp:    return try await refreshGitHubPattern(template: template, repo: "ggml-org/llama.cpp", stripV: false, allowPrerelease: true)
        case .caddy:       return try await refreshGitHubPattern(template: template, repo: "caddyserver/caddy", stripV: true)
        case .cloudflared: return try await refreshGitHubPattern(template: template, repo: "cloudflare/cloudflared", stripV: false)
        case .frp:         return try await refreshGitHubPattern(template: template, repo: "fatedier/frp", stripV: true)
        case .php:         return try await refreshPHP(template: template)
        case .nginx:       return try await refreshNginx(template: template)
        case .apache:      return try await refreshApache(template: template)
        case .redis:       return try await refreshRedis(template: template)
        case .dnsmasq:     return try await refreshDnsmasq(template: template)
        case .mlx:         return try await refreshMLX(template: template)
        case .git:         return try await refreshGit(template: template)
        case .composer:    return try await refreshComposer(template: template)
        case .imagemagick: return try await refreshImageMagick(template: template)
        case .sqlite:      return try await refreshSQLite(template: template)
        case .wpCli:       return try await refreshWPCli(template: template)
        case .deno:        return try await refreshGitHubPattern(template: template, repo: "denoland/deno", stripV: true)
        case .bun:         return try await refreshGitHubPattern(template: template, repo: "oven-sh/bun", stripV: false, stripPrefix: "bun-v")
        case .pnpm:        return try await refreshGitHubPattern(template: template, repo: "pnpm/pnpm", stripV: true)
        case .gh:          return try await refreshGitHubPattern(template: template, repo: "cli/cli", stripV: true)
        case .ripgrep:     return try await refreshGitHubPattern(template: template, repo: "BurntSushi/ripgrep", stripV: false)
        case .fd:          return try await refreshGitHubPattern(template: template, repo: "sharkdp/fd", stripV: true)
        case .bat:         return try await refreshGitHubPattern(template: template, repo: "sharkdp/bat", stripV: true)
        case .zoxide:      return try await refreshGitHubPattern(template: template, repo: "ajeetdsouza/zoxide", stripV: true)
        case .fzf:         return try await refreshGitHubPattern(template: template, repo: "junegunn/fzf", stripV: true)
        case .acmeSh:      return try await refreshAcmeSh(template: template)
        }
    }

    // MARK: - 网络工具

    private func data(_ urlString: String, headers: [String: String] = [:]) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw DevCatalogUpdateError.parse(urlString)
        }
        let response = try await fetcher.fetch(url, method: "GET", headers: headers)
        guard (200..<300).contains(response.statusCode) else {
            throw DevCatalogUpdateError.http(response.statusCode, urlString)
        }
        return response.data
    }

    private func text(_ urlString: String, headers: [String: String] = [:]) async throws -> String {
        String(decoding: try await data(urlString, headers: headers), as: UTF8.self)
    }

    private func json(_ urlString: String, headers: [String: String] = [:]) async throws -> Any {
        try JSONSerialization.jsonObject(with: try await data(urlString, headers: headers), options: [])
    }

    private func head(_ urlString: String) async -> (status: Int, length: Int64?) {
        guard let url = URL(string: urlString) else { return (0, nil) }
        do {
            let response = try await fetcher.fetch(url, method: "HEAD", headers: [:])
            return (response.statusCode, response.contentLength)
        } catch {
            return (0, nil)
        }
    }

    private func headLength(_ urlString: String?) async -> Int64? {
        guard let urlString, !urlString.isEmpty else { return nil }
        let result = await head(urlString)
        guard (200..<300).contains(result.status) else { return nil }
        return result.length.flatMap { $0 > 0 ? $0 : nil }
    }

    // MARK: - 版本比较与模板替换

    private func versionComponents(_ version: String) -> [Int] {
        var raw = version
        if raw.hasPrefix("v") || raw.hasPrefix("V") { raw.removeFirst() }
        if raw.hasPrefix("go") { raw.removeFirst(2) }
        return raw.split(separator: ".").map { part in
            Int(part.prefix(while: { $0.isNumber })) ?? 0
        }
    }

    private func isGreater(_ a: String, _ b: String) -> Bool {
        let left = versionComponents(a)
        let right = versionComponents(b)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r }
        }
        return false
    }

    private func sortedDesc(_ versions: [String]) -> [String] {
        versions.sorted { isGreater($0, $1) }
    }

    private func substituted(_ text: String, old: String, new: String) -> String {
        guard !old.isEmpty else { return text }
        return text.replacingOccurrences(of: old, with: new)
    }

    private func cloneOption(_ template: DevInstallOption,
                             fileName: String? = nil,
                             sizeBytes: Int64?? = nil,
                             sha256: String?? = nil,
                             md5: String?? = nil,
                             urls: [DevDownloadURL]? = nil,
                             extraParts: [DevInstallPart]? = nil) -> DevInstallOption {
        DevInstallOption(method: template.method,
                         arch: template.arch,
                         fileName: fileName ?? template.fileName,
                         archive: template.archive,
                         sizeBytes: sizeBytes ?? template.sizeBytes,
                         sha256: sha256 ?? template.sha256,
                         md5: md5 ?? template.md5,
                         urls: urls ?? template.urls,
                         stripRoot: template.stripRoot,
                         binaryHint: template.binaryHint,
                         dependsOn: template.dependsOn,
                         notes: template.notes,
                         extraParts: extraParts ?? template.extraParts,
                         normalizeExecutables: template.normalizeExecutables)
    }

    /// 用新版本号改写模板里的文件名与各条线路地址。
    private func retargetURLs(_ urls: [DevDownloadURL],
                              templateFileName: String,
                              templateVersion: String,
                              newFileName: String,
                              newVersion: String,
                              newOfficial: String) -> [DevDownloadURL] {
        let oldOfficial = urls.first(where: { $0.channel == .official })?.url ?? ""
        return urls.map { item in
            if item.channel == .official && item.url == oldOfficial {
                return DevDownloadURL(channel: item.channel, url: newOfficial)
            }
            var value = item.url
            if !oldOfficial.isEmpty, value.contains(oldOfficial) {
                value = value.replacingOccurrences(of: oldOfficial, with: newOfficial)
            }
            value = substituted(value, old: templateVersion, new: newVersion)
            value = substituted(value, old: templateFileName, new: newFileName)
            let oldEncoded = templateFileName.replacingOccurrences(of: "+", with: "%2B")
            let newEncoded = newFileName.replacingOccurrences(of: "+", with: "%2B")
            value = substituted(value, old: oldEncoded, new: newEncoded)
            return DevDownloadURL(channel: item.channel, url: value)
        }
    }

    /// 从版本列表里每个「主.次」版本线只留最新一个，按版本从高到低返回。
    private func latestPerMinorLine(_ versions: [String], limit: Int) -> [String] {
        var best: [String: String] = [:]
        for version in versions {
            let parts = versionComponents(version)
            let key = parts.prefix(2).map(String.init).joined(separator: ".")
            if let existing = best[key], !isGreater(version, existing) { continue }
            best[key] = version
        }
        return Array(best.values.sorted { isGreater($0, $1) }.prefix(limit))
    }

    // MARK: - Node.js

    private func refreshNode(template: DevToolRelease) async throws -> [DevToolRelease] {
        let index = try await json("https://nodejs.org/dist/index.json") as? [[String: Any]] ?? []
        struct Item { let version: String; let lts: Bool }
        var items: [Item] = []
        for raw in index {
            guard let rawVersion = raw["version"] as? String else { continue }
            guard !rawVersion.contains("-") else { continue }
            let files = raw["files"] as? [String] ?? []
            guard files.contains("osx-arm64-tar") else { continue }
            let version = rawVersion.hasPrefix("v") ? String(rawVersion.dropFirst()) : rawVersion
            let lts = (raw["lts"] as? String) != nil
            items.append(Item(version: version, lts: lts))
        }
        items.sort { isGreater($0.version, $1.version) }
        var chosen: [String] = []
        if let latest = items.first {
            chosen.append(latest.version)
        }
        for item in items where item.lts {
            guard chosen.count < 6 else { break }
            let major = versionComponents(item.version).first ?? 0
            let hasMajor = chosen.contains { (versionComponents($0).first ?? 0) == major }
            if !hasMajor { chosen.append(item.version) }
        }
        guard !chosen.isEmpty else { return [] }

        let built = try await concurrentlyThrowing(chosen) { version -> DevToolRelease? in
            let sumsText = try await self.text("https://nodejs.org/dist/v\(version)/SHASUMS256.txt")
            var sums: [String: String] = [:]
            for line in sumsText.split(separator: "\n") {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 2 else { continue }
                let name = parts[1].replacingOccurrences(of: "*", with: "")
                sums[String(name)] = String(parts[0]).lowercased()
            }
            let options = try await self.concurrentlyThrowing(template.options) { option -> DevInstallOption in
                let suffix = option.arch == .x86_64 ? "darwin-x64" : "darwin-arm64"
                let fileName = "node-v\(version)-\(suffix).tar.gz"
                let oldOfficial = option.urls.first(where: { $0.channel == .official })?.url ?? ""
                let official = self.substituted(oldOfficial, old: template.version, new: version)
                let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                             templateVersion: template.version, newFileName: fileName,
                                             newVersion: version, newOfficial: official)
                let size = await self.headLength(official)
                return self.cloneOption(option, fileName: fileName, sizeBytes: .some(size),
                                        sha256: .some(sums[fileName]), urls: urls)
            }
            guard !options.isEmpty else { return nil }
            return DevToolRelease(version: version, channelLabel: nil, options: options)
        }
        return built.compactMap { $0 }
    }

    // MARK: - Go

    private func refreshGo(template: DevToolRelease) async throws -> [DevToolRelease] {
        let array = try await json("https://go.dev/dl/?mode=json&include=all") as? [[String: Any]] ?? []
        let stableVersions = array.compactMap { raw -> String? in
            guard (raw["stable"] as? Bool) == true, let rawVersion = raw["version"] as? String else { return nil }
            return rawVersion.hasPrefix("go") ? String(rawVersion.dropFirst(2)) : rawVersion
        }
        let selected = Set(latestPerMinorLine(stableVersions, limit: 5))
        var seen = Set<String>()
        var releases: [DevToolRelease] = []
        for raw in array {
            guard releases.count < 5 else { break }
            guard (raw["stable"] as? Bool) == true,
                  let rawVersion = raw["version"] as? String else { continue }
            let version = rawVersion.hasPrefix("go") ? String(rawVersion.dropFirst(2)) : rawVersion
            if seen.contains(version) { continue }
            seen.insert(version)
            guard selected.contains(version) else { continue }
            let files = raw["files"] as? [[String: Any]] ?? []
            var options: [DevInstallOption] = []
            for option in template.options {
                let arch = option.arch == .x86_64 ? "amd64" : "arm64"
                guard let file = files.first(where: {
                    ($0["os"] as? String) == "darwin" &&
                    ($0["arch"] as? String) == arch &&
                    ($0["kind"] as? String) == "archive"
                }) else { continue }
                let fileName = file["filename"] as? String ?? ""
                let sha256 = file["sha256"] as? String
                let size = (file["size"] as? NSNumber)?.int64Value
                let official = "https://go.dev/dl/\(fileName)"
                let urls = retargetURLs(option.urls, templateFileName: option.fileName,
                                        templateVersion: template.version, newFileName: fileName,
                                        newVersion: version, newOfficial: official)
                options.append(cloneOption(option, fileName: fileName, sizeBytes: .some(size),
                                           sha256: .some(sha256), urls: urls))
            }
            guard !options.isEmpty else { continue }
            releases.append(DevToolRelease(version: version, channelLabel: nil, options: options))
        }
        return releases
    }

    private func templateDate(from fileName: String) -> String? {
        guard let plus = fileName.firstIndex(of: "+"),
              let dash = fileName[plus...].firstIndex(of: "-") else { return nil }
        let date = String(fileName[fileName.index(after: plus)..<dash])
        return date.count == 8 && date.allSatisfy({ $0.isNumber }) ? date : nil
    }

    // MARK: - Python（python-build-standalone）

    private func refreshPython(template: DevToolRelease) async throws -> [DevToolRelease] {
        let payload = try await json("https://api.github.com/repos/astral-sh/python-build-standalone/releases?per_page=5",
                                     headers: ["Accept": "application/vnd.github+json"])
        let rawReleases = payload as? [[String: Any]] ?? []
        let regex = try NSRegularExpression(pattern: "^cpython-([0-9]+\\.[0-9]+\\.[0-9]+)\\+([0-9]+)-(aarch64|x86_64)-apple-darwin-install_only\\.tar\\.gz$")
        struct Candidate {
            var version: String
            var date: String
            var assets: [String: (size: Int64, digest: String?, url: String)]
        }
        var byVersion: [String: Candidate] = [:]
        // 同一版本号会出现在多天的 daily build 里，选日期最大的那天（两天构建的资产不混用）。
        for release in rawReleases {
            let assets = release["assets"] as? [[String: Any]] ?? []
            for asset in assets {
                guard let name = asset["name"] as? String else { continue }
                let range = NSRange(name.startIndex..., in: name)
                guard let match = regex.firstMatch(in: name, range: range) else { continue }
                func group(_ index: Int) -> String {
                    guard let r = Range(match.range(at: index), in: name) else { return "" }
                    return String(name[r])
                }
                let version = group(1), date = group(2), arch = group(3)
                let existing = byVersion[version]
                // 版本号相同取日期最大的那一批；不同日期混在一起的丢弃旧的。
                if let existing, date < existing.date { continue }
                if let existing, date > existing.date {
                    byVersion[version] = Candidate(version: version, date: date, assets: [:])
                }
                let size = (asset["size"] as? NSNumber)?.int64Value ?? 0
                let digestRaw = asset["digest"] as? String
                let digest = digestRaw?.hasPrefix("sha256:") == true ? String(digestRaw!.dropFirst(7)) : nil
                let url = asset["browser_download_url"] as? String ?? ""
                var candidate = byVersion[version] ?? Candidate(version: version, date: date, assets: [:])
                candidate.date = date
                candidate.assets[arch] = (size, digest, url)
                byVersion[version] = candidate
            }
        }
        // 每个次版本线取最新，再取总排名前三。
        var latestPerMinor: [String: Candidate] = [:]
        for (_, candidate) in byVersion {
            let parts = versionComponents(candidate.version)
            let minorKey = parts.prefix(2).map(String.init).joined(separator: ".")
            if let existing = latestPerMinor[minorKey], !isGreater(candidate.version, existing.version) { continue }
            latestPerMinor[minorKey] = candidate
        }
        let ordered = latestPerMinor.values.sorted { isGreater($0.version, $1.version) }.prefix(5)

        var releases: [DevToolRelease] = []
        for candidate in ordered {
            var options: [DevInstallOption] = []
            for option in template.options {
                let archKey = option.arch == .x86_64 ? "x86_64" : "aarch64"
                guard let asset = candidate.assets[archKey] else { continue }
                let fileName = "cpython-\(candidate.version)+\(candidate.date)-\(archKey)-apple-darwin-install_only.tar.gz"
                let oldOfficial = option.urls.first(where: { $0.channel == .official })?.url ?? ""
                var urls = retargetURLs(option.urls, templateFileName: option.fileName,
                                        templateVersion: template.version, newFileName: fileName,
                                        newVersion: candidate.version, newOfficial: asset.url)
                if let oldDate = templateDate(from: option.fileName), oldDate != candidate.date {
                    urls = urls.map { item in
                        guard item.channel == .chinaMirror else { return item }
                        return DevDownloadURL(channel: item.channel,
                                              url: item.url.replacingOccurrences(of: oldDate, with: candidate.date))
                    }
                }
                options.append(cloneOption(option, fileName: fileName,
                                           sizeBytes: .some(asset.size > 0 ? asset.size : nil),
                                           sha256: .some(asset.digest), urls: urls))
            }
            guard !options.isEmpty else { continue }
            releases.append(DevToolRelease(version: candidate.version,
                                           channelLabel: template.channelLabel,
                                           options: options))
        }
        return releases
    }

    // MARK: - .NET

    private func refreshDotnet(template: DevToolRelease) async throws -> [DevToolRelease] {
        let indexObj = try await json("https://builds.dotnet.microsoft.com/dotnet/release-metadata/releases-index.json")
        let channels = (indexObj as? [String: Any])?["releases-index"] as? [[String: Any]] ?? []
        let sortedChannels = channels.sorted {
            isGreater(($0["channel-version"] as? String) ?? "0", ($1["channel-version"] as? String) ?? "0")
        }
        let activeChannels = Array(sortedChannels.filter {
            ($0["support-phase"] as? String) != "eol"
        }.prefix(5))
        let built = try await concurrentlyThrowing(activeChannels) { channel -> DevToolRelease? in
            guard let releasesURL = channel["releases.json"] as? String else { return nil }
            let detail = try await self.json(releasesURL) as? [String: Any]
            let list = detail?["releases"] as? [[String: Any]] ?? []
            guard let first = list.first,
                  let sdk = first["sdk"] as? [String: Any],
                  let version = sdk["version"] as? String,
                  let files = sdk["files"] as? [[String: Any]] else { return nil }
            var options: [DevInstallOption] = []
            for option in template.options {
                let rid = option.arch == .x86_64 ? "osx-x64" : "osx-arm64"
                guard let file = files.first(where: {
                    ($0["rid"] as? String) == rid && (($0["name"] as? String) ?? "").hasSuffix(".tar.gz")
                }) else { continue }
                let fileName = file["name"] as? String ?? ""
                let official = file["url"] as? String ?? ""
                let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                             templateVersion: template.version, newFileName: fileName,
                                             newVersion: version, newOfficial: official)
                // 微软 CDN 对 URLSession 的 HEAD 返回的 Content-Length 不可信（实测 20 字节），
                // 大小留空，由下载器按流式写入统计。
                options.append(self.cloneOption(option, fileName: fileName, sizeBytes: .some(nil),
                                                sha256: .some(nil), urls: urls))
            }
            guard !options.isEmpty else { return nil }
            let label = (channel["release-type"] as? String)?.uppercased()
            return DevToolRelease(version: version, channelLabel: label, options: options)
        }
        return built.compactMap { $0 }
    }

    // MARK: - PostgreSQL（EDB 二进制）

    private func refreshPostgres(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://www.enterprisedb.com/downloads/postgres-postgresql-downloads")
        let regex = try NSRegularExpression(pattern: "postgresql-([0-9]+(?:\\.[0-9]+)?)-[0-9]+-windows-x64\\.exe")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            versions.insert(ns.substring(with: match.range(at: 1)))
        }
        let ordered = sortedDesc(Array(versions))
        guard let option = template.options.first else { return [] }
        let built = await concurrently(Array(ordered.prefix(5))) { version -> DevToolRelease? in
            var found: (name: String, url: String, size: Int64?)? = nil
            // EDB 保留旧 build 的下载地址，必须从高到低探测，取最大的可用 build 序号。
            for build in stride(from: 8, through: 1, by: -1) {
                let name = "postgresql-\(version)-\(build)-osx-binaries.zip"
                let url = "https://get.enterprisedb.com/postgresql/\(name)"
                let probe = await self.head(url)
                if probe.status == 200 {
                    found = (name, url, probe.length)
                    break
                }
            }
            guard let found else { return nil }
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: found.name,
                                         newVersion: version, newOfficial: found.url)
            let sizeValue: Int64? = (found.size ?? 0) > 0 ? found.size : nil
            let cloned = self.cloneOption(option, fileName: found.name,
                                          sizeBytes: .some(sizeValue),
                                          sha256: .some(nil), urls: urls)
            return DevToolRelease(version: version, channelLabel: nil, options: [cloned])
        }
        return built.compactMap { $0 }
    }

    // MARK: - MySQL

    private func refreshMySQL(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://dev.mysql.com/downloads/mysql/")
        let regex = try NSRegularExpression(pattern: "<option[^>]*>\\s*([0-9]+\\.[0-9]+\\.[0-9]+)\\.[0-9]+")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            versions.insert(ns.substring(with: match.range(at: 1)))
        }
        let ordered = sortedDesc(Array(versions))
        guard let option = template.options.first else { return [] }
        let templatePlatform = option.fileName
            .replacingOccurrences(of: "mysql-\(template.version)-", with: "")
            .replacingOccurrences(of: "-arm64.tar.gz", with: "")
        let platforms = [templatePlatform, "macos15", "macos16", "macos14"].reduce(into: [String]()) { list, value in
            if !value.isEmpty && !list.contains(value) { list.append(value) }
        }
        let built = await concurrently(Array(ordered.prefix(5))) { version -> DevToolRelease? in
            let parts = self.versionComponents(version)
            guard parts.count >= 2 else { return nil }
            let majorMinor = "\(parts[0]).\(parts[1])"
            for platform in platforms {
                let name = "mysql-\(version)-\(platform)-arm64.tar.gz"
                let url = "https://cdn.mysql.com/Downloads/MySQL-\(majorMinor)/\(name)"
                let probe = await self.head(url)
                guard probe.status == 200 else { continue }
                let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                             templateVersion: template.version, newFileName: name,
                                             newVersion: version, newOfficial: url)
                let cloned = self.cloneOption(option, fileName: name,
                                              sizeBytes: .some(probe.length), sha256: .some(nil),
                                              md5: .some(nil), urls: urls)
                return DevToolRelease(version: version, channelLabel: nil, options: [cloned])
            }
            return nil
        }
        return built.compactMap { $0 }
    }

    // MARK: - GitHub Releases 模式

    private struct GitHubAsset {
        var name: String
        var size: Int64
        var digest: String?
        var url: String
    }

    private struct GitHubReleaseInfo {
        var tag: String
        var prerelease: Bool
        var draft: Bool
        var assets: [GitHubAsset]
    }

    private func githubReleases(repo: String) async throws -> [GitHubReleaseInfo] {
        let payload = try await json("https://api.github.com/repos/\(repo)/releases?per_page=15",
                                     headers: ["Accept": "application/vnd.github+json"])
        let list = payload as? [[String: Any]] ?? []
        return list.compactMap { raw in
            guard let tag = raw["tag_name"] as? String else { return nil }
            let assets = (raw["assets"] as? [[String: Any]] ?? []).compactMap { item -> GitHubAsset? in
                guard let name = item["name"] as? String,
                      let url = item["browser_download_url"] as? String else { return nil }
                let digestRaw = item["digest"] as? String
                let digest = digestRaw?.hasPrefix("sha256:") == true ? String(digestRaw!.dropFirst(7)) : nil
                return GitHubAsset(name: name, size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                                   digest: digest, url: url)
            }
            return GitHubReleaseInfo(tag: tag,
                                     prerelease: (raw["prerelease"] as? Bool) ?? false,
                                     draft: (raw["draft"] as? Bool) ?? false,
                                     assets: assets)
        }
    }

    private func refreshGitHubPattern(template: DevToolRelease, repo: String, stripV: Bool,
                                      allowPrerelease: Bool = false,
                                      stripPrefix: String? = nil) async throws -> [DevToolRelease] {
        let list = try await githubReleases(repo: repo)
        var result: [DevToolRelease] = []
        for release in list {
            guard result.count < 5 else { break }
            if release.draft { continue }
            if release.prerelease && !allowPrerelease { continue }
            // 允许预发布的上游（llama.cpp 每个构建都标成 prerelease）依然跳过 rc/beta 这类候选名。
            if allowPrerelease {
                let loweredTag = release.tag.lowercased()
                if loweredTag.contains("rc") || loweredTag.contains("beta") || loweredTag.contains("alpha") { continue }
            }
            var version = release.tag
            if let stripPrefix, version.hasPrefix(stripPrefix) {
                version.removeFirst(stripPrefix.count)
            } else if stripV, version.hasPrefix("v") {
                version.removeFirst()
            }
            let lowered = version.lowercased()
            if lowered.contains("alpha") || lowered.contains("beta") || lowered.contains("rc") { continue }
            var options: [DevInstallOption] = []
            for option in template.options {
                let newFileName = substituted(option.fileName, old: template.version, new: version)
                guard let asset = release.assets.first(where: { $0.name == newFileName }) else { continue }
                let urls = retargetURLs(option.urls, templateFileName: option.fileName,
                                        templateVersion: template.version, newFileName: newFileName,
                                        newVersion: version, newOfficial: asset.url)
                options.append(cloneOption(option, fileName: newFileName,
                                           sizeBytes: .some(asset.size > 0 ? asset.size : nil),
                                           sha256: .some(asset.digest), urls: urls))
            }
            guard !options.isEmpty else { continue }
            if template.options.contains(where: { $0.arch == .arm64 }),
               !options.contains(where: { $0.arch == .arm64 }) { continue }
            result.append(DevToolRelease(version: version, channelLabel: nil, options: options))
        }
        return result
    }

    // MARK: - PHP（static-php.dev）

    private func refreshPHP(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://dl.static-php.dev/static-php-cli/bulk/")
        let regex = try NSRegularExpression(pattern: "php-([0-9]+(?:\\.[0-9]+)+)-(cli|fpm)-macos-aarch64\\.tar\\.gz")
        let ns = html as NSString
        var available: [String: Set<String>] = [:]
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let version = ns.substring(with: match.range(at: 1))
            let kind = ns.substring(with: match.range(at: 2))
            available[version, default: []].insert(kind)
        }
        let allVersions = available.filter { $0.value.contains("cli") && $0.value.contains("fpm") }.map { $0.key }
        let ordered = latestPerMinorLine(allVersions, limit: 5)
        guard let option = template.options.first else { return [] }
        let built = try await concurrentlyThrowing(ordered) { version -> DevToolRelease in
            let cliName = "php-\(version)-cli-macos-aarch64.tar.gz"
            let fpmName = "php-\(version)-fpm-macos-aarch64.tar.gz"
            let cliURL = "https://dl.static-php.dev/static-php-cli/bulk/\(cliName)"
            let fpmURL = "https://dl.static-php.dev/static-php-cli/bulk/\(fpmName)"
            async let cliHead = self.headLength(cliURL)
            async let fpmHead = self.headLength(fpmURL)
            let (cliSize, fpmSize) = await (cliHead, fpmHead)
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: cliName,
                                         newVersion: version, newOfficial: cliURL)
            let extra = [DevInstallPart(fileName: fpmName, archive: option.archive,
                                        sizeBytes: fpmSize, sha256: nil, md5: nil,
                                        urls: [DevDownloadURL(channel: .official, url: fpmURL)],
                                        stripRoot: true)]
            let cloned = self.cloneOption(option, fileName: cliName, sizeBytes: .some(cliSize),
                                          sha256: .some(nil), urls: urls, extraParts: extra)
            // 同时保留源码编译入口：从 php.net 官方源码包编译，可自选扩展。
            let sourceName = "php-\(version).tar.xz"
            let sourceURL = "https://www.php.net/distributions/\(sourceName)"
            let sourceSize = await self.headLength(sourceURL)
            let sourceOption = DevInstallOption(
                method: .sourceBuild, arch: .arm64, fileName: sourceName,
                archive: .tarXz, sizeBytes: sourceSize, sha256: nil,
                urls: [DevDownloadURL(channel: .official, url: sourceURL)],
                stripRoot: true, normalizeExecutables: true)
            return DevToolRelease(version: version, channelLabel: nil, options: [cloned, sourceOption])
        }
        return built
    }

    // MARK: - Nginx / Apache / Redis / dnsmasq（源码包）

    private func refreshNginx(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://nginx.org/download/")
        let regex = try NSRegularExpression(pattern: "nginx-([0-9]+\\.[0-9]+\\.[0-9]+)\\.tar\\.gz")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            versions.insert(ns.substring(with: match.range(at: 1)))
        }
        // 稳定版是偶数次版本号（1.30.x），主线版是奇数（1.31.x）。
        // 目录里保留最新主线版与各稳定版本线的最新版，版本更全。
        let all = Array(versions)
        let stable = all.filter { versionComponents($0).count >= 2 && versionComponents($0)[1] % 2 == 0 }
        let mainline = all.filter { versionComponents($0).count >= 2 && versionComponents($0)[1] % 2 == 1 }
        let stableLines = latestPerMinorLine(stable, limit: 4)
        let mainlineLines = latestPerMinorLine(mainline, limit: 1)
        var chosen: [String] = []
        if let first = stableLines.first { chosen.append(first) }
        if let first = mainlineLines.first { chosen.append(first) }
        for line in stableLines.dropFirst() where chosen.count < 6 { chosen.append(line) }
        guard let option = template.options.first else { return [] }
        let built = try await concurrentlyThrowing(chosen) { version -> DevToolRelease in
            let name = "nginx-\(version).tar.gz"
            let url = "https://nginx.org/download/\(name)"
            let size = await self.headLength(url)
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: name,
                                         newVersion: version, newOfficial: url)
            return DevToolRelease(version: version, channelLabel: nil,
                                  options: [self.cloneOption(option, fileName: name,
                                                             sizeBytes: .some(size), sha256: .some(nil),
                                                             urls: urls)])
        }
        return built
    }

    private func refreshApache(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://dlcdn.apache.org/httpd/")
        let regex = try NSRegularExpression(pattern: "httpd-(2\\.4\\.[0-9]+)\\.tar\\.bz2")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            versions.insert(ns.substring(with: match.range(at: 1)))
        }
        guard let option = template.options.first else { return [] }
        let picked = Array(sortedDesc(Array(versions)).prefix(5))
        let built = try await concurrentlyThrowing(picked) { version -> DevToolRelease in
            let name = "httpd-\(version).tar.bz2"
            let url = "https://dlcdn.apache.org/httpd/\(name)"
            let size = await self.headLength(url)
            var sha: String? = nil
            if let sumText = try? await self.text("\(url).sha256") {
                let first = sumText.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
                if first.count == 64, first.allSatisfy({ $0.isHexDigit }) { sha = first.lowercased() }
            }
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: name,
                                         newVersion: version, newOfficial: url)
            return DevToolRelease(version: version, channelLabel: nil,
                                  options: [self.cloneOption(option, fileName: name,
                                                             sizeBytes: .some(size), sha256: .some(sha),
                                                             urls: urls)])
        }
        return built
    }

    private func refreshRedis(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://download.redis.io/releases/")
        let regex = try NSRegularExpression(pattern: "redis-([0-9]+\\.[0-9]+\\.[0-9]+)\\.tar\\.gz")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            versions.insert(ns.substring(with: match.range(at: 1)))
        }
        guard let option = template.options.first else { return [] }
        let picked = latestPerMinorLine(Array(versions), limit: 5)
        let built = try await concurrentlyThrowing(picked) { version -> DevToolRelease in
            let name = "redis-\(version).tar.gz"
            let url = "https://download.redis.io/releases/\(name)"
            let size = await self.headLength(url)
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: name,
                                         newVersion: version, newOfficial: url)
            return DevToolRelease(version: version, channelLabel: nil,
                                  options: [self.cloneOption(option, fileName: name,
                                                             sizeBytes: .some(size), sha256: .some(nil),
                                                             urls: urls)])
        }
        return built
    }

    private func refreshDnsmasq(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://thekelleys.org.uk/dnsmasq/")
        let regex = try NSRegularExpression(pattern: "dnsmasq-([0-9]+(?:\\.[0-9]+){1,2})\\.tar\\.gz")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let version = ns.substring(with: match.range(at: 1))
            // 忽略 2.93rc 这类候选版（正则本身只匹配纯数字版本）。
            versions.insert(version)
        }
        guard let option = template.options.first else { return [] }
        let picked = latestPerMinorLine(Array(versions), limit: 5)
        let built = try await concurrentlyThrowing(picked) { version -> DevToolRelease in
            let name = "dnsmasq-\(version).tar.gz"
            let url = "https://thekelleys.org.uk/dnsmasq/\(name)"
            let size = await self.headLength(url)
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: name,
                                         newVersion: version, newOfficial: url)
            return DevToolRelease(version: version, channelLabel: nil,
                                  options: [self.cloneOption(option, fileName: name,
                                                             sizeBytes: .some(size), sha256: .some(nil),
                                                             urls: urls)])
        }
        return built
    }

    // MARK: - MLX（PyPI）

    private func refreshMLX(template: DevToolRelease) async throws -> [DevToolRelease] {
        let payload = try await json("https://pypi.org/pypi/mlx/json") as? [String: Any]
        let info = payload?["info"] as? [String: Any]
        guard let version = info?["version"] as? String, !version.isEmpty else { return [] }
        return [DevToolRelease(version: version, channelLabel: template.channelLabel, options: template.options)]
    }

    // MARK: - 命令行工具（git / composer / imagemagick / sqlite / wp-cli）

    private func refreshGit(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://mirrors.edge.kernel.org/pub/software/scm/git/")
        let regex = try NSRegularExpression(pattern: "git-([0-9]+(?:\\.[0-9]+){2})\\.tar\\.xz")
        let ns = html as NSString
        var versions = Set<String>()
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            versions.insert(ns.substring(with: match.range(at: 1)))
        }
        guard let option = template.options.first else { return [] }
        let picked = latestPerMinorLine(Array(versions), limit: 4)
        let built = try await concurrentlyThrowing(picked) { version -> DevToolRelease in
            let name = "git-\(version).tar.xz"
            let url = "https://mirrors.edge.kernel.org/pub/software/scm/git/\(name)"
            let size = await self.headLength(url)
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: name,
                                         newVersion: version, newOfficial: url)
            return DevToolRelease(version: version, channelLabel: nil,
                                  options: [self.cloneOption(option, fileName: name,
                                                             sizeBytes: .some(size), sha256: .some(nil),
                                                             urls: urls)])
        }
        return built
    }

    private func refreshComposer(template: DevToolRelease) async throws -> [DevToolRelease] {
        let payload = try await json("https://getcomposer.org/versions")
        guard let object = payload as? [String: Any],
              let stable = object["stable"] as? [[String: Any]],
              let first = stable.first,
              let version = first["version"] as? String, !version.isEmpty,
              let option = template.options.first else { return [] }
        let url = "https://getcomposer.org/download/\(version)/composer.phar"
        let size = await headLength(url)
        var sha: String? = nil
        if let sumText = try? await text("https://getcomposer.org/download/\(version)/composer.phar.sha256sum") {
            let token = sumText.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? ""
            if token.count == 64, token.allSatisfy({ $0.isHexDigit }) { sha = token.lowercased() }
        }
        return [DevToolRelease(version: version, channelLabel: nil,
                               options: [cloneOption(option, fileName: option.fileName,
                                                     sizeBytes: .some(size), sha256: .some(sha),
                                                     urls: [DevDownloadURL(channel: .official, url: url)])])]
    }

    private func refreshImageMagick(template: DevToolRelease) async throws -> [DevToolRelease] {
        let list = try await githubReleases(repo: "ImageMagick/ImageMagick")
        var result: [DevToolRelease] = []
        for release in list where result.count < 5 {
            if release.draft || release.prerelease { continue }
            let tag = release.tag
            if tag.lowercased().contains("rc") || tag.lowercased().contains("beta") { continue }
            let prefix = "ImageMagick-\(tag)-portable-Q16-macos-"
            guard let asset = release.assets.first(where: { $0.name == prefix + "arm64.tar.xz" }),
                  let option = template.options.first else { continue }
            let cloned = cloneOption(option, fileName: asset.name,
                                     sizeBytes: .some(asset.size > 0 ? asset.size : nil),
                                     sha256: .some(asset.digest),
                                     urls: [DevDownloadURL(channel: .official, url: asset.url)])
            result.append(DevToolRelease(version: tag, channelLabel: nil, options: [cloned]))
        }
        return result
    }

    private func refreshSQLite(template: DevToolRelease) async throws -> [DevToolRelease] {
        let html = try await text("https://sqlite.org/download.html")
        let regex = try NSRegularExpression(pattern: "PRODUCT,([0-9]+(?:\\.[0-9]+)+),([0-9]{4})/sqlite-tools-osx-arm64-([0-9]+)\\.zip,([0-9]+)")
        let ns = html as NSString
        var seen = Set<String>()
        var result: [DevToolRelease] = []
        guard let option = template.options.first else { return [] }
        for match in regex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let version = ns.substring(with: match.range(at: 1))
            guard !seen.contains(version) else { continue }
            seen.insert(version)
            let year = ns.substring(with: match.range(at: 2))
            let code = ns.substring(with: match.range(at: 3))
            let size = Int64(ns.substring(with: match.range(at: 4)))
            let name = "sqlite-tools-osx-arm64-\(code).zip"
            let url = "https://sqlite.org/\(year)/\(name)"
            let cloned = cloneOption(option, fileName: name,
                                     sizeBytes: .some(size), sha256: .some(nil),
                                     urls: [DevDownloadURL(channel: .official, url: url)])
            result.append(DevToolRelease(version: version, channelLabel: nil, options: [cloned]))
            if result.count >= 3 { break }
        }
        return result
    }

    private func refreshWPCli(template: DevToolRelease) async throws -> [DevToolRelease] {
        let list = try await githubReleases(repo: "wp-cli/wp-cli")
        var result: [DevToolRelease] = []
        for release in list where result.count < 4 {
            if release.draft || release.prerelease { continue }
            var version = release.tag
            if version.hasPrefix("v") { version.removeFirst() }
            let assetName = "wp-cli-\(version).phar"
            guard let asset = release.assets.first(where: { $0.name == assetName }),
                  let option = template.options.first else { continue }
            let cloned = cloneOption(option, fileName: option.fileName,
                                     sizeBytes: .some(asset.size > 0 ? asset.size : nil),
                                     sha256: .some(asset.digest),
                                     urls: [DevDownloadURL(channel: .official, url: asset.url)])
            result.append(DevToolRelease(version: version, channelLabel: nil, options: [cloned]))
        }
        return result
    }

    // MARK: - acme.sh

    /// acme.sh 的 Release 不带资产，版本来自仓库标签，下载地址是标签的源码归档。
    private func refreshAcmeSh(template: DevToolRelease) async throws -> [DevToolRelease] {
        let payload = try await json("https://api.github.com/repos/acmesh-official/acme.sh/tags?per_page=30",
                                     headers: ["Accept": "application/vnd.github+json"])
        let tags = payload as? [[String: Any]] ?? []
        var versions: [String] = []
        for tag in tags {
            guard let name = tag["name"] as? String else { continue }
            let version = name.hasPrefix("v") ? String(name.dropFirst()) : name
            let parts = version.split(separator: ".")
            guard parts.count == 3, parts.allSatisfy({ Int($0) != nil }) else { continue }
            versions.append(version)
        }
        guard let option = template.options.first else { return [] }
        let picked = latestPerMinorLine(versions, limit: 4)
        let built = try await concurrentlyThrowing(picked) { version -> DevToolRelease in
            let fileName = "acme.sh-\(version).tar.gz"
            let url = "https://github.com/acmesh-official/acme.sh/archive/refs/tags/v\(version).tar.gz"
            let size = await self.headLength("https://codeload.github.com/acmesh-official/acme.sh/tar.gz/refs/tags/v\(version)")
            let urls = self.retargetURLs(option.urls, templateFileName: option.fileName,
                                         templateVersion: template.version, newFileName: fileName,
                                         newVersion: version, newOfficial: url)
            return DevToolRelease(version: version, channelLabel: nil,
                                  options: [self.cloneOption(option, fileName: fileName,
                                                             sizeBytes: .some(size), sha256: .some(nil),
                                                             urls: urls)])
        }
        return built
    }
}
