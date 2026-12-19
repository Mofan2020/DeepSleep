//
//  DDNSProviders.swift
//  Deep Sleep
//
//  四个 DNS 服务商的接口适配：Cloudflare、阿里云 DNS、DNSPod、DigitalOcean。
//
//  ## 约定
//
//  - 每个适配器只做「拼请求 → 发请求 → 解析响应」，不保存状态。
//  - 请求构造与响应解析都经过注入的 `DDNSHTTPClient`，测试用 mock 客户端
//    逐条断言请求路径 / 方法 / 关键参数与解析结果，不联网。
//  - **异常消息不带请求头、请求体、Token**；只带 HTTP 状态码与服务商返回的
//    错误文本（截断）。
//
//  ## 各家差异（别混用）
//
//  - Cloudflare：REST，Bearer API Token；zone id + record id。
//  - DigitalOcean：REST，Bearer API Token；用域名当路径，记录 ID 是数字。
//  - DNSPod：表单 POST（`dnsapi.cn`），`login_token=ID,Token`；HTTP 200 里
//    还可能带 `status.code != "1"`，必须看 `status.code` 不能只看 HTTP 码。
//  - 阿里云 DNS：RPC 风格，API Key 由 AccessKey ID + Secret 组成，
//    HMAC-SHA1 签名放 `Signature` 字段；DescribeDomains / DescribeDomainRecords
//    都是分页接口。
//

import Foundation
import CryptoKit

// MARK: - 协议

public protocol DDNSProviderAPI: Sendable {
    func listZones(account: DDNSAccount,
                   credential: DDNSCredential,
                   http: DDNSHTTPClient) async throws -> [DDNSZone]

    func listRecords(account: DDNSAccount,
                     zone: DDNSZone,
                     credential: DDNSCredential,
                     http: DDNSHTTPClient) async throws -> [DDNSRecord]

    func createRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      name: String,
                      type: String,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord

    func updateRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      record: DDNSRecord,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord
}

public enum DDNSProviders {
    public static func api(for kind: DDNSProviderKind) -> any DDNSProviderAPI {
        switch kind {
        case .cloudflare:   return CloudflareDDNSProvider()
        case .aliyun:       return AliyunDDNSProvider()
        case .dnspod:       return DNSPodProvider()
        case .digitalOcean: return DigitalOceanDDNSProvider()
        case .tencentCloud: return TencentCloudDDNSProvider()
        case .porkbun:      return PorkbunDDNSProvider()
        case .godaddy:      return GoDaddyDDNSProvider()
        case .namesilo:     return NameSiloDDNSProvider()
        case .desec:        return DeSECDDNSProvider()
        case .dynv6:        return Dynv6DDNSProvider()
        case .cloudns:      return ClouDNSDDNSProvider()
        case .vercel:       return VercelDDNSProvider()
        case .ns1:          return NS1DDNSProvider()
        case .gcore:        return GcoreDDNSProvider()
        case .spaceship:    return SpaceshipDDNSProvider()
        }
    }
}

// MARK: - 编码与通用工具

enum DDNSEncoding {

