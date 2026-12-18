//
//  DevToolsRoutes.swift
//  Deep Sleep
//
//  下载线路：把一条「逻辑资源」展开成多个候选 URL（官方 / 国内镜像 / GitHub 加速），
//  运行时可自动测速并按最快可用线路排序。
//
//  为什么需要这一层：
//    - GitHub 在中国大陆直连质量很差，必须有多组加速前缀可切换；
//    - node / go / python 等还有专门的国内镜像；
//    - 线路是否可用因网络环境而异，不能在代码里写死「哪一条最快」，
//      只能运行时探测 + 失败自动换线。
//

import Foundation

// MARK: - 候选线路

public struct DevRouteCandidate: Hashable, Sendable {
    public let channel: DevDownloadChannel
    public let url: URL
    public let label: String

    public init(channel: DevDownloadChannel, url: URL, label: String) {
        self.channel = channel
        self.url = url
        self.label = label
    }
}

// MARK: - 线路规划

public enum DevToolsRoutePlanner {

    /// 内置 GitHub 加速前缀（按常见程度排序，实际顺序由运行时测速决定）。
    ///
    /// 单独集中在这里，方便后续增删；用户在设置里填写的自定义前缀会排在最前。
    public static let builtInGitHubProxyPrefixes: [String] = [
        "https://ghfast.top/",
        "https://gh-proxy.com/",
        "https://ghproxy.net/",
        "https://github.moeyy.xyz/",
        "https://gh.llkk.cc/",
        "https://ghproxy.cc/",
        "https://gh.ddlc.top/",
        "https://hub.gitmirror.com/",
        "https://ghproxy.imciel.com/",
        "https://gh.6github.com/",
        "https://mirror.ghproxy.com/",
        "https://ghp.ci/"
    ]

    /// 运行时可以用测试替换。
    public static var proxyPrefixesProvider: () -> [String] = {
        builtInGitHubProxyPrefixes
    }

    public static func effectiveProxyPrefixes(custom: String?) -> [String] {
        var list: [String] = []
        if let custom {
            let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                list.append(trimmed.hasSuffix("/") ? trimmed : trimmed + "/")
            }
        }
        for prefix in proxyPrefixesProvider() where !list.contains(prefix) {
            list.append(prefix)
        }
        return list
    }

    public static func isGitHubAssetURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host == "www.github.com" || host == "objects.githubusercontent.com"
    }

    private static func proxied(_ original: URL, prefix: String) -> URL? {
        let joined = prefix + original.absoluteString
        return URL(string: joined)
    }

    /// 展开候选线路。
    public static func candidates(option: DevInstallOption,
                                  policy: DevDownloadPolicy,
                                  customProxyPrefix: String? = nil) -> [DevRouteCandidate] {
        let proxies = effectiveProxyPrefixes(custom: customProxyPrefix)
        var chinaMirrors: [DevRouteCandidate] = []
        var proxyCandidates: [DevRouteCandidate] = []
        var official: [DevRouteCandidate] = []
        var custom: [DevRouteCandidate] = []
        var seen = Set<String>()

        func append(_ list: inout [DevRouteCandidate], _ url: URL, _ channel: DevDownloadChannel, _ label: String) {
            let key = url.absoluteString
            guard !seen.contains(key) else { return }
            seen.insert(key)
            list.append(DevRouteCandidate(channel: channel, url: url, label: label))
        }

        for item in option.urls {
            guard let url = URL(string: item.url) else { continue }
            switch item.channel {
            case .official:
                append(&official, url, .official, "官方")
                if isGitHubAssetURL(url), policy != .officialOnly {
                    for prefix in proxies {
                        if let mirrored = proxied(url, prefix: prefix) {
                            let host = URL(string: prefix)?.host ?? prefix
                            append(&proxyCandidates, mirrored, .githubProxy, host)
                        }
                    }
                }
            case .chinaMirror:
                if policy != .officialOnly {
                    append(&chinaMirrors, url, .chinaMirror, url.host ?? "国内镜像")
                }
            case .githubProxy:
                if policy != .officialOnly {
                    append(&proxyCandidates, url, .githubProxy, url.host ?? "GitHub 加速")
                }
            case .custom:
                if policy != .officialOnly {
                    append(&custom, url, .custom, "自定义")
                }
            }
        }

        switch policy {
        case .officialOnly:
            return official
        case .chinaFirst:
            return chinaMirrors + proxyCandidates + custom + official
        case .automatic:
            // 自动模式下先测速；静态顺序作为兜底：国内镜像 > 自定义 > GitHub 加速 > 官方。
            return chinaMirrors + custom + proxyCandidates + official
        }
    }
}

// MARK: - 传输协议

public struct DevRouteProbeResult: Sendable, Equatable {
    public var ok: Bool
    public var latencyMs: Int?
    public var statusCode: Int?
    public var failure: String?

