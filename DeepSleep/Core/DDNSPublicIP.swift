//
//  DDNSPublicIP.swift
//  Deep Sleep
//
//  查询本机公网 IPv4 / IPv6 地址：多个来源按顺序回退，返回前用
//  `inet_pton` 校验地址族（防止某个来源把 HTML 错误页或另一族地址当结果）。
//
//  服务层通过 `DDNSIPProvider` 注入；测试里替换成固定 IP 或模拟失败，
//  只有应用的共享服务会用默认实现去真实查询。
//

import Foundation
import Darwin

public typealias DDNSIPProvider = @Sendable (DDNSAddressFamily) async throws -> String

public enum DDNSIPFetchError: Error, LocalizedError, Equatable, Sendable {
    case invalidAddress(String)
    case allSourcesFailed(family: DDNSAddressFamily, reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress(let family):
            return L10n.f("没有拿到合法的 {0} 地址", family)
        case .allSourcesFailed(let family, let reason):
            if reason.isEmpty {
                return L10n.f("获取公网 {0} 失败", family.displayName)
            }
            return L10n.f("获取公网 {0} 失败：{1}", family.displayName, shortDDNSText(reason))
        }
    }
}

public enum DDNSIPAddress {

    /// 校验并归一化公网地址文本；不是对应地址族的合法地址时返回 nil。
    public static func validated(_ raw: String, family: DDNSAddressFamily) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 64,
              !text.contains("%"), !text.contains("/"),
              !text.contains(where: { $0.isWhitespace }) else { return nil }
        switch family {
        case .ipv4:
            guard text.contains("."), !text.contains(":") else { return nil }
            var address = in_addr()
            guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            let ok = withUnsafePointer(to: &address) { pointer in
                inet_ntop(AF_INET, pointer, &buffer, socklen_t(INET_ADDRSTRLEN))
            }
            return ok == nil ? nil : String(cString: buffer)
        case .ipv6:
            guard text.contains(":") else { return nil }
            var address = in6_addr()
            guard inet_pton(AF_INET6, text, &address) == 1 else { return nil }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            let ok = withUnsafePointer(to: &address) { pointer in
                inet_ntop(AF_INET6, pointer, &buffer, socklen_t(INET6_ADDRSTRLEN))
            }
            return ok == nil ? nil : String(cString: buffer).lowercased()
        }
    }
}

public struct DDNSDefaultPublicIPFetcher: Sendable {

    /// 每个地址族的来源列表，按顺序尝试。
    public static let defaultEndpointStrings: [DDNSAddressFamily: [String]] = [
        .ipv4: [
            "https://api.ipify.org",
            "https://ipv4.icanhazip.com",
            "https://ident.me",
        ],
        .ipv6: [
            "https://api6.ipify.org",
            "https://ipv6.icanhazip.com",
            "https://v6.ident.me",
        ],
    ]

    public var endpoints: [DDNSAddressFamily: [URL]]

    public init(endpoints: [DDNSAddressFamily: [URL]]? = nil) {
        if let endpoints {
            self.endpoints = endpoints
        } else {
            var parsed: [DDNSAddressFamily: [URL]] = [:]
            for (family, strings) in Self.defaultEndpointStrings {
                parsed[family] = strings.compactMap { URL(string: $0) }
            }
            self.endpoints = parsed
        }
    }

    public func fetch(_ family: DDNSAddressFamily, http: DDNSHTTPClient) async throws -> String {
        let urls = endpoints[family] ?? []
        guard !urls.isEmpty else {
            throw DDNSIPFetchError.allSourcesFailed(family: family, reason: "")
        }
        var failures: [String] = []
        for url in urls {
            let host = url.host ?? url.absoluteString
            do {
                let request = DDNSHTTPRequest(
                    method: "GET",
                    url: url,
                    headers: [
                        "Accept": "text/plain",
                        "User-Agent": "DeepSleep-DDNS/1.0 (macOS)",
                    ])
                let response = try await http.send(request)
                guard response.isSuccess else {
                    failures.append("\(host) HTTP \(response.statusCode)")
                    continue
                }
                guard let address = DDNSIPAddress.validated(response.text,
                                                            family: family) else {
                    failures.append(L10n.f("{0} 返回的不是合法 {1}", host, family.displayName))
                    continue
                }
                return address
            } catch {
                failures.append("\(host) \(shortDDNSText((error as NSError).localizedDescription, limit: 80))")
            }
        }
        throw DDNSIPFetchError.allSourcesFailed(
            family: family,
            reason: failures.joined(separator: "；"))
    }

    /// 应用共享服务用的默认 provider。
    public static let defaultProvider: DDNSIPProvider = { family in
        let fetcher = DDNSDefaultPublicIPFetcher()
        return try await fetcher.fetch(family, http: DDNSURLSessionHTTPClient())
    }
}
