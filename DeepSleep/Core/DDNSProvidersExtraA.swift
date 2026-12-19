//
//  DDNSProvidersExtraA.swift
//  Deep Sleep
//
//  六家 DNS 服务商的接口适配：Porkbun、GoDaddy v3、NameSilo、deSEC、dynv6、Vercel。
//
//  ## 约定
//
//  - 每个适配器只做「拼请求 → 发请求 → 解析响应」，不保存状态。
//  - 所有请求都走注入的 `DDNSHTTPClient`，测试用 mock 断言，不联网。
//  - **异常消息不带请求头、请求体、Token**；只带 HTTP 状态码与服务商返回的
//    错误文本（截断）。
//
//  ## 各家差异
//
//  - Porkbun：POST JSON，body 带 apikey / secretapikey；响应 status=SUCCESS。
//  - GoDaddy v3：Bearer Personal Access Token；记录 ID 是服务端 recordId，
//    更新只能先 DELETE 再 POST（v3 没有安全的单条 PATCH）。
//  - NameSilo：GET + XML，reply code 300 才算成功（HTTP 200 也可能是业务错误）。
//  - deSEC：Token 认证，rrsets 以 (subname, type) 为键；TTL 限制 3600–86400。
//  - dynv6：Bearer HTTP Token，v2 zones / records；根域名 A/AAAA 通过 PATCH
//    zone 的 ipv4address / ipv6prefix 维护。
//  - Vercel：Bearer Access Token；域名用 apexName 当 zone，记录 name 是相对值。
//

import Foundation

// MARK: - 共用小工具

/// 服务商错误文本：优先 JSON 里的 message / detail / error，否则截断原文。
private func ddnsExtraAErrorText(_ response: DDNSHTTPResponse) -> String {
    if let object = DDNSJSON.object(response.body) {
        if let message = DDNSJSON.string(object["message"]), !message.isEmpty {
            return shortDDNSText(message)
        }
        if let detail = DDNSJSON.string(object["detail"]), !detail.isEmpty {
            return shortDDNSText(detail)
        }
        if let error = DDNSJSON.string(object["error"]), !error.isEmpty {
            return shortDDNSText(error)
        }
        if let error = DDNSJSON.dictionary(object["error"]),
           let message = DDNSJSON.string(error["message"]), !message.isEmpty {
            return shortDDNSText(message)
        }
    }
    return shortDDNSText(response.text)
}

/// 顶层 JSON 数组解析；不是数组返回 nil。
private func ddnsExtraAJSONArray(_ data: Data) -> [[String: Any]]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
}

/// 列表接口通用解析：成功返回数组；`{"items":[...]}` 之类也兼容。
private func ddnsExtraADecodeArray(_ response: DDNSHTTPResponse) throws -> [[String: Any]] {
    guard response.isSuccess else {
        throw DDNSProviderError.http(status: response.statusCode,
                                     message: ddnsExtraAErrorText(response))
    }
    if let array = ddnsExtraAJSONArray(response.body) { return array }
    if response.body.isEmpty { return [] }
    if let object = DDNSJSON.object(response.body) {
        for key in ["items", "records", "domains", "result", "zones"] {
            let items = DDNSJSON.array(object[key])
            if !items.isEmpty { return items }
        }
        return []
    }
    throw DDNSProviderError.http(status: response.statusCode,
                                 message: shortDDNSText(response.text))
}

/// 对象接口通用解析：校验 HTTP 状态并取出 JSON 对象。
private func ddnsExtraADecodeObject(_ response: DDNSHTTPResponse) throws -> [String: Any] {
    guard let object = DDNSJSON.object(response.body) else {
        throw DDNSProviderError.http(status: response.statusCode,
                                     message: shortDDNSText(response.text))
    }
    guard response.isSuccess else {
        throw DDNSProviderError.http(status: response.statusCode,
                                     message: ddnsExtraAErrorText(response))
    }
    return object
}

/// 相对主机记录归一化：空串与 `@` 都当成根域名。
private func ddnsExtraARelativeName(_ raw: String, zone: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed == "@" { return "@" }
    return relativeRecordName(fullName: trimmed, zone: zone)
}

// MARK: - Porkbun

