//
//  DDNSProvidersExtraB.swift
//  Deep Sleep
//
//  五家 DNS 服务商适配：ClouDNS、NS1 Connect、Gcore、Spaceship、腾讯云 DNSPod。
//
//  ## 约定
//
//  - 只做「拼请求 → 发请求 → 解析响应」，不保存状态；只用注入的 DDNSHTTPClient。
//  - 异常消息只带 HTTP 状态码与服务商返回的错误文本，**不带请求头 / 请求体 / 凭据**。
//  - 值统一走 DDNSEncoding / DDNSJSON；相对主机记录统一走 relativeRecordName。
//
//  ## 各家差异
//
//  - ClouDNS：表单 POST，auth-id / auth-password；记录以 id 为键的映射返回。
//  - NS1 Connect：REST + X-NSONE-Key；PUT 是幂等 upsert，创建/更新都用 PUT；
//    recordID 用「zone/完整域名/类型」复合键。
//  - Gcore：REST + Authorization: APIKey；rrset 为最小单位，
//    recordID 用「完整域名/类型」复合键。
//  - Spaceship：X-API-Key + X-API-Secret；没有单条记录更新接口，
//    更新 = 删除旧记录 + 写入新记录；domains 列表用 GET /api/v1/domains。
//  - 腾讯云 DNSPod：TC3-HMAC-SHA256 签名，POST JSON；HTTP 200 里也可能带
//    Response.Error，必须先看 Error 再看 HTTP 码。
//

import Foundation
import CryptoKit

// MARK: - 通用小工具

/// 从错误响应体里挑一条可读消息；找不到就截断原始文本。
private func ddnsExtraBHTTPError(_ response: DDNSHTTPResponse,
                                 keys: [String] = ["message", "error", "detail", "statusDescription"]) -> DDNSProviderError {
    let object = DDNSJSON.object(response.body)
    for key in keys {
        if let text = DDNSJSON.string(object?[key]), !text.isEmpty {
            return .http(status: response.statusCode, message: text)
        }
    }
    return .http(status: response.statusCode, message: shortDDNSText(response.text))
}

/// Unix 秒 → Date；非数字返回 nil。
private func ddnsExtraBUnixDate(_ value: Any?) -> Date? {
    guard let seconds = DDNSJSON.int(value), seconds > 0 else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(seconds))
}

/// 扁平化 Gcore resource_records 里的 content 数组。
private func ddnsExtraBFlattenContent(_ rrset: [String: Any]) -> [String] {
    var values: [String] = []
    for record in DDNSJSON.array(rrset["resource_records"]) {
        for item in (record["content"] as? [Any]) ?? [] {
            if let text = DDNSJSON.string(item), !text.isEmpty {
                values.append(text)
            }
        }
    }
    return values
}

// MARK: - ClouDNS