    /// RFC 3986 未保留字符之外的字节都按大写十六进制编码。
    /// 阿里云签名要求空格是 %20、`*` 是 %2A、`~` 保持原样。
    static func percentEncode(_ text: String) -> String {
        var result = ""
        for byte in text.utf8 {
            switch byte {
            case 48...57, 65...90, 97...122, 45, 46, 95, 126: // 0-9 A-Z a-z - . _ ~
                result.append(Character(UnicodeScalar(byte)))
            default:
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    static func formBody(_ pairs: [(String, String)]) -> Data {
        Data(pairs.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }
            .joined(separator: "&").utf8)
    }

    static func jsonBody(_ object: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func queryString(_ pairs: [(String, String)]) -> String {
        pairs.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
    }

    static func pathEscape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
    }
}

func parseDDNSISO8601(_ text: String?) -> Date? {
    guard let text else { return nil }
    let withFraction = ISO8601DateFormatter()
    withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = withFraction.date(from: text) { return date }
    let plain = ISO8601DateFormatter()
    plain.formatOptions = [.withInternetDateTime]
    return plain.date(from: text)
}

/// 把服务商返回的完整 FQDN 拆成相对主机记录。
func relativeRecordName(fullName: String, zone: String) -> String {
    let full = fullName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    let root = zone.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
    if full == root { return "@" }
    if full.hasSuffix("." + root) {
        return String(full.dropLast(root.count + 1))
    }
    return full
}

// MARK: - Cloudflare

struct CloudflareDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.cloudflare.com/client/v4"

    func listZones(account: DDNSAccount,
                   credential: DDNSCredential,
                   http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/zones",
                query: [("per_page", "50"), ("page", "\(page)")],
                token: credential.primary)
            let response = try await http.send(request)
            let body = try envelope(response)
            let items = DDNSJSON.array(body["result"])
            if items.isEmpty { break }
            for item in items {
                guard let id = DDNSJSON.string(item["id"]),
                      let name = DDNSJSON.string(item["name"]) else { continue }
                zones.append(DDNSZone(accountID: account.id,
                                      id: id,
                                      name: name.lowercased()))
            }
            let info = DDNSJSON.dictionary(body["result_info"])
            let totalPages = DDNSJSON.int(info?["total_pages"]) ?? page
            if page >= totalPages { break }
            page += 1
        }
        return zones
    }

    func listRecords(account: DDNSAccount,
                     zone: DDNSZone,
                     credential: DDNSCredential,
                     http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/zones/\(DDNSEncoding.pathEscape(zone.id))/dns_records",
                query: [("per_page", "100"), ("page", "\(page)")],
                token: credential.primary)
            let response = try await http.send(request)
            let body = try envelope(response)
            let items = DDNSJSON.array(body["result"])
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, accountID: account.id, zone: zone.name) {
                    records.append(record)
                }
            }
            let info = DDNSJSON.dictionary(body["result_info"])
            let totalPages = DDNSJSON.int(info?["total_pages"]) ?? page
            if page >= totalPages { break }
            page += 1
        }
        return records
    }

    func createRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      name: String,
                      type: String,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let fullName = DDNSValidator.fullName(zone: zone.name, name: name)
        let payload: [String: Any] = [
            "type": type,
            "name": fullName,
            "content": value,
            "ttl": ttl,
            "proxied": false,
        ]
        let request = try makeRequest(
            method: "POST",
            path: "/zones/\(DDNSEncoding.pathEscape(zone.id))/dns_records",
            token: credential.primary,
            json: payload)
        let response = try await http.send(request)
        let body = try envelope(response)
        guard let item = DDNSJSON.dictionary(body["result"]),
              let record = mapRecord(item, accountID: account.id, zone: zone.name) else {
            throw DDNSProviderError.message(L10n.t("Cloudflare 创建记录后没有返回记录"))
        }
        return record
    }

    func updateRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      record: DDNSRecord,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let request = try makeRequest(
            method: "PATCH",
            path: "/zones/\(DDNSEncoding.pathEscape(zone.id))/dns_records/\(DDNSEncoding.pathEscape(record.recordID))",
            token: credential.primary,
            json: ["content": value, "ttl": ttl])
        let response = try await http.send(request)
        let body = try envelope(response)
        if let item = DDNSJSON.dictionary(body["result"]),
           let updated = mapRecord(item, accountID: account.id, zone: zone.name) {
            return updated
        }
        var fallback = record
        fallback.value = value
        fallback.ttl = ttl
        return fallback
    }

    // MARK: 内部

    private func makeRequest(method: String,
                             path: String,
                             query: [(String, String)] = [],
                             token: String,
                             json: [String: Any]? = nil) throws -> DDNSHTTPRequest {
        var urlString = Self.base + path
        if !query.isEmpty {
            urlString += "?" + DDNSEncoding.queryString(query)
        }
        guard let url = URL(string: urlString) else {
            throw DDNSProviderError.message(L10n.t("Cloudflare 请求地址不合法"))
        }
        var headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    /// 校验 HTTP 状态与 Cloudflare 的 `success` 字段。
    private func envelope(_ response: DDNSHTTPResponse) throws -> [String: Any] {
        guard let object = DDNSJSON.object(response.body) else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        let success = DDNSJSON.bool(object["success"]) ?? response.isSuccess
        guard response.isSuccess, success else {
            let messages = DDNSJSON.array(object["errors"]).compactMap {
                DDNSJSON.string($0["message"])
            }.joined(separator: "；")
            let fallback = DDNSJSON.string(object["message"]) ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: messages.isEmpty ? fallback : messages)
        }
        return object
    }

    private func mapRecord(_ item: [String: Any],
                           accountID: UUID,
                           zone: String) -> DDNSRecord? {
        guard let id = DDNSJSON.string(item["id"]),
              let fullName = DDNSJSON.string(item["name"]),
              let type = DDNSJSON.string(item["type"]) else { return nil }
        let content = DDNSJSON.string(item["content"]) ?? ""
        let ttl = DDNSJSON.int(item["ttl"]) ?? 1
        return DDNSRecord(accountID: accountID,
                          zone: zone,
                          recordID: id,
                          name: relativeRecordName(fullName: fullName, zone: zone),
                          type: type.uppercased(),
                          value: content,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: parseDDNSISO8601(DDNSJSON.string(item["modified_on"])))
    }
}