public struct PorkbunDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.porkbun.com/api/json/v3"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        var start: String?
        for _ in 0..<20 {
            var payload: [String: Any] = [:]
            if let start { payload["start"] = start }
            let request = try makeRequest(path: "/domain/listAll",
                                          credential: credential,
                                          payload: payload)
            let response = try await http.send(request)
            let body = try envelope(response)
            let items = DDNSJSON.array(body["domains"])
            for item in items {
                guard let name = DDNSJSON.string(item["domain"])
                    ?? DDNSJSON.string(item["name"]) else { continue }
                let lower = name.lowercased()
                if zones.contains(where: { $0.name == lower }) { continue }
                zones.append(DDNSZone(accountID: account.id, id: lower, name: lower))
            }
            // listAll 一次最多 1000 条，满页时用最后一条域名继续翻。
            if items.count < 1000 { break }
            guard let last = items.last,
                  let lastName = DDNSJSON.string(last["domain"]),
                  !lastName.isEmpty, lastName != start else { break }
            start = lastName
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        let request = try makeRequest(
            path: "/dns/retrieve/\(DDNSEncoding.pathEscape(zone.name))",
            credential: credential,
            payload: [:])
        let response = try await http.send(request)
        let body = try envelope(response)
        return DDNSJSON.array(body["records"]).compactMap { item in
            guard let type = DDNSJSON.string(item["type"]), !type.isEmpty else { return nil }
            let fullName = DDNSJSON.string(item["name"]) ?? ""
            return DDNSRecord(accountID: account.id,
                              zone: zone.name,
                              recordID: DDNSJSON.string(item["id"]) ?? "",
                              name: ddnsExtraARelativeName(fullName, zone: zone.name),
                              type: type.uppercased(),
                              value: DDNSJSON.string(item["content"]) ?? "",
                              ttl: DDNSJSON.int(item["ttl"]) ?? 600,
                              enabled: true,
                              line: nil,
                              updatedAt: nil)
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
        let sub = (name == "@" || name.isEmpty) ? "" : name.lowercased()
        let normalizedType = type.uppercased()
        let payload: [String: Any] = [
            "name": sub,
            "type": normalizedType,
            "content": value,
            "ttl": "\(ttl)",
        ]
        let request = try makeRequest(
            path: "/dns/create/\(DDNSEncoding.pathEscape(zone.name))",
            credential: credential,
            payload: payload)
        let response = try await http.send(request)
        let body = try envelope(response)
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: DDNSJSON.string(body["id"]) ?? "",
                          name: sub.isEmpty ? "@" : sub,
                          type: normalizedType,
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let normalizedType = record.type.uppercased()
        let sub = (record.name == "@" || record.name.isEmpty) ? nil : record.name.lowercased()
        var path = "/dns/editByNameType/\(DDNSEncoding.pathEscape(zone.name))/\(DDNSEncoding.pathEscape(normalizedType))"
        if let sub {
            path += "/\(DDNSEncoding.pathEscape(sub))"
        }
        let payload: [String: Any] = [
            "content": value,
            "ttl": "\(ttl)",
        ]
        let request = try makeRequest(path: path, credential: credential, payload: payload)
        let response = try await http.send(request)
        _ = try envelope(response)
        var updated = record
        updated.value = value
        updated.ttl = ttl
        return updated
    }

    // MARK: 内部

    private func makeRequest(path: String,
                             credential: DDNSCredential,
                             payload: [String: Any]) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.base + path) else {
            throw DDNSProviderError.message(L10n.t("Porkbun 请求地址不合法"))
        }
        // 凭据只放 body，绝不进 error 文本。
        var body: [String: Any] = payload
        body["apikey"] = credential.primary
        body["secretapikey"] = credential.secondary ?? ""
        guard let data = DDNSEncoding.jsonBody(body) else {
            throw DDNSProviderError.message(L10n.t("Porkbun 请求体编码失败"))
        }
        return DDNSHTTPRequest(method: "POST",
                               url: url,
                               headers: [
                                   "Content-Type": "application/json",
                                   "Accept": "application/json",
                               ],
                               body: data)
    }

    /// 校验 HTTP 状态与 Porkbun 的 `status` 字段。
    private func envelope(_ response: DDNSHTTPResponse) throws -> [String: Any] {
        guard let object = DDNSJSON.object(response.body) else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        let status = (DDNSJSON.string(object["status"]) ?? "").uppercased()
        guard response.isSuccess, status == "SUCCESS" else {
            let message = DDNSJSON.string(object["message"]) ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode, message: message)
        }
        return object
    }
}

// MARK: - GoDaddy v3

