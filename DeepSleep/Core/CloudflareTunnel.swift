//
//  CloudflareTunnel.swift
//  Deep Sleep
//
//  Cloudflare Tunnel（cloudflared）的纯数据与配置生成逻辑：
//  映射表（本地域名 → 子域名）、根域名校验、YAML 生成、隧道列表 JSON 解析。
//  这里不读写文件、不跑命令，方便回归脚本直接编译验证。
//

import Foundation

public struct CloudflareRoute: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var localDomain: String
    public var subdomain: String

    public init(id: UUID = UUID(), localDomain: String, subdomain: String) {
        self.id = id
        self.localDomain = localDomain
        self.subdomain = subdomain
    }

    public func hostname(zone: String) -> String {
        CloudflareTunnelConfig.hostname(subdomain: subdomain, zone: zone)
    }
}

public struct CloudflareTunnelState: Codable, Equatable, Sendable {
    public var tunnelName: String = "deepsleep"
    public var tunnelID: String?
    public var zone: String = ""
    public var routes: [CloudflareRoute] = []

    public init(tunnelName: String = "deepsleep",
                tunnelID: String? = nil,
                zone: String = "",
                routes: [CloudflareRoute] = []) {
        self.tunnelName = tunnelName
        self.tunnelID = tunnelID
        self.zone = zone
        self.routes = routes
    }
}

public struct CloudflareTunnelInfo: Equatable, Sendable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum CloudflareTunnelConfig {

    /// 子域名只允许普通 DNS 标签（小写字母、数字、连字符，不能以连字符开头或结尾）。
    /// 只裁剪首尾空白，不偷偷删掉连字符，否则「-blog」会被当成合法。
    public static func normalizeSubdomain(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func isValidSubdomain(_ subdomain: String) -> Bool {
        let value = normalizeSubdomain(subdomain)
        guard !value.isEmpty, value.count <= 63 else { return false }
        guard value.allSatisfy({ ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }) else { return false }
        return !value.hasPrefix("-") && !value.hasSuffix("-")
    }

    /// 根域名（Cloudflare zone）：去掉协议与首尾斜杠/点，只保留小写域名部分。
    public static func normalizeZone(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        if let slash = text.firstIndex(of: "/") { text = String(text[..<slash]) }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    public static func isValidZone(_ zone: String) -> Bool {
        let value = normalizeZone(zone)
        guard !value.isEmpty, value.count <= 253, value.contains(".") else { return false }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63
                && label.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
                && !label.hasPrefix("-") && !label.hasSuffix("-")
        }
    }

    public static func hostname(subdomain: String, zone: String) -> String {
        let sub = normalizeSubdomain(subdomain)
        let root = normalizeZone(zone)
        guard !sub.isEmpty, !root.isEmpty else { return "" }
        return "\(sub).\(root)"
    }

    /// 本地来源地址：站点域名补成 http://，已经带协议的原样保留（例如 http://127.0.0.1:8080）。
    public static func originService(_ localDomain: String) -> String {
        let trimmed = localDomain.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") { return trimmed }
        return "http://\(trimmed)"
    }

    public static func tunnelIdentifier(_ state: CloudflareTunnelState) -> String {
        if let id = state.tunnelID, !id.isEmpty { return id }
        return state.tunnelName
    }

    /// 生成 cloudflared 的 ingress 配置。最后一条兜底返回 404，符合 cloudflared 要求。
    public static func yaml(state: CloudflareTunnelState, credentialsFile: String) -> String {
        var lines: [String] = []
        lines.append("tunnel: \(tunnelIdentifier(state))")
        lines.append("credentials-file: \(yamlQuoted(credentialsFile))")
        lines.append("ingress:")
        for route in state.routes {
            let host = hostname(subdomain: route.subdomain, zone: state.zone)
            lines.append("  - hostname: \(yamlQuoted(host))")
            lines.append("    service: \(yamlQuoted(originService(route.localDomain)))")
        }
        lines.append("  - service: http_status:404")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func yamlQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// 解析 `cloudflared tunnel list --output json` 的结果。
    public static func parseTunnelList(_ data: Data) -> [CloudflareTunnelInfo]? {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        var out: [CloudflareTunnelInfo] = []
        for row in array {
            guard let id = row["id"] as? String, !id.isEmpty else { continue }
            let name = row["name"] as? String ?? ""
            out.append(CloudflareTunnelInfo(id: id, name: name))
        }
        return out
    }
}