// MARK: - DigitalOcean

struct DigitalOceanDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.digitalocean.com/v2"

    func listZones(account: DDNSAccount,
                   credential: DDNSCredential,
                   http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/domains",
                query: [("per_page", "200"), ("page", "\(page)")],
                token: credential.primary)
            let response = try await http.send(request)
            let body = try decode(response)
            let items = DDNSJSON.array(body["domains"])
            if items.isEmpty { break }
            for item in items {
                guard let name = DDNSJSON.string(item["name"]) else { continue }
                zones.append(DDNSZone(accountID: account.id,
                                      id: name.lowercased(),
                                      name: name.lowercased()))
            }
            if items.count < 200 { break }
            page += 1
        }
        return zones
    }

    func listRecords(account: DDNSAccount,
                     zone: DDNSZone,
                     credential: DDNSCredential,
                     http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/domains/\(DDNSEncoding.pathEscape(zone.name))/records",
                query: [("per_page", "200"), ("page", "\(page)")],
                token: credential.primary)
            let response = try await http.send(request)
            let body = try decode(response)
            let items = DDNSJSON.array(body["domain_records"])
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, accountID: account.id, zone: zone.name) {
                    records.append(record)
                }
            }
            if items.count < 200 { break }
            page += 1
        }
        return records
    }

    func createRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      name: String,
                      type: String,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let payload: [String: Any] = [
            "type": type,
            "name": name,
            "data": value,
            "ttl": ttl,
        ]
        let request = try makeRequest(
            method: "POST",
            path: "/domains/\(DDNSEncoding.pathEscape(zone.name))/records",
            token: credential.primary,
            json: payload)
        let response = try await http.send(request)
        let body = try decode(response)
        guard let item = DDNSJSON.dictionary(body["domain_record"]),
              let record = mapRecord(item, accountID: account.id, zone: zone.name) else {
            throw DDNSProviderError.message(L10n.t("DigitalOcean 创建记录后没有返回记录"))
        }
        return record
    }

    func updateRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      record: DDNSRecord,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let payload: [String: Any] = [
            "type": record.type,
            "name": record.name,
            "data": value,
            "ttl": ttl,
        ]
        let request = try makeRequest(
            method: "PUT",
            path: "/domains/\(DDNSEncoding.pathEscape(zone.name))/records/\(DDNSEncoding.pathEscape(record.recordID))",
            token: credential.primary,
            json: payload)
        let response = try await http.send(request)
        let body = try decode(response)
        if let item = DDNSJSON.dictionary(body["domain_record"]),
           let updated = mapRecord(item, accountID: account.id, zone: zone.name) {
            return updated
        }
        var fallback = record
        fallback.value = value
        fallback.ttl = ttl
        return fallback
    }

    // MARK: 内部

    private func makeRequest(method: String,
                             path: String,
                             query: [(String, String)] = [],
                             token: String,
                             json: [String: Any]? = nil) throws -> DDNSHTTPRequest {
        var urlString = Self.base + path
        if !query.isEmpty {
            urlString += "?" + DDNSEncoding.queryString(query)
        }
        guard let url = URL(string: urlString) else {
            throw DDNSProviderError.message(L10n.t("DigitalOcean 请求地址不合法"))
        }
        var headers = [
            "Authorization": "Bearer \(token)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func decode(_ response: DDNSHTTPResponse) throws -> [String: Any] {
        guard let object = DDNSJSON.object(response.body) else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        guard response.isSuccess else {
            let message = DDNSJSON.string(object["message"])
                ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode, message: message)
        }
        return object
    }

    private func mapRecord(_ item: [String: Any],
                           accountID: UUID,
                           zone: String) -> DDNSRecord? {
        guard let id = DDNSJSON.string(item["id"]),
              let type = DDNSJSON.string(item["type"]) else { return nil }
        let rawName = DDNSJSON.string(item["name"]) ?? "@"
        let name = rawName.isEmpty ? "@" : rawName.lowercased()
        let value = DDNSJSON.string(item["data"]) ?? ""
        let ttl = DDNSJSON.int(item["ttl"]) ?? 1800
        return DDNSRecord(accountID: accountID,
                          zone: zone,
                          recordID: id,
                          name: name,
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }
}