public struct GoDaddyDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.godaddy.com/v3/domains/zones"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        for page in 1...50 {
            let request = try makeRequest(
                method: "GET",
                path: "",
                query: [("page", "\(page)"), ("pageSize", "100")],
                credential: credential)
            let response = try await http.send(request)
            let items = try ddnsExtraADecodeArray(response)
            if items.isEmpty { break }
            for item in items {
                guard let raw = DDNSJSON.string(item["name"])
                    ?? DDNSJSON.string(item["domain"])
                    ?? DDNSJSON.string(item["zone"]) else { continue }
                let name = raw.lowercased()
                if zones.contains(where: { $0.name == name }) { continue }
                zones.append(DDNSZone(accountID: account.id, id: name, name: name))
            }
            if items.count < 100 { break }
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        for page in 1...50 {
            let request = try makeRequest(
                method: "GET",
                path: "/\(DDNSEncoding.pathEscape(zone.name))/dns-records",
                query: [("page", "\(page)"), ("pageSize", "100")],
                credential: credential)
            let response = try await http.send(request)
            let items = try ddnsExtraADecodeArray(response)
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, accountID: account.id, zone: zone.name) {
                    records.append(record)
                }
            }
            if items.count < 100 { break }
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
        let sub = (name == "@" || name.isEmpty) ? "@" : name.lowercased()
        let normalizedType = type.uppercased()
        let payload: [String: Any] = [
            "name": sub,
            "type": normalizedType,
            "data": value,
            "ttl": ttl,
        ]
        let request = try makeRequest(
            method: "POST",
            path: "/\(DDNSEncoding.pathEscape(zone.name))/dns-records",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let object = DDNSJSON.object(response.body) {
            if let record = mapRecord(object, accountID: account.id, zone: zone.name),
               !record.recordID.isEmpty {
                return record
            }
            if let nested = DDNSJSON.dictionary(object["record"]),
               let record = mapRecord(nested, accountID: account.id, zone: zone.name),
               !record.recordID.isEmpty {
                return record
            }
        }
        // 创建响应不一定带 recordId：按 type + name 再查一次拿真实 ID。
        if let found = try? await findRecord(account: account, zone: zone, name: sub,
                                             type: normalizedType, credential: credential,
                                             http: http) {
            return found
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: "",
                          name: sub,
                          type: normalizedType,
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        // v3 没有安全的单条 PATCH：先按 recordId 删除旧记录，再创建新记录。
        if !record.recordID.isEmpty {
            let deleteRequest = try makeRequest(
                method: "DELETE",
                path: "/\(DDNSEncoding.pathEscape(zone.name))/dns-records/\(DDNSEncoding.pathEscape(record.recordID))",
                credential: credential)
            let deleteResponse = try await http.send(deleteRequest)
            if deleteResponse.statusCode != 404 {
                guard deleteResponse.isSuccess else {
                    throw DDNSProviderError.http(status: deleteResponse.statusCode,
                                                 message: ddnsExtraAErrorText(deleteResponse))
                }
            }
        }
        return try await createRecord(account: account,
                                      zone: zone,
                                      name: record.name,
                                      type: record.type,
                                      value: value,
                                      ttl: ttl,
                                      credential: credential,
                                      http: http)
    }

    // MARK: 内部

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
            throw DDNSProviderError.message(L10n.t("GoDaddy 请求地址不合法"))
        }
        var headers = [
            "Authorization": "Bearer \(credential.primary)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func findRecord(account: DDNSAccount,
                            zone: DDNSZone,
                            name: String,
                            type: String,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> DDNSRecord? {
        let request = try makeRequest(
            method: "GET",
            path: "/\(DDNSEncoding.pathEscape(zone.name))/dns-records",
            query: [("type", type), ("name", name), ("page", "1"), ("pageSize", "100")],
            credential: credential)
        let response = try await http.send(request)
        let items = try ddnsExtraADecodeArray(response)
        for item in items {
            guard let record = mapRecord(item, accountID: account.id, zone: zone.name),
                  !record.recordID.isEmpty else { continue }
            if record.name.lowercased() == name.lowercased()
                && record.type.uppercased() == type.uppercased() {
                return record
            }
        }
        return nil
    }

    private func mapRecord(_ item: [String: Any],
                           accountID: UUID,
                           zone: String) -> DDNSRecord? {
        guard let type = DDNSJSON.string(item["type"]), !type.isEmpty else { return nil }
        let id = DDNSJSON.string(item["recordId"]) ?? DDNSJSON.string(item["id"]) ?? ""
        let rawName = DDNSJSON.string(item["name"]) ?? "@"
        let value = DDNSJSON.string(item["data"]) ?? DDNSJSON.string(item["value"]) ?? ""
        return DDNSRecord(accountID: accountID,
                          zone: zone,
                          recordID: id,
                          name: ddnsExtraARelativeName(rawName, zone: zone),
                          type: type.uppercased(),
                          value: value,
                          ttl: DDNSJSON.int(item["ttl"]) ?? 600,
                          enabled: DDNSJSON.bool(item["enabled"]) ?? true,
                          line: nil,
                          updatedAt: parseDDNSISO8601(DDNSJSON.string(item["updatedAt"])))
    }
}

// MARK: - NameSilo

/// NameSilo XML 响应解析。
private final class NameSiloXMLDelegate: NSObject, XMLParserDelegate {
    var code: String?
    var detail: String?
    var recordID: String?
    var domains: [String] = []
    var records: [[String: String]] = []

    private var textBuffer = ""
    private var currentRecord: [String: String]?
    private var inDomains = false

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        textBuffer = ""
        if elementName == "domains" { inDomains = true }
        if elementName == "resource_record" { currentRecord = [:] }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        textBuffer += string
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        let text = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "code":
            if code == nil { code = text }
        case "detail":
            if detail == nil { detail = text }
        case "record_id":
            if currentRecord != nil {
                currentRecord?["record_id"] = text
            } else if recordID == nil {
                recordID = text
            }
        case "type", "host", "value", "ttl", "distance":
            if currentRecord != nil { currentRecord?[elementName] = text }
        case "domain":
            if inDomains, !text.isEmpty { domains.append(text) }
        case "domains":
            inDomains = false
        case "resource_record":
            if let record = currentRecord { records.append(record) }
            currentRecord = nil
        default:
            break
        }
        textBuffer = ""
    }
}