public struct ClouDNSDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.cloudns.net/dns/"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        let raw = try await call("list-zones.json", params: [], credential: credential, http: http)
        // 响应可能是 {zoneId: {name, ...}} 或 [{...}]
        var entries: [(key: String?, item: [String: Any])] = []
        if let dictionary = raw as? [String: Any] {
            for key in dictionary.keys.sorted() {
                if let item = dictionary[key] as? [String: Any],
                   DDNSJSON.string(item["name"]) != nil {
                    entries.append((key, item))
                }
            }
        } else if let array = raw as? [[String: Any]] {
            entries = array.map { (nil, $0) }
        }
        return entries.compactMap { entry in
            guard let name = DDNSJSON.string(entry.item["name"]), !name.isEmpty else { return nil }
            let lower = name.lowercased()
            let id = DDNSJSON.string(entry.item["id"])
                ?? entry.key.flatMap { Int($0) != nil ? $0 : nil }
                ?? lower
            return DDNSZone(accountID: account.id, id: id, name: lower)
        }
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        var page = 1
        let pageSize = 100
        while page <= 50 {
            let raw = try await call("records.json",
                                     params: [
                                        ("domain-name", zone.name),
                                        ("rows-per-page", "\(pageSize)"),
                                        ("page", "\(page)"),
                                     ],
                                     credential: credential, http: http)
            var entries: [(key: String?, item: [String: Any])] = []
            if let dictionary = raw as? [String: Any] {
                for key in dictionary.keys.sorted() {
                    if let item = dictionary[key] as? [String: Any],
                       item["type"] != nil || item["record"] != nil || item["host"] != nil {
                        entries.append((key, item))
                    }
                }
            } else if let array = raw as? [[String: Any]] {
                entries = array.map { (nil, $0) }
            }
            if entries.isEmpty { break }
            for entry in entries {
                if let record = mapRecord(entry.item, idKey: entry.key,
                                          account: account, zone: zone.name) {
                    records.append(record)
                }
            }
            if entries.count < pageSize { break }
            page += 1
        }
        return records
    }

    public func createRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let raw = try await call("add-record.json",
                                 params: [
                                    ("domain-name", zone.name),
                                    ("host", name),
                                    ("type", type),
                                    ("record", value),
                                    ("ttl", "\(ttl)"),
                                 ],
                                 credential: credential, http: http)
        let recordID = Self.recordID(from: raw) ?? ""
        return DDNSRecord(accountID: account.id, zone: zone.name, recordID: recordID,
                          name: name, type: type.uppercased(), value: value,
                          ttl: ttl, enabled: true, line: nil, updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let raw = try await call("modify-record.json",
                                 params: [
                                    ("domain-name", zone.name),
                                    ("record-id", record.recordID),
                                    ("host", record.name),
                                    ("record", value),
                                    ("ttl", "\(ttl)"),
                                 ],
                                 credential: credential, http: http)
        var updated = record
        updated.value = value
        updated.ttl = ttl
        if let newID = Self.recordID(from: raw), !newID.isEmpty {
            updated.recordID = newID
        }
        return updated
    }

    // MARK: 内部

    private func makeRequest(action: String,
                             params: [(String, String)],
                             credential: DDNSCredential) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.base + action) else {
            throw DDNSProviderError.message(L10n.t("ClouDNS 请求地址不合法"))
        }
        var all: [(String, String)] = [
            ("auth-id", credential.primary),
            ("auth-password", credential.secondary ?? ""),
        ]
        all.append(contentsOf: params)
        return DDNSHTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json",
            ],
            body: DDNSEncoding.formBody(all))
    }

    /// ClouDNS 成功返回 `status: "Success"`，失败返回 `status: "Failed"`。
    private func call(_ action: String,
                      params: [(String, String)],
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> Any {
        let request = try makeRequest(action: action, params: params, credential: credential)
        let response = try await http.send(request)
        guard let raw = try? JSONSerialization.jsonObject(with: response.body) else {
            throw ddnsExtraBHTTPError(response)
        }
        if let object = raw as? [String: Any],
           let status = DDNSJSON.string(object["status"]),
           status.lowercased() == "failed" {
            let message = DDNSJSON.string(object["statusDescription"])
                ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode, message: message)
        }
        guard response.isSuccess else {
            throw ddnsExtraBHTTPError(response)
        }
        return raw
    }

    private static func recordID(from raw: Any) -> String? {
        guard let object = raw as? [String: Any] else { return nil }
        if let data = DDNSJSON.dictionary(object["data"]),
           let id = DDNSJSON.string(data["id"]) {
            return id
        }
        return DDNSJSON.string(object["id"])
    }

    private func mapRecord(_ item: [String: Any],
                           idKey: String?,
                           account: DDNSAccount,
                           zone: String) -> DDNSRecord? {
        guard let type = DDNSJSON.string(item["type"]),
              let id = DDNSJSON.string(item["id"]) ?? idKey else { return nil }
        let rawHost = (DDNSJSON.string(item["host"]) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let name: String
        if rawHost.isEmpty || rawHost == "@" {
            name = "@"
        } else if rawHost.lowercased() == zone.lowercased() {
            name = "@"
        } else {
            name = relativeRecordName(fullName: rawHost, zone: zone)
        }
        let value = DDNSJSON.string(item["record"]) ?? ""
        let ttl = DDNSJSON.int(item["ttl"]) ?? 3600
        let enabled = DDNSJSON.bool(item["status"]) ?? true
        return DDNSRecord(accountID: account.id,
                          zone: zone,
                          recordID: id,
                          name: name.lowercased(),
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: enabled,
                          line: nil,
                          updatedAt: nil)
    }
}