// MARK: - DNSPod（Token API）

struct DNSPodProvider: DDNSProviderAPI {

    static let base = "https://dnsapi.cn/"

    func listZones(account: DDNSAccount,
                   credential: DDNSCredential,
                   http: DDNSHTTPClient) async throws -> [DDNSZone] {
        let body = try await call("Domain.List", params: [:],
                                  credential: credential, http: http)
        return DDNSJSON.array(body["domain"]).compactMap { item in
            guard let id = DDNSJSON.string(item["id"]),
                  let name = DDNSJSON.string(item["name"]) else { return nil }
            return DDNSZone(accountID: account.id,
                            id: id,
                            name: name.lowercased())
        }
    }

    func listRecords(account: DDNSAccount,
                     zone: DDNSZone,
                     credential: DDNSCredential,
                     http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        let body = try await call("Record.List",
                                  params: ["domain_id": zone.id, "length": "3000"],
                                  credential: credential, http: http)
        return DDNSJSON.array(body["records"]).compactMap { item in
            guard let id = DDNSJSON.string(item["id"]),
                  let type = DDNSJSON.string(item["type"]) else { return nil }
            let rawName = DDNSJSON.string(item["name"]) ?? "@"
            let name = rawName.isEmpty ? "@" : rawName.lowercased()
            let value = DDNSJSON.string(item["value"]) ?? ""
            let ttl = DDNSJSON.int(item["ttl"]) ?? 600
            let enabled = DDNSJSON.bool(item["enabled"]) ?? true
            let line = DDNSJSON.string(item["line_id"])
            return DDNSRecord(accountID: account.id,
                              zone: zone.name,
                              recordID: id,
                              name: name,
                              type: type.uppercased(),
                              value: value,
                              ttl: ttl,
                              enabled: enabled,
                              line: line,
                              updatedAt: parseDDNSISO8601(DDNSJSON.string(item["updated_on"])))
        }
    }