public struct NameSiloDDNSProvider: DDNSProviderAPI {

    static let base = "https://www.namesilo.com/api"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        let parsed = try await call("listDomains",
                                    params: [],
                                    credential: credential,
                                    http: http)
        var zones: [DDNSZone] = []
        for raw in parsed.domains {
            let name = raw.lowercased()
            if zones.contains(where: { $0.name == name }) { continue }
            zones.append(DDNSZone(accountID: account.id, id: name, name: name))
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        let parsed = try await call("dnsListRecords",
                                    params: [("domain", zone.name)],
                                    credential: credential,
                                    http: http)
        return parsed.records.compactMap { item in
            guard let type = item["type"], !type.isEmpty else { return nil }
            let host = item["host"] ?? ""
            return DDNSRecord(accountID: account.id,
                              zone: zone.name,
                              recordID: item["record_id"] ?? "",
                              name: ddnsExtraARelativeName(host, zone: zone.name),
                              type: type.uppercased(),
                              value: item["value"] ?? "",
                              ttl: Int(item["ttl"] ?? "") ?? 3600,
                              enabled: true,
                              line: nil,
                              updatedAt: nil)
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
        let host = (name == "@" || name.isEmpty) ? "@" : name.lowercased()
        let normalizedType = type.uppercased()
        let parsed = try await call("dnsAddRecord",
                                    params: [
                                        ("domain", zone.name),
                                        ("rrhost", host),
                                        ("rrtype", normalizedType),
                                        ("rrvalue", value),
                                        ("rrttl", "\(ttl)"),
                                    ],
                                    credential: credential,
                                    http: http)
        var recordID = parsed.recordID ?? ""
        if recordID.isEmpty,
           let found = try? await findRecordID(account: account, zone: zone, name: host,
                                               type: normalizedType,
                                               credential: credential, http: http) {
            recordID = found
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: recordID,
                          name: host,
                          type: normalizedType,
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let host = (record.name == "@" || record.name.isEmpty) ? "@" : record.name.lowercased()
        let parsed = try await call("dnsUpdateRecord",
                                    params: [
                                        ("domain", zone.name),
                                        ("rrhost", host),
                                        ("rrid", record.recordID),
                                        ("rrvalue", value),
                                        ("rrttl", "\(ttl)"),
                                    ],
                                    credential: credential,
                                    http: http)
        var updated = record
        updated.value = value
        updated.ttl = ttl
        if let newID = parsed.recordID, !newID.isEmpty { updated.recordID = newID }
        return updated
    }

    // MARK: 内部

    private func makeRequest(action: String,
                             params: [(String, String)],
                             credential: DDNSCredential) throws -> DDNSHTTPRequest {
        var all: [(String, String)] = [
            ("version", "1"),
            ("type", "xml"),
            ("key", credential.primary),
        ]
        all.append(contentsOf: params)
        let urlString = "\(Self.base)/\(action)?\(DDNSEncoding.queryString(all))"
        guard let url = URL(string: urlString) else {
            throw DDNSProviderError.message(L10n.t("NameSilo 请求地址不合法"))
        }
        return DDNSHTTPRequest(method: "GET",
                               url: url,
                               headers: ["Accept": "application/xml"])
    }

    private func parseXML(_ text: String) -> NameSiloXMLDelegate? {
        guard let data = text.data(using: .utf8) else { return nil }
        let delegate = NameSiloXMLDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        return parser.parse() ? delegate : nil
    }

    /// 发请求并校验 NameSilo 的 reply code（300 才是成功）。
    private func call(_ action: String,
                      params: [(String, String)],
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> NameSiloXMLDelegate {
        let request = try makeRequest(action: action, params: params, credential: credential)
        let response = try await http.send(request)
        let parsed = parseXML(response.text)
        guard response.isSuccess else {
            if let detail = parsed?.detail, !detail.isEmpty {
                throw DDNSProviderError.http(status: response.statusCode, message: detail)
            }
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        guard let parsed else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: shortDDNSText(response.text))
        }
        guard parsed.code == "300" else {
            let message = parsed.detail ?? shortDDNSText(response.text)
            throw DDNSProviderError.http(status: response.statusCode, message: message)
        }
        return parsed
    }

    private func findRecordID(account: DDNSAccount,
                              zone: DDNSZone,
                              name: String,
                              type: String,
                              credential: DDNSCredential,
                              http: DDNSHTTPClient) async throws -> String? {
        let records = try await listRecords(account: account, zone: zone,
                                            credential: credential, http: http)
        let target = name.lowercased()
        return records.first(where: {
            $0.name.lowercased() == target && $0.type.uppercased() == type.uppercased()
        })?.recordID
    }
}

// MARK: - deSEC

public struct DeSECDDNSProvider: DDNSProviderAPI {

    static let base = "https://desec.io/api/v1"
    static let minTTL = 3600
    static let maxTTL = 86400

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        let request = try makeRequest(method: "GET", path: "/domains/", credential: credential)
        let response = try await http.send(request)
        let items = try ddnsExtraADecodeArray(response)
        return items.compactMap { item in
            guard let name = DDNSJSON.string(item["name"]), !name.isEmpty else { return nil }
            let lower = name.lowercased()
            return DDNSZone(accountID: account.id, id: lower, name: lower)
        }
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        let request = try makeRequest(
            method: "GET",
            path: "/domains/\(DDNSEncoding.pathEscape(zone.name))/rrsets/",
            credential: credential)
        let response = try await http.send(request)
        let items = try ddnsExtraADecodeArray(response)
        var records: [DDNSRecord] = []
        for item in items {
            let values = (item["records"] as? [Any])?.compactMap { $0 as? String } ?? []
            if values.isEmpty {
                if let record = mapRRSet(item, accountID: account.id, zone: zone.name) {
                    records.append(record)
                }
                continue
            }
            for index in values.indices {
                if let record = mapRRSet(item, accountID: account.id, zone: zone.name,
                                         valueIndex: index) {
                    records.append(record)
                }
            }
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
        let sub = (name == "@" || name.isEmpty) ? "" : name.lowercased()
        let normalizedType = type.uppercased()
        let clampedTTL = Self.clampTTL(ttl)
        let payload: [String: Any] = [
            "subname": sub,
            "type": normalizedType,
            "ttl": clampedTTL,
            "records": [value],
        ]
        let request = try makeRequest(
            method: "POST",
            path: "/domains/\(DDNSEncoding.pathEscape(zone.name))/rrsets/",
            credential: credential,
            jsonObject: payload)
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let array = ddnsExtraAJSONArray(response.body), let first = array.first,
           let record = mapRRSet(first, accountID: account.id, zone: zone.name) {
            return record
        }
        if let object = DDNSJSON.object(response.body),
           let record = mapRRSet(object, accountID: account.id, zone: zone.name) {
            return record
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: "\(sub.isEmpty ? "@" : sub)|\(normalizedType)#0",
                          name: sub.isEmpty ? "@" : sub,
                          type: normalizedType,
                          value: value,
                          ttl: clampedTTL,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let sub = (record.name == "@" || record.name.isEmpty) ? "" : record.name.lowercased()
        let normalizedType = record.type.uppercased()
        let clampedTTL = Self.clampTTL(ttl)
        let item: [String: Any] = [
            "subname": sub,
            "type": normalizedType,
            "ttl": clampedTTL,
            "records": [value],
        ]
        let request = try makeRequest(
            method: "PATCH",
            path: "/domains/\(DDNSEncoding.pathEscape(zone.name))/rrsets/",
            credential: credential,
            jsonArray: [item])
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let array = ddnsExtraAJSONArray(response.body) {
            for element in array {
                guard let mapped = mapRRSet(element, accountID: account.id, zone: zone.name),
                      mapped.type == normalizedType,
                      (DDNSJSON.string(element["subname"]) ?? "").lowercased() == sub else {
                    continue
                }
                return mapped
            }
        }
        var updated = record
        updated.value = value
        updated.ttl = clampedTTL
        updated.recordID = "\(sub.isEmpty ? "@" : sub)|\(normalizedType)#0"
        return updated
    }

    // MARK: 内部

    static func clampTTL(_ ttl: Int) -> Int {
        min(max(ttl, minTTL), maxTTL)
    }

    private func makeRequest(method: String,
                             path: String,
                             credential: DDNSCredential,
                             jsonObject: [String: Any]? = nil,
                             jsonArray: [[String: Any]]? = nil) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.base + path) else {
            throw DDNSProviderError.message(L10n.t("deSEC 请求地址不合法"))
        }
        var headers = [
            "Authorization": "Token \(credential.primary)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let jsonObject {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(jsonObject)
        } else if let jsonArray {
            headers["Content-Type"] = "application/json"
            body = try? JSONSerialization.data(withJSONObject: jsonArray, options: [.sortedKeys])
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func mapRRSet(_ item: [String: Any],
                          accountID: UUID,
                          zone: String,
                          valueIndex: Int = 0) -> DDNSRecord? {
        guard let type = DDNSJSON.string(item["type"]), !type.isEmpty else { return nil }
        let sub = DDNSJSON.string(item["subname"]) ?? ""
        let values = (item["records"] as? [Any])?.compactMap { $0 as? String } ?? []
        let value: String
        if values.isEmpty {
            value = ""
        } else {
            value = values[min(valueIndex, values.count - 1)]
        }
        let normalizedType = type.uppercased()
        let name = sub.isEmpty ? "@" : ddnsExtraARelativeName(sub, zone: zone)
        let idSub = sub.isEmpty ? "@" : sub.lowercased()
        let updatedAt = parseDDNSISO8601(DDNSJSON.string(item["updated"]))
            ?? parseDDNSISO8601(DDNSJSON.string(item["created"]))
        return DDNSRecord(accountID: accountID,
                          zone: zone,
                          recordID: "\(idSub)|\(normalizedType)#\(valueIndex)",
                          name: name,
                          type: normalizedType,
                          value: value,
                          ttl: DDNSJSON.int(item["ttl"]) ?? Self.minTTL,
                          enabled: true,
                          line: nil,
                          updatedAt: updatedAt)
    }
}

// MARK: - dynv6

public struct Dynv6DDNSProvider: DDNSProviderAPI {

    static let base = "https://dynv6.com"
    /// 根域名 A/AAAA 记录在 dynv6 里对应 zone 的 ipv4address / ipv6prefix 字段。
    static let zoneIPv4RecordID = "zone:ipv4"
    static let zoneIPv6RecordID = "zone:ipv6"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        let request = try makeRequest(method: "GET", path: "/api/v2/zones", credential: credential)
        let response = try await http.send(request)
        let items = try ddnsExtraADecodeArray(response)
        return items.compactMap { item in
            guard let id = DDNSJSON.string(item["id"]),
                  let name = DDNSJSON.string(item["name"]), !name.isEmpty else { return nil }
            return DDNSZone(accountID: account.id, id: id, name: name.lowercased())
        }
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        let request = try makeRequest(
            method: "GET",
            path: "/api/v2/zones/\(DDNSEncoding.pathEscape(zone.id))/records",
            credential: credential)
        let response = try await http.send(request)
        let items = try ddnsExtraADecodeArray(response)
        var records: [DDNSRecord] = []
        for item in items {
            if let record = mapRecord(item, accountID: account.id, zone: zone.name) {
                records.append(record)
            }
        }
        // zone 根域名的 A/AAAA 不在 records 列表里，来自 zone 详情。
        if let detail = try? await fetchZoneDetail(zone: zone, credential: credential, http: http) {
            if let ipv4 = detail.ipv4, !ipv4.isEmpty {
                records.append(DDNSRecord(accountID: account.id, zone: zone.name,
                                          recordID: Self.zoneIPv4RecordID, name: "@",
                                          type: "A", value: ipv4, ttl: 600,
                                          enabled: true, line: nil, updatedAt: nil))
            }
            if let ipv6 = detail.ipv6, !ipv6.isEmpty {
                records.append(DDNSRecord(accountID: account.id, zone: zone.name,
                                          recordID: Self.zoneIPv6RecordID, name: "@",
                                          type: "AAAA", value: ipv6, ttl: 600,
                                          enabled: true, line: nil, updatedAt: nil))
            }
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
        let normalizedType = type.uppercased()
        if (name == "@" || name.isEmpty) && (normalizedType == "A" || normalizedType == "AAAA") {
            return try await updateZoneAddress(account: account, zone: zone,
                                               type: normalizedType, value: value,
                                               ttl: ttl, credential: credential, http: http)
        }
        let rel = (name == "@" || name.isEmpty) ? "" : name.lowercased()
        let payload: [String: Any] = [
            "name": rel,
            "type": normalizedType,
            "data": value,
        ]
        let request = try makeRequest(
            method: "POST",
            path: "/api/v2/zones/\(DDNSEncoding.pathEscape(zone.id))/records",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let object = DDNSJSON.object(response.body),
           let record = mapRecord(object, accountID: account.id, zone: zone.name),
           !record.recordID.isEmpty {
            return record
        }
        if let found = try? await findRecord(account: account, zone: zone,
                                             name: rel.isEmpty ? "@" : rel,
                                             type: normalizedType,
                                             credential: credential, http: http) {
            return found
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: "",
                          name: rel.isEmpty ? "@" : rel,
                          type: normalizedType,
                          value: value,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let normalizedType = record.type.uppercased()
        let isApex = record.name == "@" || record.recordID.hasPrefix("zone:")
        if isApex && (normalizedType == "A" || normalizedType == "AAAA") {
            return try await updateZoneAddress(account: account, zone: zone,
                                               type: normalizedType, value: value,
                                               ttl: ttl, credential: credential, http: http)
        }
        let rel = (record.name == "@" || record.name.isEmpty) ? "" : record.name.lowercased()
        let payload: [String: Any] = [
            "name": rel,
            "type": normalizedType,
            "data": value,
        ]
        let request = try makeRequest(
            method: "PATCH",
            path: "/api/v2/zones/\(DDNSEncoding.pathEscape(zone.id))/records/\(DDNSEncoding.pathEscape(record.recordID))",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let object = DDNSJSON.object(response.body),
           let updated = mapRecord(object, accountID: account.id, zone: zone.name) {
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
                             credential: DDNSCredential,
                             json: [String: Any]? = nil) throws -> DDNSHTTPRequest {
        guard let url = URL(string: Self.base + path) else {
            throw DDNSProviderError.message(L10n.t("dynv6 请求地址不合法"))
        }
        var headers = [
            "Authorization": "Bearer \(credential.primary)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func fetchZoneDetail(zone: DDNSZone,
                                 credential: DDNSCredential,
                                 http: DDNSHTTPClient) async throws -> (ipv4: String?, ipv6: String?) {
        let request = try makeRequest(
            method: "GET",
            path: "/api/v2/zones/\(DDNSEncoding.pathEscape(zone.id))",
            credential: credential)
        let response = try await http.send(request)
        let object = try ddnsExtraADecodeObject(response)
        return (DDNSJSON.string(object["ipv4address"]),
                DDNSJSON.string(object["ipv6prefix"]))
    }

    private func updateZoneAddress(account: DDNSAccount,
                                   zone: DDNSZone,
                                   type: String,
                                   value: String,
                                   ttl: Int,
                                   credential: DDNSCredential,
                                   http: DDNSHTTPClient) async throws -> DDNSRecord {
        let key = type == "A" ? "ipv4address" : "ipv6prefix"
        let request = try makeRequest(
            method: "PATCH",
            path: "/api/v2/zones/\(DDNSEncoding.pathEscape(zone.id))",
            credential: credential,
            json: [key: value])
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        let recordID = type == "A" ? Self.zoneIPv4RecordID : Self.zoneIPv6RecordID
        let object = DDNSJSON.object(response.body)
        let returnedValue: String
        if let object, let stored = DDNSJSON.string(object[key]), !stored.isEmpty {
            returnedValue = stored
        } else {
            returnedValue = value
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: recordID,
                          name: "@",
                          type: type,
                          value: returnedValue,
                          ttl: ttl,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    private func findRecord(account: DDNSAccount,
                            zone: DDNSZone,
                            name: String,
                            type: String,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> DDNSRecord? {
        let request = try makeRequest(
            method: "GET",
            path: "/api/v2/zones/\(DDNSEncoding.pathEscape(zone.id))/records",
            credential: credential)
        let response = try await http.send(request)
        let items = try ddnsExtraADecodeArray(response)
        let target = name.lowercased()
        for item in items {
            guard let record = mapRecord(item, accountID: account.id, zone: zone.name),
                  !record.recordID.isEmpty else { continue }
            if record.name.lowercased() == target
                && record.type.uppercased() == type.uppercased() {
                return record
            }
        }
        return nil
    }

    private func mapRecord(_ item: [String: Any],
                           accountID: UUID,
                           zone: String) -> DDNSRecord? {
        guard let type = DDNSJSON.string(item["type"]), !type.isEmpty else { return nil }
        let rawName = DDNSJSON.string(item["name"]) ?? "@"
        let value = DDNSJSON.string(item["data"]) ?? DDNSJSON.string(item["value"]) ?? ""
        return DDNSRecord(accountID: accountID,
                          zone: zone,
                          recordID: DDNSJSON.string(item["id"]) ?? "",
                          name: ddnsExtraARelativeName(rawName, zone: zone),
                          type: type.uppercased(),
                          value: value,
                          ttl: DDNSJSON.int(item["ttl"]) ?? 600,
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }
}

// MARK: - Vercel

public struct VercelDDNSProvider: DDNSProviderAPI {

    static let base = "https://api.vercel.com"

    public init() {}

    public func listZones(account: DDNSAccount,
                          credential: DDNSCredential,
                          http: DDNSHTTPClient) async throws -> [DDNSZone] {
        var zones: [DDNSZone] = []
        var until: String?
        for _ in 0..<20 {
            var query: [(String, String)] = [("limit", "100")]
            if let until { query.append(("until", until)) }
            let request = try makeRequest(method: "GET", path: "/v5/domains",
                                          query: query, credential: credential)
            let response = try await http.send(request)
            let body = try ddnsExtraADecodeObject(response)
            let items = DDNSJSON.array(body["domains"])
            if items.isEmpty { break }
            for item in items {
                let rawName = DDNSJSON.string(item["name"]) ?? ""
                let apex = DDNSJSON.string(item["apexName"]) ?? ""
                let zoneName = (apex.isEmpty ? rawName : apex).lowercased()
                guard !zoneName.isEmpty else { continue }
                if zones.contains(where: { $0.name == zoneName }) { continue }
                zones.append(DDNSZone(accountID: account.id, id: zoneName, name: zoneName))
            }
            let pagination = DDNSJSON.dictionary(body["pagination"])
            let next = DDNSJSON.string(pagination?["next"]) ?? ""
            if items.count < 100 || next.isEmpty || next == until { break }
            until = next
        }
        return zones
    }

    public func listRecords(account: DDNSAccount,
                            zone: DDNSZone,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        var records: [DDNSRecord] = []
        var until: String?
        for _ in 0..<20 {
            var query: [(String, String)] = [("limit", "100")]
            if let until { query.append(("until", until)) }
            let request = try makeRequest(
                method: "GET",
                path: "/v4/domains/\(DDNSEncoding.pathEscape(zone.name))/records",
                query: query,
                credential: credential)
            let response = try await http.send(request)
            let body = try ddnsExtraADecodeObject(response)
            let items = DDNSJSON.array(body["records"])
            if items.isEmpty { break }
            for item in items {
                if let record = mapRecord(item, accountID: account.id, zone: zone.name) {
                    records.append(record)
                }
            }
            let pagination = DDNSJSON.dictionary(body["pagination"])
            let next = DDNSJSON.string(pagination?["next"]) ?? ""
            if items.count < 100 || next.isEmpty || next == until { break }
            until = next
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
        let rel = (name == "@" || name.isEmpty) ? "@" : name.lowercased()
        let normalizedType = type.uppercased()
        let payload: [String: Any] = [
            "name": rel,
            "type": normalizedType,
            "value": value,
            "ttl": max(ttl, 60),
        ]
        let request = try makeRequest(
            method: "POST",
            path: "/v2/domains/\(DDNSEncoding.pathEscape(zone.name))/records",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let object = DDNSJSON.object(response.body) {
            let nested = DDNSJSON.dictionary(object["record"]) ?? object
            if let record = mapRecord(nested, accountID: account.id, zone: zone.name),
               !record.recordID.isEmpty {
                return record
            }
        }
        if let found = try? await findRecord(account: account, zone: zone, name: rel,
                                             type: normalizedType,
                                             credential: credential, http: http) {
            return found
        }
        return DDNSRecord(accountID: account.id,
                          zone: zone.name,
                          recordID: "",
                          name: rel,
                          type: normalizedType,
                          value: value,
                          ttl: max(ttl, 60),
                          enabled: true,
                          line: nil,
                          updatedAt: nil)
    }

    public func updateRecord(account: DDNSAccount,
                             zone: DDNSZone,
                             record: DDNSRecord,
                             value: String,
                             ttl: Int,
                             credential: DDNSCredential,
                             http: DDNSHTTPClient) async throws -> DDNSRecord {
        let normalizedType = record.type.uppercased()
        let clampedTTL = max(ttl, 60)
        let payload: [String: Any] = [
            "type": normalizedType,
            "value": value,
            "ttl": clampedTTL,
        ]
        let request = try makeRequest(
            method: "PATCH",
            path: "/v1/domains/records/\(DDNSEncoding.pathEscape(record.recordID))",
            credential: credential,
            json: payload)
        let response = try await http.send(request)
        guard response.isSuccess else {
            throw DDNSProviderError.http(status: response.statusCode,
                                         message: ddnsExtraAErrorText(response))
        }
        if let object = DDNSJSON.object(response.body) {
            let nested = DDNSJSON.dictionary(object["record"]) ?? object
            if let updated = mapRecord(nested, accountID: account.id, zone: zone.name) {
                return updated
            }
        }
        var fallback = record
        fallback.value = value
        fallback.ttl = clampedTTL
        return fallback
    }

    // MARK: 内部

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
            throw DDNSProviderError.message(L10n.t("Vercel 请求地址不合法"))
        }
        var headers = [
            "Authorization": "Bearer \(credential.primary)",
            "Accept": "application/json",
        ]
        var body: Data?
        if let json {
            headers["Content-Type"] = "application/json"
            body = DDNSEncoding.jsonBody(json)
        }
        return DDNSHTTPRequest(method: method, url: url, headers: headers, body: body)
    }

    private func findRecord(account: DDNSAccount,
                            zone: DDNSZone,
                            name: String,
                            type: String,
                            credential: DDNSCredential,
                            http: DDNSHTTPClient) async throws -> DDNSRecord? {
        let records = try await listRecords(account: account, zone: zone,
                                            credential: credential, http: http)
        let target = name.lowercased()
        return records.first(where: {
            $0.name.lowercased() == target && $0.type.uppercased() == type.uppercased()
        })
    }

    private func mapRecord(_ item: [String: Any],
                           accountID: UUID,
                           zone: String) -> DDNSRecord? {
        guard let id = DDNSJSON.string(item["id"]),
              let type = DDNSJSON.string(item["type"]), !type.isEmpty else { return nil }
        let rawName = DDNSJSON.string(item["name"]) ?? "@"
        let value = DDNSJSON.string(item["value"]) ?? ""
        let updatedAt = parseVercelDate(item["updatedAt"] ?? item["updated"])
        return DDNSRecord(accountID: accountID,
                          zone: zone,
                          recordID: id,
                          name: ddnsExtraARelativeName(rawName, zone: zone),
                          type: type.uppercased(),
                          value: value,
                          ttl: DDNSJSON.int(item["ttl"]) ?? 60,
                          enabled: true,
                          line: nil,
                          updatedAt: updatedAt)
    }

    /// Vercel 的时间戳有的是毫秒数字，有的是 ISO 字符串。
    private func parseVercelDate(_ value: Any?) -> Date? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            let raw = number.doubleValue
            let seconds = raw > 10_000_000_000 ? raw / 1000 : raw
            return Date(timeIntervalSince1970: seconds)
        }
        if let text = value as? String {
            return parseDDNSISO8601(text)
        }
        return nil
    }
}