    public init(ok: Bool, latencyMs: Int? = nil, statusCode: Int? = nil, failure: String? = nil) {
        self.ok = ok
        self.latencyMs = latencyMs
        self.statusCode = statusCode
        self.failure = failure
    }
}

public struct DevHTTPHeadResult: Sendable, Equatable {
    public var statusCode: Int
    public var contentLength: Int64?
    public var acceptsRanges: Bool

    public init(statusCode: Int, contentLength: Int64? = nil, acceptsRanges: Bool = false) {
        self.statusCode = statusCode
        self.contentLength = contentLength
        self.acceptsRanges = acceptsRanges
    }
}

public struct DevHTTPGetResult: Sendable {
    public var statusCode: Int
    public var data: Data
    public var contentRangeTotal: Int64?

    public init(statusCode: Int, data: Data, contentRangeTotal: Int64? = nil) {
        self.statusCode = statusCode
        self.data = data
        self.contentRangeTotal = contentRangeTotal
    }
}

public protocol DevHTTPTransport: Sendable {
    /// 轻量探测：测首字节耗时与状态，能取消，不整文件下载。
    func probe(url: URL, timeout: TimeInterval) async -> DevRouteProbeResult
    func head(url: URL, timeout: TimeInterval) async throws -> DevHTTPHeadResult
    func get(url: URL, byteRange: ClosedRange<Int64>?, timeout: TimeInterval) async throws -> DevHTTPGetResult
}

// MARK: - 线路选择器

public actor DevRouteSelector {

    private struct Stat: Sendable {
        var failures: Int = 0
        var successCount: Int = 0
        var latencyMs: Int?
    }

    private let transport: any DevHTTPTransport
    private var stats: [String: Stat] = [:]

    public init(transport: any DevHTTPTransport) {
        self.transport = transport
    }

    public func recordSuccess(url: String, latencyMs: Int? = nil) {
        var stat = stats[url] ?? Stat()
        stat.failures = 0
        stat.successCount += 1
        if let latencyMs { stat.latencyMs = latencyMs }
        stats[url] = stat
    }

    public func recordFailure(url: String) {
        var stat = stats[url] ?? Stat()
        stat.failures += 1
        stats[url] = stat
    }

    public func penalty(for url: String) -> Int {
        stats[url]?.failures ?? 0
    }

    /// 并行探测前 `probeLimit` 条候选，返回按「可用、延迟、历史失败次数、原顺序」排序的列表。
    /// 若没有一条探测成功，则保持原顺序（交给下载阶段自己试）。
    public func rankedCandidates(_ candidates: [DevRouteCandidate],
                                 probeLimit: Int = 6,
                                 probeTimeout: TimeInterval = 5) async -> [DevRouteCandidate] {
        guard !candidates.isEmpty else { return [] }
        let count = min(probeLimit, candidates.count)
        let probeSlice = Array(candidates.prefix(count))
        let rest = Array(candidates.dropFirst(count))
        let transport = self.transport

        var probeResults: [Int: DevRouteProbeResult] = [:]
        await withTaskGroup(of: (Int, DevRouteProbeResult).self) { group in
            for (index, candidate) in probeSlice.enumerated() {
                group.addTask {
                    let result = await transport.probe(url: candidate.url, timeout: probeTimeout)
                    return (index, result)
                }
            }
            for await (index, result) in group {
                probeResults[index] = result
            }
        }

        var anySuccess = false
        for (index, result) in probeResults {
            let key = probeSlice[index].url.absoluteString
            if result.ok {
                anySuccess = true
                var stat = stats[key] ?? Stat()
                stat.failures = 0
                stat.successCount += 1
                stat.latencyMs = result.latencyMs
                stats[key] = stat
            } else {
                var stat = stats[key] ?? Stat()
                stat.failures += 1
                stats[key] = stat
            }
        }

        guard anySuccess else { return candidates }

        let sorted = probeSlice.enumerated().sorted { lhs, rhs in
            let l = probeResults[lhs.offset] ?? DevRouteProbeResult(ok: false)
            let r = probeResults[rhs.offset] ?? DevRouteProbeResult(ok: false)
            if l.ok != r.ok { return l.ok && !r.ok }
            let lLatency = l.latencyMs ?? Int.max
            let rLatency = r.latencyMs ?? Int.max
            if lLatency != rLatency { return lLatency < rLatency }
            let lPenalty = stats[lhs.element.url.absoluteString]?.failures ?? 0
            let rPenalty = stats[rhs.element.url.absoluteString]?.failures ?? 0
            if lPenalty != rPenalty { return lPenalty < rPenalty }
            return lhs.offset < rhs.offset
        }.map { $0.element }

        return sorted + rest
    }
}