    func createRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      name: String,
                      type: String,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let params = [
            "domain_id": zone.id,
            "sub_domain": name,
            "record_type": type,
            "record_line_id": "0",
            "value": value,
            "ttl": "\(ttl)",
        ]
        let body = try await call("Record.Create", params: params,
                                  credential: credential, http: http)
        guard let item = DDNSJSON.dictionary(body["record"]),
              let record = mapSingleRecord(item, account: account, zone: zone.name) else {
            throw DDNSProviderError.message(L10n.t("DNSPod 创建记录后没有返回记录"))
        }
        return record
    }

    func updateRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      record: DDNSRecord,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let params = [
            "domain_id": zone.id,
            "record_id": record.recordID,
            "sub_domain": record.name,
            "record_type": record.type,
            "record_line_id": record.line ?? "0",
            "value": value,
            "ttl": "\(ttl)",
        ]
        let body = try await call("Record.Modify", params: params,
                                  credential: credential, http: http)
        if let item = DDNSJSON.dictionary(body["record"]),
           let updated = mapSingleRecord(item, account: account, zone: zone.name) {
            return updated
        }
        var fallback = record
        fallback.value = value
        fallback.ttl = ttl
        return fallback
    }

    // MARK: 内部

    private func makeRequest(action: String,
                             params: [String: String],
                             credential: DDNSCredential) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.base + action) else {
            throw DDNSProviderError.message(L10n.t("DNSPod 请求地址不合法"))
        }
        var all: [(String, String)] = [
            ("login_token", "\(credential.primary),\(credential.secondary ?? "")"),
            ("format", "json"),
            ("lang", "cn"),
            ("error_on_empty", "no"),
        ]
        for key in params.keys.sorted() {
            all.append((key, params[key] ?? ""))
        }
        return DDNSHTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
                "User-Agent": "DeepSleep-DDNS/1.0 (macOS)",
            ],
            body: DDNSEncoding.formBody(all))
    }

    private func call(_ action: String,
                      params: [String: String],
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> [String: Any] {
        let request = try makeRequest(action: action, params: params, credential: credential)
        let response = try await http.send(request)
        guard let object = DDNSJSON.object(response.body) else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        let status = DDNSJSON.dictionary(object["status"])
        let code = DDNSJSON.string(status?["code"]) ?? ""
        guard response.isSuccess, code == "1" else {
            let message = DDNSJSON.string(status?["message"])
                ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode, message: message)
        }
        return object
    }

    private func mapSingleRecord(_ item: [String: Any],
                                 account: DDNSAccount,
                                 zone: String) -> DDNSRecord? {
        guard let id = DDNSJSON.string(item["id"]),
              let type = DDNSJSON.string(item["type"]) else { return nil }
        let rawName = DDNSJSON.string(item["name"]) ?? "@"
        return DDNSRecord(accountID: account.id,
                          zone: zone,
                          recordID: id,
                          name: rawName.isEmpty ? "@" : rawName.lowercased(),
                          type: type.uppercased(),
                          value: DDNSJSON.string(item["value"]) ?? "",
                          ttl: DDNSJSON.int(item["ttl"]) ?? 600,
                          enabled: DDNSJSON.bool(item["enabled"]) ?? true,
                          line: DDNSJSON.string(item["line_id"]),
                          updatedAt: parseDDNSISO8601(DDNSJSON.string(item["updated_on"])))
    }
}

// MARK: - 阿里云 DNS

struct AliyunDDNSProvider: DDNSProviderAPI {

    static let endpoint = "https://alidns.aliyuncs.com/"

    func listZones(account: DDNSAccount,
                   credential: DDNSCredential,
                   http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        var page = 1
        let pageSize = 100
        while page <= 50 {
            let body = try await call(
                "DescribeDomains",
                params: ["PageNumber": "\(page)", "PageSize": "\(pageSize)"],
                credential: credential, http: http)
            let items = DDNSJSON.array(DDNSJSON.dictionary(body["Domains"])?["Domain"])
            if items.isEmpty { break }
            for item in items {
                guard let name = DDNSJSON.string(item["DomainName"]) else { continue }
                zones.append(DDNSZone(accountID: account.id,
                                      id: name.lowercased(),
                                      name: name.lowercased()))
            }
            let total = DDNSJSON.int(body["TotalCount"]) ?? items.count
            if zones.count >= total || items.count < pageSize { break }
            page += 1
        }
        return zones
    }

    func listRecords(account: DDNSAccount,
                     zone: DDNSZone,
                     credential: DDNSCredential,
                     http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        var page = 1
        let pageSize = 500
        while page <= 50 {
            let body = try await call(
                "DescribeDomainRecords",
                params: [
                    "DomainName": zone.name,
                    "PageNumber": "\(page)",
                    "PageSize": "\(pageSize)",
                ],
                credential: credential, http: http)
            let items = DDNSJSON.array(DDNSJSON.dictionary(body["DomainRecords"])?["Record"])
            if items.isEmpty { break }
            for item in items {
                guard let id = DDNSJSON.string(item["RecordId"]),
                      let type = DDNSJSON.string(item["Type"]) else { continue }
                let rawName = DDNSJSON.string(item["RR"]) ?? "@"
                let value = DDNSJSON.string(item["Value"]) ?? ""
                let ttl = DDNSJSON.int(item["TTL"]) ?? 600
                let status = (DDNSJSON.string(item["Status"]) ?? "ENABLE").uppercased()
                records.append(DDNSRecord(
                    accountID: account.id,
                    zone: zone.name,
                    recordID: id,
                    name: rawName.isEmpty ? "@" : rawName.lowercased(),
                    type: type.uppercased(),
                    value: value,
                    ttl: ttl,
                    enabled: status != "DISABLE",
                    line: DDNSJSON.string(item["Line"]),
                    updatedAt: nil))
            }
            let total = DDNSJSON.int(body["TotalCount"]) ?? items.count
            if records.count >= total || items.count < pageSize { break }
            page += 1
        }
        return records
    }