// MARK: - NS1 Connect

public struct NS1DDNSProvider: DDNSProviderAPI {

    static let base = "https://api.nsone.net/v1"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        let request = try makeRequest(method: "GET", path: "/zones", credential: credential)
        let response = try await http.send(request)
        guard let raw = try? JSONSerialization.jsonObject(with: response.body) else {
            throw ddnsExtraBHTTPError(response)
        }
        var items: [[String: Any]] = []
        if let array = raw as? [[String: Any]] {
            items = array
        } else if let object = raw as? [String: Any] {
            items = DDNSJSON.array(object["zones"])
        }
        guard response.isSuccess else {
            throw ddnsExtraBHTTPError(response)
        }
        return items.compactMap { item in
            guard let name = DDNSJSON.string(item["name"]) ?? DDNSJSON.string(item["zone"]),
                  !name.isEmpty else { return nil }
            let lower = name.lowercased()
            let id = DDNSJSON.string(item["id"]) ?? lower
            return DDNSZone(accountID: account.id, id: id, name: lower)
        }
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        let request = try makeRequest(
            method: "GET",
            path: "/zones/\(DDNSEncoding.pathEscape(zone.name))",
            credential: credential)
        let response = try await http.send(request)
        guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
        guard let object = DDNSJSON.object(response.body) else {
            throw ddnsExtraBHTTPError(response)
        }
        return DDNSJSON.array(object["records"]).compactMap { item in
            mapRecord(item, account: account, zone: zone.name)
        }
    }

    public func createRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let fullName = DDNSValidator.fullName(zone: zone.name, name: name)
        let record = try await putRecord(account: account,
                                         zone: zone,
                                         fullName: fullName,
                                         type: type,
                                         value: value,
                                         ttl: ttl,
                                         credential: credential,
                                         http: http)
        return record
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        // recordID 形如 "zone/完整域名/类型"；解析失败时退回记录自身字段。
        let parts = record.recordID.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let fullName = parts.count >= 3 ? parts[1] : record.fqdn
        let type = parts.count >= 3 ? parts[2] : record.type
        do {
            return try await putRecord(account: account,
                                       zone: zone,
                                       fullName: fullName,
                                       type: type,
                                       value: value,
                                       ttl: ttl,
                                       credential: credential,
                                       http: http)
        } catch {
            // 网络/服务商错误照常抛出，不使用本地假数据掩盖失败。
            throw error
        }
    }

    // MARK: 内部

    /// NS1 的 PUT 对单条记录是幂等 upsert：不存在就创建，存在就整体替换。
    private func putRecord(account: DDNSAccount,
                           zone: DDNSZone,
                           fullName: String,
                           type: String,
                           value: String,
                           ttl: Int,
                           credential: DDNSCredential,
                           http: DDNSHTTPClient) async throws -> DDNSRecord {
        let payload: [String: Any] = [
            "answers": [["answer": [value]]],
            "domain": fullName,
            "ttl": ttl,
            "type": type,
            "zone": zone.name,
        ]
        let request = try makeRequest(
            method: "PUT",
            path: "/zones/\(DDNSEncoding.pathEscape(zone.name))/\(DDNSEncoding.pathEscape(fullName))/\(DDNSEncoding.pathEscape(type))",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
        if let object = DDNSJSON.object(response.body),
           let updated = mapRecord(object, account: account, zone: zone.name, fallbackType: type) {
            return updated
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: Self.recordID(zone: zone.name, fullName: fullName, type: type),
                          name: relativeRecordName(fullName: fullName, zone: zone.name),
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    private static func recordID(zone: String, fullName: String, type: String) -> String {
        "\(zone.lowercased())/\(fullName.lowercased())/\(type.uppercased())"
    }

    private func makeRequest(method: String,
                             path: String,
                             credential: DDNSCredential,
                             json: [String: Any]? = nil) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.base + path) else {
            throw DDNSProviderError.message(L10n.t("NS1 请求地址不合法"))
        }
        var headers = [
            "X-NSONE-Key": credential.primary,
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func mapRecord(_ item: [String: Any],
                           account: DDNSAccount,
                           zone: String,
                           fallbackType: String? = nil) -> DDNSRecord? {
        guard let fullName = DDNSJSON.string(item["domain"]) ?? DDNSJSON.string(item["name"]),
              let type = DDNSJSON.string(item["type"]) ?? fallbackType else { return nil }
        let answers = DDNSJSON.array(item["answers"]).flatMap { answer -> [String] in
            (answer["answer"] as? [Any])?.compactMap { DDNSJSON.string($0) } ?? []
        }
        let value = answers.joined(separator: ",")
        let ttl = DDNSJSON.int(item["ttl"]) ?? 3600
        let lowerZone = zone.lowercased()
        let lowerFullName = fullName.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return DDNSRecord(accountID: account.id,
                          zone: zone,
                          recordID: "\(lowerZone)/\(lowerFullName)/\(type.uppercased())",
                          name: relativeRecordName(fullName: fullName, zone: zone),
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: ddnsExtraBUnixDate(item["updated_at"]))
    }
}

// MARK: - Gcore

public struct GcoreDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.gcore.com/dns/v2"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        let limit = 100
        var offset = 0
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/zones",
                query: [("limit", "\(limit)"), ("offset", "\(offset)")],
                credential: credential)
            let response = try await http.send(request)
            guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
            guard let object = DDNSJSON.object(response.body) else {
                throw ddnsExtraBHTTPError(response)
            }
            let items = DDNSJSON.array(object["zones"])
            if items.isEmpty { break }
            for item in items {
                guard let name = DDNSJSON.string(item["name"]), !name.isEmpty else { continue }
                let lower = name.lowercased()
                let id = DDNSJSON.string(item["id"]) ?? lower
                zones.append(DDNSZone(accountID: account.id, id: id, name: lower))
            }
            let total = DDNSJSON.int(object["total_amount"]) ?? (offset + items.count)
            offset += items.count
            if zones.count >= total || items.count < limit { break }
            page += 1
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        let limit = 500
        var offset = 0
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/zones/\(DDNSEncoding.pathEscape(zone.name))/rrsets",
                query: [("limit", "\(limit)"), ("offset", "\(offset)")],
                credential: credential)
            let response = try await http.send(request)
            guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
            guard let object = DDNSJSON.object(response.body) else {
                throw ddnsExtraBHTTPError(response)
            }
            let items = DDNSJSON.array(object["rrsets"])
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, account: account, zone: zone.name) {
                    records.append(record)
                }
            }
            let total = DDNSJSON.int(object["total_amount"]) ?? (offset + items.count)
            offset += items.count
            if records.count >= total || items.count < limit { break }
            page += 1
        }
        return records
    }

    public func createRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        try await writeRecord(method: "POST", account: account, zone: zone,
                              name: name, type: type, value: value, ttl: ttl,
                              credential: credential, http: http)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        // recordID 形如 "完整域名/类型"。
        let parts = record.recordID.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let fullName = parts.count >= 2 ? parts[0] : record.fqdn
        let type = parts.count >= 2 ? parts[1] : record.type
        let relative = relativeRecordName(fullName: fullName, zone: zone.name)
        return try await writeRecord(method: "PUT", account: account, zone: zone,
                                     name: relative == "@" ? "@" : relative,
                                     type: type, value: value, ttl: ttl,
                                     credential: credential, http: http)
    }

    // MARK: 内部

    private func writeRecord(method: String,
                             account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let fullName = DDNSValidator.fullName(zone: zone.name, name: name)
        let payload: [String: Any] = [
            "ttl": ttl,
            "resource_records": [
                ["content": [value], "enabled": true],
            ],
        ]
        let request = try makeRequest(
            method: method,
            path: "/zones/\(DDNSEncoding.pathEscape(zone.name))/\(DDNSEncoding.pathEscape(fullName))/\(DDNSEncoding.pathEscape(type))",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
        if let object = DDNSJSON.object(response.body),
           let updated = mapRecord(object, account: account, zone: zone.name) {
            return updated
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: "\(fullName.lowercased())/\(type.uppercased())",
                          name: relativeRecordName(fullName: fullName, zone: zone.name),
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    private func makeRequest(method: String,
                             path: String,
                             query: [(String, String)] = [],
                             credential: DDNSCredential,
                             json: [String: Any]? = nil) throws -> DDNSHTTPRequest {
        var urlString = Self.base + path
        if !query.isEmpty {
            urlString += "?" + DDNSEncoding.queryString(query)
        }
        guard let url = URL(string: urlString) else {
            throw DDNSProviderError.message(L10n.t("Gcore 请求地址不合法"))
        }
        var headers = [
            "Authorization": "APIKey \(credential.primary)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func mapRecord(_ item: [String: Any],
                           account: DDNSAccount,
                           zone: String) -> DDNSRecord? {
        guard let fullName = DDNSJSON.string(item["name"]),
              let type = DDNSJSON.string(item["type"]) else { return nil }
        let trimmedName = fullName.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let values = ddnsExtraBFlattenContent(item)
        let resourceRecords = DDNSJSON.array(item["resource_records"])
        let enabled = DDNSJSON.bool(resourceRecords.first?["enabled"]) ?? true
        let ttl = DDNSJSON.int(item["ttl"]) ?? 120
        return DDNSRecord(accountID: account.id,
                          zone: zone,
                          recordID: "\(trimmedName.lowercased())/\(type.uppercased())",
                          name: relativeRecordName(fullName: trimmedName, zone: zone),
                          type: type.uppercased(),
                          value: values.joined(separator: ","),
                          ttl: ttl,
                          enabled: enabled,
                          line: nil,
                          updatedAt: nil)
    }
}

// MARK: - Spaceship

public struct SpaceshipDDNSProvider: DDNSProviderAPI {

    static let base = "https://spaceship.dev/api/v1"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        let take = 100
        var skip = 0
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/domains",
                query: [("take", "\(take)"), ("skip", "\(skip)")],
                credential: credential)
            let response = try await http.send(request)
            guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
            guard let object = DDNSJSON.object(response.body) else {
                throw ddnsExtraBHTTPError(response)
            }
            let items = DDNSJSON.array(object["items"])
            if items.isEmpty { break }
            for item in items {
                guard let name = DDNSJSON.string(item["name"]) ?? DDNSJSON.string(item["domain"]),
                      !name.isEmpty else { continue }
                let lower = name.lowercased()
                zones.append(DDNSZone(accountID: account.id, id: lower, name: lower))
            }
            let total = DDNSJSON.int(object["total"]) ?? (skip + items.count)
            skip += items.count
            if zones.count >= total || items.count < take { break }
            page += 1
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        let take = 500
        var skip = 0
        var page = 1
        while page <= 100 {
            let request = try makeRequest(
                method: "GET",
                path: "/dns/records/\(DDNSEncoding.pathEscape(zone.name))",
                query: [("take", "\(take)"), ("skip", "\(skip)")],
                credential: credential)
            let response = try await http.send(request)
            guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
            guard let object = DDNSJSON.object(response.body) else {
                throw ddnsExtraBHTTPError(response)
            }
            let items = DDNSJSON.array(object["items"])
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, account: account, zone: zone.name) {
                    records.append(record)
                }
            }
            let total = DDNSJSON.int(object["total"]) ?? (skip + items.count)
            skip += items.count
            if records.count >= total || items.count < take { break }
            page += 1
        }
        return records
    }

    public func createRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        try await writeRecord(account: account, zone: zone, name: name,
                              type: type, value: value, ttl: ttl,
                              credential: credential, http: http)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        // Spaceship 没有单条记录更新接口：先删除旧记录，再写入新记录。
        let deletePayload: [[String: Any]] = [[
            "type": record.type,
            "address": record.value,
            "name": record.name,
        ]]
        let deleteBody = try? JSONSerialization.data(withJSONObject: deletePayload, options: [.sortedKeys])
        let deleteRequest = try makeRequest(
            method: "DELETE",
            path: "/dns/records/\(DDNSEncoding.pathEscape(zone.name))",
            credential: credential,
            rawBody: deleteBody)
        let deleteResponse = try await http.send(deleteRequest)
        guard deleteResponse.isSuccess else { throw ddnsExtraBHTTPError(deleteResponse) }

        return try await writeRecord(account: account, zone: zone, name: record.name,
                                     type: record.type, value: value, ttl: ttl,
                                     credential: credential, http: http)
    }

    // MARK: 内部

    private func writeRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let payload: [String: Any] = [
            "force": true,
            "items": [[
                "type": type,
                "address": value,
                "name": name,
                "ttl": ttl,
            ]],
        ]
        let request = try makeRequest(
            method: "PUT",
            path: "/dns/records/\(DDNSEncoding.pathEscape(zone.name))",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else { throw ddnsExtraBHTTPError(response) }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: "\(name.lowercased())/\(type.uppercased())/\(value)",
                          name: name.lowercased(),
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    private func makeRequest(method: String,
                             path: String,
                             query: [(String, String)] = [],
                             credential: DDNSCredential,
                             json: [String: Any]? = nil,
                             rawBody: Data? = nil) throws -> DDNSHTTPRequest {
        var urlString = Self.base + path
        if !query.isEmpty {
            urlString += "?" + DDNSEncoding.queryString(query)
        }
        guard let url = URL(string: urlString) else {
            throw DDNSProviderError.message(L10n.t("Spaceship 请求地址不合法"))
        }
        var headers = [
            "X-API-Key": credential.primary,
            "X-API-Secret": credential.secondary ?? "",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        } else if let rawBody {
            headers["Content-Type"] = "application/json"
            body = rawBody
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func mapRecord(_ item: [String: Any],
                           account: DDNSAccount,
                           zone: String) -> DDNSRecord? {
        guard let type = DDNSJSON.string(item["type"]),
              let address = DDNSJSON.string(item["address"]) else { return nil }
        let rawName = (DDNSJSON.string(item["name"]) ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let name: String
        if rawName.isEmpty || rawName == "@" {
            name = "@"
        } else if rawName.lowercased() == zone.lowercased() {
            name = "@"
        } else if rawName.lowercased().hasSuffix("." + zone.lowercased()) {
            name = relativeRecordName(fullName: rawName, zone: zone)
        } else {
            name = rawName.lowercased()
        }
        let ttl = DDNSJSON.int(item["ttl"]) ?? 600
        return DDNSRecord(accountID: account.id,
                          zone: zone,
                          recordID: "\(name)/\(type.uppercased())/\(address)",
                          name: name,
                          type: type.uppercased(),
                          value: address,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }
}

// MARK: - 腾讯云 DNSPod（TC3-HMAC-SHA256）

public struct TencentCloudDDNSProvider: DDNSProviderAPI {

    static let endpoint = "https://dnspod.tencentcloudapi.com"
    static let host = "dnspod.tencentcloudapi.com"
    static let service = "dnspod"
    static let version = "2021-03-23"
    static let contentType = "application/json; charset=utf-8"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        let limit = 100
        var offset = 0
        var page = 1
        while page <= 100 {
            let response = try await call(
                "DescribeDomainList",
                payload: ["Limit": limit, "Offset": offset],
                credential: credential, http: http)
            let items = DDNSJSON.array(response["DomainList"])
            if items.isEmpty { break }
            for item in items {
                guard let name = DDNSJSON.string(item["DomainName"]), !name.isEmpty else { continue }
                let id = DDNSJSON.string(item["DomainId"]) ?? name
                zones.append(DDNSZone(accountID: account.id, id: id, name: name.lowercased()))
            }
            let total = DDNSJSON.int(DDNSJSON.dictionary(response["DomainCountInfo"])?["TotalCount"])
                ?? (offset + items.count)
            offset += items.count
            if zones.count >= total || items.count < limit { break }
            page += 1
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        let limit = 3000
        var offset = 0
        var page = 1
        while page <= 50 {
            let response = try await call(
                "DescribeRecordList",
                payload: ["Domain": zone.name, "Limit": limit, "Offset": offset],
                credential: credential, http: http)
            let items = DDNSJSON.array(response["RecordList"])
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, account: account, zone: zone.name) {
                    records.append(record)
                }
            }
            let total = DDNSJSON.int(DDNSJSON.dictionary(response["RecordCountInfo"])?["TotalCount"])
                ?? (offset + items.count)
            offset += items.count
            if records.count >= total || items.count < limit { break }
            page += 1
        }
        return records
    }

    public func createRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             name: String,
                             type: String,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let line = "默认"
        let response = try await call(
            "CreateRecord",
            payload: [
                "Domain": zone.name,
                "SubDomain": name,
                "RecordType": type.uppercased(),
                "RecordLine": line,
                "Value": value,
                "TTL": ttl,
            ],
            credential: credential, http: http)
        guard let recordID = DDNSJSON.string(response["RecordId"]) else {
            throw DDNSProviderError.message(L10n.t("腾讯云创建记录后没有返回记录 ID"))
        }
        return DDNSRecord(accountID: account.id, zone: zone.name, recordID: recordID,
                          name: name, type: type.uppercased(), value: value,
                          ttl: ttl, enabled: true, line: line, updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let line = record.line ?? "默认"
        var payload: [String: Any] = [
            "Domain": zone.name,
            "SubDomain": record.name,
            "RecordType": record.type.uppercased(),
            "RecordLine": line,
            "Value": value,
            "TTL": ttl,
        ]
        if let numericID = Int(record.recordID) {
            payload["RecordId"] = numericID
        } else {
            payload["RecordId"] = record.recordID
        }
        let response = try await call("ModifyRecord", payload: payload,
                                      credential: credential, http: http)
        var updated = record
        updated.value = value
        updated.ttl = ttl
        updated.line = line
        if let newID = DDNSJSON.string(response["RecordId"]), !newID.isEmpty {
            updated.recordID = newID
        }
        return updated
    }

    // MARK: TC3 签名（纯函数，可单测）

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func hmacSHA256(key: Data, message: Data) -> Data {
        let symmetric = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symmetric)
        return Data(mac)
    }

    static func utcDateString(timestamp: Int) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    /// 生成 Authorization 头；同时可用于验证签名步骤。
    static func authorization(secretId: String,
                              secretKey: String,
                              timestamp: Int,
                              body: Data) -> String {
        let date = utcDateString(timestamp: timestamp)
        let canonicalHeaders = "content-type:\(contentType)\nhost:\(host)\n"
        let signedHeaders = "content-type;host"
        let canonicalRequest = [
            "POST",
            "/",
            "",
            canonicalHeaders,
            signedHeaders,
            sha256Hex(body),
        ].joined(separator: "\n")

        let scope = "\(date)/\(service)/tc3_request"
        let stringToSign = [
            "TC3-HMAC-SHA256",
            "\(timestamp)",
            scope,
            sha256Hex(Data(canonicalRequest.utf8)),
        ].joined(separator: "\n")

        let secretDate = hmacSHA256(key: Data(("TC3" + secretKey).utf8),
                                    message: Data(date.utf8))
        let secretService = hmacSHA256(key: secretDate, message: Data(service.utf8))
        let secretSigning = hmacSHA256(key: secretService, message: Data("tc3_request".utf8))
        let signature = hmacSHA256(key: secretSigning, message: Data(stringToSign.utf8))
            .map { String(format: "%02x", $0) }.joined()

        return "TC3-HMAC-SHA256 Credential=\(secretId)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
    }

    // MARK: 内部

    private func makeRequest(action: String,
                             payload: [String: Any],
                             credential: DDNSCredential,
                             timestamp: Int = Int(Date().timeIntervalSince1970)) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.endpoint) else {
            throw DDNSProviderError.message(L10n.t("腾讯云请求地址不合法"))
        }
        guard let body = DDNSEncoding.jsonBody(payload) else {
            throw DDNSProviderError.message(L10n.t("腾讯云请求体编码失败"))
        }
        let authorization = Self.authorization(secretId: credential.primary,
                                               secretKey: credential.secondary ?? "",
                                               timestamp: timestamp,
                                               body: body)
        let headers = [
            "Content-Type": Self.contentType,
            "Host": Self.host,
            "X-TC-Action": action,
            "X-TC-Version": Self.version,
            "X-TC-Timestamp": "\(timestamp)",
            "Authorization": authorization,
            "Accept": "application/json",
        ]
        return DDNSHTTPRequest(method: "POST", url: url, headers: headers, body: body)
    }

    private func call(_ action: String,
                      payload: [String: Any],
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> [String: Any] {
        let request = try makeRequest(action: action, payload: payload, credential: credential)
        let response = try await http.send(request)
        guard let object = DDNSJSON.object(response.body),
              let body = DDNSJSON.dictionary(object["Response"]) else {
            throw ddnsExtraBHTTPError(response)
        }
        if let error = DDNSJSON.dictionary(body["Error"]) {
            let code = DDNSJSON.string(error["Code"]) ?? ""
            let message = DDNSJSON.string(error["Message"]) ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: code.isEmpty ? message : "\(code)：\(message)")
        }
        guard response.isSuccess else {
            throw ddnsExtraBHTTPError(response)
        }
        return body
    }

    private func mapRecord(_ item: [String: Any],
                           account: DDNSAccount,
                           zone: String) -> DDNSRecord? {
        guard let id = DDNSJSON.string(item["RecordId"]),
              let type = DDNSJSON.string(item["RecordType"]) else { return nil }
        let rawName = (DDNSJSON.string(item["SubDomain"]) ?? "@")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let name = rawName.isEmpty ? "@" : rawName.lowercased()
        let value = DDNSJSON.string(item["Value"]) ?? ""
        let ttl = DDNSJSON.int(item["TTL"]) ?? 600
        let enabled = DDNSJSON.bool(item["Enabled"]) ?? true
        return DDNSRecord(accountID: account.id,
                          zone: zone,
                          recordID: id,
                          name: name,
                          type: type.uppercased(),
                          value: value,
                          ttl: ttl,
                          enabled: enabled,
                          line: DDNSJSON.string(item["RecordLine"]),
                          updatedAt: parseDDNSISO8601(DDNSJSON.string(item["UpdatedOn"])))
    }
}