    func createRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      name: String,
                      type: String,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        let body = try await call(
            "AddDomainRecord",
            params: [
                "DomainName": zone.name,
                "RR": name,
                "Type": type,
                "Value": value,
                "TTL": "\(ttl)",
            ],
            credential: credential, http: http)
        guard let recordID = DDNSJSON.string(body["RecordId"]) else {
            throw DDNSProviderError.message(L10n.t("阿里云创建记录后没有返回记录 ID"))
        }
        return DDNSRecord(accountID: account.id, zone: zone.name,
                          recordID: recordID, name: name, type: type,
                          value: value, ttl: ttl, enabled: true, line: nil)
    }

    func updateRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      record: DDNSRecord,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        var params: [String: String] = [
            "RecordId": record.recordID,
            "RR": record.name,
            "Type": record.type,
            "Value": value,
            "TTL": "\(ttl)",
        ]
        if let line = record.line, !line.isEmpty {
            params["Line"] = line
        }
        let body = try await call("UpdateDomainRecord", params: params,
                                  credential: credential, http: http)
        var updated = record
        updated.value = value
        updated.ttl = ttl
        if let newID = DDNSJSON.string(body["RecordId"]) {
            updated.recordID = newID
        }
        return updated
    }

    // MARK: 签名（纯函数，可单测）

    static func canonicalQuery(_ params: [String: String]) -> String {
        params.keys.sorted().map { key in
            "\(DDNSEncoding.percentEncode(key))=\(DDNSEncoding.percentEncode(params[key] ?? ""))"
        }.joined(separator: "&")
    }

    static func signature(params: [String: String],
                          method: String,
                          accessKeySecret: String) -> String {
        let stringToSign = method.uppercased()
            + "&" + DDNSEncoding.percentEncode("/")
            + "&" + DDNSEncoding.percentEncode(canonicalQuery(params))
        let key = SymmetricKey(data: Data((accessKeySecret + "&").utf8))
        let mac = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(stringToSign.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    static func timestamp(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: date)
    }

    private func makeRequest(action: String,
                             params: [String: String],
                             credential: DDNSCredential) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.endpoint) else {
            throw DDNSProviderError.message(L10n.t("阿里云请求地址不合法"))
        }
        var all = params
        all["Action"] = action
        all["Format"] = "JSON"
        all["Version"] = "2015-01-09"
        all["AccessKeyId"] = credential.primary
        all["SignatureMethod"] = "HMAC-SHA1"
        all["SignatureVersion"] = "1.0"
        all["Timestamp"] = Self.timestamp()
        all["SignatureNonce"] = UUID().uuidString
        let secret = credential.secondary ?? ""
        all["Signature"] = Self.signature(params: all, method: "POST",
                                           accessKeySecret: secret)
        let pairs = all.keys.sorted().map { ($0, all[$0] ?? "") }
        return DDNSHTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            ],
            body: DDNSEncoding.formBody(pairs))
    }

    private func call(_ action: String,
                      params: [String: String],
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> [String: Any] {
        let request = try makeRequest(action: action, params: params, credential: credential)
        let response = try await http.send(request)
        guard let object = DDNSJSON.object(response.body) else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        guard response.isSuccess else {
            let code = DDNSJSON.string(object["Code"]) ?? ""
            let message = DDNSJSON.string(object["Message"]) ?? shortDDNSText(response.text)
            let combined = code.isEmpty ? message : "\(code)：\(message)"
            throw DDNSProviderError.http(status: response.statusCode, message: combined)
        }
        if let code = DDNSJSON.string(object["Code"]),
           DDNSJSON.string(object["Message"]) != nil {
            let message = DDNSJSON.string(object["Message"]) ?? ""
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: "\(code)：\(message)")
        }
        return object
    }
}
