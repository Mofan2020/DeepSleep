//
//  test-ddns-extra-a.swift
//  DeepSleep 回归测试
//
//  六家 DDNS 服务商适配器（Porkbun / GoDaddy v3 / NameSilo / deSEC / dynv6 / Vercel）：
//  注入 mock HTTP，逐条断言请求方法 / URL / 关键 header / body 与响应解析，不联网。
//

import Foundation

// MARK: - mock HTTP

final class MockDDNSHTTPClient: DDNSHTTPClient, @unchecked Sendable {

    private enum Stub {
        case response(DDNSHTTPResponse)
        case failure(String)
    }

    private let lock = NSLock()
    private var stubs: [Stub] = []
    private var recorded: [DDNSHTTPRequest] = []

    func enqueue(json: Any, status: Int = 200) {
        let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        enqueue(response: DDNSHTTPResponse(statusCode: status, body: data))
    }

    func enqueue(text: String, status: Int = 200) {
        enqueue(response: DDNSHTTPResponse(statusCode: status, body: Data(text.utf8)))
    }

    func enqueue(response: DDNSHTTPResponse) {
        lock.lock()
        stubs.append(.response(response))
        lock.unlock()
    }

    func enqueueEmpty(status: Int = 204) {
        enqueue(response: DDNSHTTPResponse(statusCode: status, body: Data()))
    }

    func enqueueFailure(_ message: String) {
        lock.lock()
        stubs.append(.failure(message))
        lock.unlock()
    }

    func send(_ request: DDNSHTTPRequest) async throws -> DDNSHTTPResponse {
        lock.lock()
        recorded.append(request)
        let next: Stub
        if stubs.isEmpty {
            next = .failure("no stub for \(request.method) \(request.url)")
        } else {
            next = stubs.removeFirst()
        }
        lock.unlock()
        switch next {
        case .response(let response):
            return response
        case .failure(let message):
            throw DDNSHTTPClientError.network(message)
        }
    }

    var requests: [DDNSHTTPRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func drain() {
        lock.lock()
        stubs.removeAll()
        recorded.removeAll()
        lock.unlock()
    }
}

func bodyText(_ request: DDNSHTTPRequest?) -> String {
    guard let request, let body = request.body else { return "" }
    return String(decoding: body, as: UTF8.self)
}

func jsonBody(_ request: DDNSHTTPRequest?) -> [String: Any] {
    guard let request, let body = request.body,
          let object = try? JSONSerialization.jsonObject(with: body),
          let dictionary = object as? [String: Any] else { return [:] }
    return dictionary
}

func jsonArrayBody(_ request: DDNSHTTPRequest?) -> [[String: Any]] {
    guard let request, let body = request.body,
          let object = try? JSONSerialization.jsonObject(with: body),
          let array = object as? [[String: Any]] else { return [] }
    return array
}

/// body 里的字符串数组（如 deSEC 的 records）。
func stringArray(_ value: Any?) -> [String] {
    (value as? [Any])?.compactMap { $0 as? String } ?? []
}

func errorStatus(_ error: Error?) -> Int? {
    if case .http(let status, _)? = error as? DDNSProviderError { return status }
    return nil
}

func errorText(_ error: Error?) -> String {
    guard let error else { return "" }
    return (error as? DDNSProviderError)?.errorDescription ?? "\(error)"
}

// MARK: - 测试入口

@main
struct DDNSProvidersExtraATests {

    static func main() async {
        var failures = 0

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
                failures += 1
            }
        }

        func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
            check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
        }

        func catchError(_ block: () async throws -> Void) async -> Error? {
            do {
                try await block()
                return nil
            } catch {
                return error
            }
        }

        let zone = DDNSZone(accountID: UUID(), id: "example.com", name: "example.com")

        // ==================================================== Porkbun
        print("\n== Porkbun ==")
        do {
            let account = DDNSAccount(name: "Porkbun", provider: .porkbun)
            let credential = DDNSCredential(primary: "pb_key_123", secondary: "pb_secret_456")
            let provider = PorkbunDDNSProvider()
            let http = MockDDNSHTTPClient()

            http.enqueue(json: ["status": "SUCCESS",
                                "domains": [["domain": "Example.com"], ["domain": "other.org"]]])
            let zones = try? await provider.listZones(account: account, credential: credential, http: http)
            checkEqual("listZones 返回 2 个域名", 2, zones?.count ?? -1)
            checkEqual("listZones 域名转小写", "example.com", zones?.first?.name ?? "")
            checkEqual("listZones 请求 URL", "https://api.porkbun.com/api/json/v3/domain/listAll",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listZones 用 POST", "POST", http.requests.first?.method ?? "")
            checkEqual("listZones Content-Type", "application/json",
                       http.requests.first?.headers["Content-Type"] ?? "")
            let zoneBody = jsonBody(http.requests.first)
            checkEqual("listZones body 带 apikey", "pb_key_123",
                       (zoneBody["apikey"] as? String) ?? "")
            checkEqual("listZones body 带 secretapikey", "pb_secret_456",
                       (zoneBody["secretapikey"] as? String) ?? "")
            http.drain()

            http.enqueue(json: ["status": "SUCCESS", "records": [
                ["id": "111", "name": "www.example.com", "type": "A",
                 "content": "203.0.113.10", "ttl": "600"],
                ["id": "222", "name": "example.com", "type": "AAAA",
                 "content": "2001:db8::1", "ttl": "300"],
            ]])
            let records = try? await provider.listRecords(account: account, zone: zone,
                                                           credential: credential, http: http)
            checkEqual("listRecords 返回 2 条", 2, records?.count ?? -1)
            checkEqual("listRecords 请求 URL",
                       "https://api.porkbun.com/api/json/v3/dns/retrieve/example.com",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listRecords 子域名相对名", "www", records?.first?.name ?? "")
            checkEqual("listRecords 记录 ID", "111", records?.first?.recordID ?? "")
            checkEqual("listRecords 类型", "A", records?.first?.type ?? "")
            checkEqual("listRecords 值", "203.0.113.10", records?.first?.value ?? "")
            checkEqual("listRecords TTL 取字符串数字", 600, records?.first?.ttl ?? -1)
            checkEqual("listRecords 根域名归一为 @", "@", records?.last?.name ?? "")
            checkEqual("listRecords 填 accountID", account.id, records?.first?.accountID)
            checkEqual("listRecords 填 zone", "example.com", records?.first?.zone ?? "")
            http.drain()

            http.enqueue(json: ["status": "SUCCESS", "id": 98765])
            let created = try? await provider.createRecord(account: account, zone: zone,
                                                           name: "www", type: "A",
                                                           value: "203.0.113.20", ttl: 600,
                                                           credential: credential, http: http)
            checkEqual("createRecord 请求 URL",
                       "https://api.porkbun.com/api/json/v3/dns/create/example.com",
                       http.requests.first?.url.absoluteString ?? "")
            let createBody = jsonBody(http.requests.first)
            checkEqual("createRecord body name", "www", (createBody["name"] as? String) ?? "")
            checkEqual("createRecord body type", "A", (createBody["type"] as? String) ?? "")
            checkEqual("createRecord body content", "203.0.113.20",
                       (createBody["content"] as? String) ?? "")
            checkEqual("createRecord body ttl 为字符串", "600", (createBody["ttl"] as? String) ?? "")
            checkEqual("createRecord body 带 apikey", "pb_key_123", (createBody["apikey"] as? String) ?? "")
            checkEqual("createRecord 返回新记录 ID", "98765", created?.recordID ?? "")
            checkEqual("createRecord 返回记录名", "www", created?.name ?? "")
            checkEqual("createRecord 返回记录值", "203.0.113.20", created?.value ?? "")
            http.drain()

            http.enqueue(json: ["status": "SUCCESS"])
            var existing = DDNSRecord(accountID: account.id, zone: zone.name, recordID: "111",
                                      name: "www", type: "a", value: "203.0.113.10", ttl: 600)
            let updated = try? await provider.updateRecord(account: account, zone: zone,
                                                           record: existing,
                                                           value: "203.0.113.21", ttl: 300,
                                                           credential: credential, http: http)
            checkEqual("updateRecord 请求 URL（子域名）",
                       "https://api.porkbun.com/api/json/v3/dns/editByNameType/example.com/A/www",
                       http.requests.first?.url.absoluteString ?? "")
            let updateBody = jsonBody(http.requests.first)
            checkEqual("updateRecord body content", "203.0.113.21",
                       (updateBody["content"] as? String) ?? "")
            checkEqual("updateRecord body ttl", "300", (updateBody["ttl"] as? String) ?? "")
            checkEqual("updateRecord 返回新值", "203.0.113.21", updated?.value ?? "")
            checkEqual("updateRecord 返回新 TTL", 300, updated?.ttl ?? -1)
            http.drain()

            // 根域名编辑不带子域名段
            http.enqueue(json: ["status": "SUCCESS"])
            existing.name = "@"
            let rootUpdated = try? await provider.updateRecord(account: account, zone: zone,
                                                                record: existing,
                                                                value: "203.0.113.22", ttl: 600,
                                                                credential: credential, http: http)
            checkEqual("updateRecord 根域名 URL 无子段",
                       "https://api.porkbun.com/api/json/v3/dns/editByNameType/example.com/A",
                       http.requests.first?.url.absoluteString ?? "")
            check("updateRecord 根域名返回记录", rootUpdated != nil)
            http.drain()

            http.enqueue(json: ["status": "ERROR", "message": "Invalid API key"], status: 200)
            let pbError = await catchError {
                _ = try await provider.listZones(account: account, credential: credential, http: http)
            }
            checkEqual("Porkbun 业务错误状态码", 200, errorStatus(pbError) ?? -1)
            check("Porkbun 业务错误带服务商文本", errorText(pbError).contains("Invalid API key"), errorText(pbError))
            check("Porkbun 错误不泄漏 Secret", !errorText(pbError).contains("pb_secret_456"), errorText(pbError))
            http.drain()

            http.enqueue(text: "gateway down", status: 502)
            let pbHTTP = await catchError {
                _ = try await provider.listZones(account: account, credential: credential, http: http)
            }
            checkEqual("Porkbun HTTP 错误状态码", 502, errorStatus(pbHTTP) ?? -1)
            check("Porkbun HTTP 错误带原文", errorText(pbHTTP).contains("gateway down"), errorText(pbHTTP))
        }

        // ==================================================== GoDaddy v3
        print("\n== GoDaddy v3 ==")
        do {
            let account = DDNSAccount(name: "GoDaddy", provider: .godaddy)
            let credential = DDNSCredential(primary: "gd_pat_secret_token")
            let provider = GoDaddyDDNSProvider()
            let http = MockDDNSHTTPClient()

            http.enqueue(json: ["items": [["name": "Example.com"], ["name": "example.net"]]])
            let zones = try? await provider.listZones(account: account, credential: credential, http: http)
            checkEqual("listZones 返回 2 个域名", 2, zones?.count ?? -1)
            checkEqual("listZones 请求 URL",
                       "https://api.godaddy.com/v3/domains/zones?page=1&pageSize=100",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listZones 用 Bearer", "Bearer gd_pat_secret_token",
                       http.requests.first?.headers["Authorization"] ?? "")
            checkEqual("listZones 域名小写", "example.com", zones?.first?.name ?? "")
            http.drain()

            http.enqueue(json: ["items": [
                ["recordId": "r1", "name": "www", "type": "A", "data": "203.0.113.30", "ttl": 600],
                ["recordId": "r2", "name": "@", "type": "AAAA", "data": "2001:db8::2", "ttl": 3600],
            ]])
            let records = try? await provider.listRecords(account: account, zone: zone,
                                                           credential: credential, http: http)
            checkEqual("listRecords 返回 2 条", 2, records?.count ?? -1)
            checkEqual("listRecords 请求 URL",
                       "https://api.godaddy.com/v3/domains/zones/example.com/dns-records?page=1&pageSize=100",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listRecords 记录 ID", "r1", records?.first?.recordID ?? "")
            checkEqual("listRecords 相对名", "www", records?.first?.name ?? "")
            checkEqual("listRecords 值", "203.0.113.30", records?.first?.value ?? "")
            checkEqual("listRecords TTL", 600, records?.first?.ttl ?? -1)
            checkEqual("listRecords 根域名 @", "@", records?.last?.name ?? "")
            checkEqual("listRecords 根记录 ID", "r2", records?.last?.recordID ?? "")
            checkEqual("listRecords 填 zone", "example.com", records?.first?.zone ?? "")
            http.drain()

            http.enqueue(json: ["recordId": "new-1", "name": "www", "type": "A",
                                "data": "203.0.113.31", "ttl": 600], status: 201)
            let created = try? await provider.createRecord(account: account, zone: zone,
                                                           name: "www", type: "A",
                                                           value: "203.0.113.31", ttl: 600,
                                                           credential: credential, http: http)
            checkEqual("createRecord 请求 URL",
                       "https://api.godaddy.com/v3/domains/zones/example.com/dns-records",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("createRecord 用 POST", "POST", http.requests.first?.method ?? "")
            let createBody = jsonBody(http.requests.first)
            checkEqual("createRecord body name", "www", (createBody["name"] as? String) ?? "")
            checkEqual("createRecord body type", "A", (createBody["type"] as? String) ?? "")
            checkEqual("createRecord body data", "203.0.113.31", (createBody["data"] as? String) ?? "")
            checkEqual("createRecord body ttl", 600, (createBody["ttl"] as? Int) ?? -1)
            checkEqual("createRecord 返回新记录 ID", "new-1", created?.recordID ?? "")
            checkEqual("createRecord 填 zone", "example.com", created?.zone ?? "")
            http.drain()

            // 创建响应不带 recordId：按 type + name 再查一次拿到真实 ID。
            http.enqueue(json: [:], status: 201)
            http.enqueue(json: ["items": [
                ["recordId": "found-9", "name": "www", "type": "A",
                 "data": "203.0.113.32", "ttl": 600],
            ]])
            let lookedUp = try? await provider.createRecord(account: account, zone: zone,
                                                            name: "www", type: "A",
                                                            value: "203.0.113.32", ttl: 600,
                                                            credential: credential, http: http)
            checkEqual("createRecord 无 recordId 时回查", "found-9", lookedUp?.recordID ?? "")
            checkEqual("回查请求方法", "GET", http.requests.last?.method ?? "")
            check("回查 URL 带 type 与 name 过滤",
                  (http.requests.last?.url.absoluteString ?? "").contains("type=A"),
                  http.requests.last?.url.absoluteString ?? "")
            check("回查 URL 带 name 过滤",
                  (http.requests.last?.url.absoluteString ?? "").contains("name=www"),
                  http.requests.last?.url.absoluteString ?? "")
            http.drain()

            // 更新 = DELETE 旧记录 + POST 新记录
            http.enqueueEmpty(status: 204)
            http.enqueue(json: ["recordId": "new-2", "name": "www", "type": "A",
                                "data": "203.0.113.33", "ttl": 300], status: 201)
            let existing = DDNSRecord(accountID: account.id, zone: zone.name, recordID: "r1",
                                      name: "www", type: "A", value: "203.0.113.30", ttl: 600)
            let updated = try? await provider.updateRecord(account: account, zone: zone,
                                                           record: existing,
                                                           value: "203.0.113.33", ttl: 300,
                                                           credential: credential, http: http)
            checkEqual("updateRecord 先 DELETE", "DELETE", http.requests.first?.method ?? "")
            checkEqual("updateRecord DELETE URL",
                       "https://api.godaddy.com/v3/domains/zones/example.com/dns-records/r1",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("updateRecord 再 POST", "POST", http.requests.last?.method ?? "")
            let updateBody = jsonBody(http.requests.last)
            checkEqual("updateRecord 新 body data", "203.0.113.33",
                       (updateBody["data"] as? String) ?? "")
            checkEqual("updateRecord 新 body ttl", 300, (updateBody["ttl"] as? Int) ?? -1)
            checkEqual("updateRecord 返回新记录 ID", "new-2", updated?.recordID ?? "")
            checkEqual("updateRecord 返回新值", "203.0.113.33", updated?.value ?? "")
            http.drain()

            http.enqueue(json: ["message": "Invalid token"], status: 401)
            let gdError = await catchError {
                _ = try await provider.listRecords(account: account, zone: zone,
                                                   credential: credential, http: http)
            }
            checkEqual("GoDaddy 错误状态码", 401, errorStatus(gdError) ?? -1)
            check("GoDaddy 错误带服务商文本", errorText(gdError).contains("Invalid token"), errorText(gdError))
            check("GoDaddy 错误不泄漏 Token", !errorText(gdError).contains("gd_pat_secret_token"), errorText(gdError))
        }

        // ==================================================== NameSilo
        print("\n== NameSilo ==")
        do {
            let account = DDNSAccount(name: "NameSilo", provider: .namesilo)
            let credential = DDNSCredential(primary: "ns_api_key_789")
            let provider = NameSiloDDNSProvider()
            let http = MockDDNSHTTPClient()

            http.enqueue(text: """
            <?xml version="1.0" encoding="UTF-8"?>
            <namesilo><request><operation>listDomains</operation></request>
            <reply><code>300</code><detail>success</detail>
            <domains><domain>Example.com</domain><domain>example.org</domain></domains>
            </reply></namesilo>
            """)
            let zones = try? await provider.listZones(account: account, credential: credential, http: http)
            checkEqual("listZones 返回 2 个域名", 2, zones?.count ?? -1)
            checkEqual("listZones 域名小写", "example.com", zones?.first?.name ?? "")
            check("listZones 请求 URL 指向 listDomains",
                  (http.requests.first?.url.absoluteString ?? "").hasPrefix("https://www.namesilo.com/api/listDomains?"),
                  http.requests.first?.url.absoluteString ?? "")
            check("listZones 请求带 version=1&type=xml&key",
                  (http.requests.first?.url.absoluteString ?? "").contains("version=1")
                    && (http.requests.first?.url.absoluteString ?? "").contains("type=xml")
                    && (http.requests.first?.url.absoluteString ?? "").contains("key=ns_api_key_789"),
                  http.requests.first?.url.absoluteString ?? "")
            checkEqual("listZones 用 GET", "GET", http.requests.first?.method ?? "")
            http.drain()

            http.enqueue(text: """
            <?xml version="1.0" encoding="UTF-8"?>
            <namesilo><reply><code>300</code><detail>success</detail>
            <resource_record><record_id>abc</record_id><type>A</type><host>www.example.com</host><value>203.0.113.40</value><ttl>3600</ttl><distance>0</distance></resource_record>
            <resource_record><record_id>def</record_id><type>AAAA</type><host>example.com</host><value>2001:db8::3</value><ttl>3600</ttl><distance>0</distance></resource_record>
            </reply></namesilo>
            """)
            let records = try? await provider.listRecords(account: account, zone: zone,
                                                           credential: credential, http: http)
            checkEqual("listRecords 返回 2 条", 2, records?.count ?? -1)
            check("listRecords URL 指向 dnsListRecords",
                  (http.requests.first?.url.absoluteString ?? "").contains("/api/dnsListRecords?")
                    && (http.requests.first?.url.absoluteString ?? "").contains("domain=example.com"),
                  http.requests.first?.url.absoluteString ?? "")
            checkEqual("listRecords 子域名相对名", "www", records?.first?.name ?? "")
            checkEqual("listRecords 记录 ID", "abc", records?.first?.recordID ?? "")
            checkEqual("listRecords 值", "203.0.113.40", records?.first?.value ?? "")
            checkEqual("listRecords TTL", 3600, records?.first?.ttl ?? -1)
            checkEqual("listRecords 根域名归一为 @", "@", records?.last?.name ?? "")
            checkEqual("listRecords 填 zone", "example.com", records?.first?.zone ?? "")
            http.drain()

            http.enqueue(text: """
            <namesilo><reply><code>300</code><detail>success</detail><record_id>newrec</record_id></reply></namesilo>
            """)
            let created = try? await provider.createRecord(account: account, zone: zone,
                                                           name: "www", type: "A",
                                                           value: "203.0.113.41", ttl: 600,
                                                           credential: credential, http: http)
            let createURL = http.requests.first?.url.absoluteString ?? ""
            check("createRecord URL 指向 dnsAddRecord", createURL.contains("/api/dnsAddRecord?"), createURL)
            check("createRecord 带 rrhost=www", createURL.contains("rrhost=www"), createURL)
            check("createRecord 带 rrtype=A", createURL.contains("rrtype=A"), createURL)
            check("createRecord 带 rrvalue", createURL.contains("rrvalue=203.0.113.41"), createURL)
            check("createRecord 带 rrttl=600", createURL.contains("rrttl=600"), createURL)
            check("createRecord 带 domain=example.com", createURL.contains("domain=example.com"), createURL)
            checkEqual("createRecord 返回记录 ID", "newrec", created?.recordID ?? "")
            checkEqual("createRecord 返回记录名", "www", created?.name ?? "")
            http.drain()

            // 根域名 rrhost 传 @（编码成 %40）
            http.enqueue(text: """
            <namesilo><reply><code>300</code><detail>success</detail><record_id>rootrec</record_id></reply></namesilo>
            """)
            let rootCreated = try? await provider.createRecord(account: account, zone: zone,
                                                               name: "@", type: "A",
                                                               value: "203.0.113.42", ttl: 600,
                                                               credential: credential, http: http)
            let rootURL = http.requests.first?.url.absoluteString ?? ""
            check("createRecord 根域名 rrhost=%40", rootURL.contains("rrhost=%40"), rootURL)
            checkEqual("createRecord 根域名记录名 @", "@", rootCreated?.name ?? "")
            http.drain()

            // 创建成功但没回 record_id：回查列表拿 ID
            http.enqueue(text: """
            <namesilo><reply><code>300</code><detail>success</detail></reply></namesilo>
            """)
            http.enqueue(text: """
            <namesilo><reply><code>300</code><detail>success</detail>
            <resource_record><record_id>lookup-1</record_id><type>A</type><host>www.example.com</host><value>203.0.113.43</value><ttl>600</ttl></resource_record>
            </reply></namesilo>
            """)
            let lookedUp = try? await provider.createRecord(account: account, zone: zone,
                                                            name: "www", type: "A",
                                                            value: "203.0.113.43", ttl: 600,
                                                            credential: credential, http: http)
            checkEqual("createRecord 无 record_id 时回查", "lookup-1", lookedUp?.recordID ?? "")
            check("回查走 dnsListRecords",
                  (http.requests.last?.url.absoluteString ?? "").contains("/api/dnsListRecords?"),
                  http.requests.last?.url.absoluteString ?? "")
            http.drain()

            http.enqueue(text: """
            <namesilo><reply><code>300</code><detail>success</detail></reply></namesilo>
            """)
            let existing = DDNSRecord(accountID: account.id, zone: zone.name, recordID: "abc",
                                      name: "www", type: "A", value: "203.0.113.40", ttl: 3600)
            let updated = try? await provider.updateRecord(account: account, zone: zone,
                                                           record: existing,
                                                           value: "203.0.113.44", ttl: 300,
                                                           credential: credential, http: http)
            let updateURL = http.requests.first?.url.absoluteString ?? ""
            check("updateRecord URL 指向 dnsUpdateRecord", updateURL.contains("/api/dnsUpdateRecord?"), updateURL)
            check("updateRecord 带 rrid=abc", updateURL.contains("rrid=abc"), updateURL)
            check("updateRecord 带 rrhost=www", updateURL.contains("rrhost=www"), updateURL)
            check("updateRecord 带 rrvalue", updateURL.contains("rrvalue=203.0.113.44"), updateURL)
            check("updateRecord 带 rrttl=300", updateURL.contains("rrttl=300"), updateURL)
            checkEqual("updateRecord 返回新值", "203.0.113.44", updated?.value ?? "")
            checkEqual("updateRecord 返回新 TTL", 300, updated?.ttl ?? -1)
            checkEqual("updateRecord 保留记录 ID", "abc", updated?.recordID ?? "")
            http.drain()

            http.enqueue(text: """
            <namesilo><reply><code>110</code><detail>Invalid API Key</detail></reply></namesilo>
            """)
            let nsError = await catchError {
                _ = try await provider.listRecords(account: account, zone: zone,
                                                   credential: credential, http: http)
            }
            checkEqual("NameSilo code!=300 抛错状态码", 200, errorStatus(nsError) ?? -1)
            check("NameSilo 错误带 detail", errorText(nsError).contains("Invalid API Key"), errorText(nsError))
            check("NameSilo 错误不泄漏 Key", !errorText(nsError).contains("ns_api_key_789"), errorText(nsError))
        }

        // ==================================================== deSEC
        print("\n== deSEC ==")
        do {
            let account = DDNSAccount(name: "deSEC", provider: .desec)
            let credential = DDNSCredential(primary: "desec_token_xyz")
            let provider = DeSECDDNSProvider()
            let http = MockDDNSHTTPClient()

            http.enqueue(json: [["name": "example.com"], ["name": "Example.org"]])
            let zones = try? await provider.listZones(account: account, credential: credential, http: http)
            checkEqual("listZones 返回 2 个域名", 2, zones?.count ?? -1)
            checkEqual("listZones 请求 URL", "https://desec.io/api/v1/domains/",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listZones 用 Token 认证", "Token desec_token_xyz",
                       http.requests.first?.headers["Authorization"] ?? "")
            checkEqual("listZones 域名小写", "example.com", zones?.first?.name ?? "")
            http.drain()

            http.enqueue(json: [
                ["subname": "www", "type": "A", "ttl": 3600,
                 "records": ["203.0.113.50", "203.0.113.51"],
                 "created": "2024-01-01T00:00:00Z", "updated": "2024-02-01T00:00:00Z"],
                ["subname": "", "type": "AAAA", "ttl": 3600, "records": ["2001:db8::4"]],
            ])
            let records = try? await provider.listRecords(account: account, zone: zone,
                                                           credential: credential, http: http)
            checkEqual("listRecords 展开 rrset 为 3 条", 3, records?.count ?? -1)
            checkEqual("listRecords 请求 URL",
                       "https://desec.io/api/v1/domains/example.com/rrsets/",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listRecords 第一条相对名", "www", records?.first?.name ?? "")
            checkEqual("listRecords 多值第一条 ID", "www|A#0", records?.first?.recordID ?? "")
            checkEqual("listRecords 多值第二条 ID", "www|A#1", records?[1].recordID ?? "")
            checkEqual("listRecords 多值第二条值", "203.0.113.51", records?[1].value ?? "")
            checkEqual("listRecords 根域名 @", "@", records?.last?.name ?? "")
            checkEqual("listRecords 根记录 ID", "@|AAAA#0", records?.last?.recordID ?? "")
            checkEqual("listRecords 根记录类型", "AAAA", records?.last?.type ?? "")
            checkEqual("listRecords 值", "2001:db8::4", records?.last?.value ?? "")
            check("listRecords 解析 updated 时间", records?.first?.updatedAt != nil)
            http.drain()

            // TTL 下限 3600：传 600 会被钳到 3600
            http.enqueue(json: ["subname": "home", "type": "A", "ttl": 3600,
                                "records": ["203.0.113.52"]])
            let created = try? await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A",
                                                           value: "203.0.113.52", ttl: 600,
                                                           credential: credential, http: http)
            checkEqual("createRecord 请求 URL",
                       "https://desec.io/api/v1/domains/example.com/rrsets/",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("createRecord 用 POST", "POST", http.requests.first?.method ?? "")
            checkEqual("createRecord 用 Token 认证", "Token desec_token_xyz",
                       http.requests.first?.headers["Authorization"] ?? "")
            let createBody = jsonBody(http.requests.first)
            checkEqual("createRecord body subname", "home", (createBody["subname"] as? String) ?? "")
            checkEqual("createRecord body type", "A", (createBody["type"] as? String) ?? "")
            checkEqual("createRecord TTL 钳到 3600", 3600, (createBody["ttl"] as? Int) ?? -1)
            checkEqual("createRecord body records", ["203.0.113.52"],
                       stringArray(createBody["records"]))
            checkEqual("createRecord 返回记录名", "home", created?.name ?? "")
            checkEqual("createRecord 返回记录 ID", "home|A#0", created?.recordID ?? "")
            checkEqual("createRecord 返回值", "203.0.113.52", created?.value ?? "")
            checkEqual("createRecord 返回 TTL", 3600, created?.ttl ?? -1)
            http.drain()

            // 根域名 subname 用空字符串；TTL 上限 86400
            http.enqueue(json: ["subname": "", "type": "AAAA", "ttl": 86400,
                                "records": ["2001:db8::5"]])
            let rootCreated = try? await provider.createRecord(account: account, zone: zone,
                                                               name: "@", type: "AAAA",
                                                               value: "2001:db8::5", ttl: 100000,
                                                               credential: credential, http: http)
            let rootBody = jsonBody(http.requests.first)
            checkEqual("createRecord 根域名 subname 为空", "", (rootBody["subname"] as? String) ?? "")
            checkEqual("createRecord TTL 钳到 86400", 86400, (rootBody["ttl"] as? Int) ?? -1)
            checkEqual("createRecord 根域名返回 @", "@", rootCreated?.name ?? "")
            checkEqual("createRecord 根记录 ID", "@|AAAA#0", rootCreated?.recordID ?? "")
            http.drain()

            http.enqueue(json: [[
                "subname": "www", "type": "A", "ttl": 7200,
                "records": ["203.0.113.53"],
            ]])
            let existing = DDNSRecord(accountID: account.id, zone: zone.name,
                                      recordID: "www|A#0", name: "www", type: "A",
                                      value: "203.0.113.50", ttl: 3600)
            let updated = try? await provider.updateRecord(account: account, zone: zone,
                                                           record: existing,
                                                           value: "203.0.113.53", ttl: 7200,
                                                           credential: credential, http: http)
            checkEqual("updateRecord 请求 URL",
                       "https://desec.io/api/v1/domains/example.com/rrsets/",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("updateRecord 用 PATCH", "PATCH", http.requests.first?.method ?? "")
            let patchArray = jsonArrayBody(http.requests.first)
            checkEqual("updateRecord 发送单个 rrset 数组", 1, patchArray.count)
            let patchItem = patchArray.first ?? [:]
            checkEqual("updateRecord body subname", "www", (patchItem["subname"] as? String) ?? "")
            checkEqual("updateRecord body type", "A", (patchItem["type"] as? String) ?? "")
            checkEqual("updateRecord body ttl", 7200, (patchItem["ttl"] as? Int) ?? -1)
            checkEqual("updateRecord body records", ["203.0.113.53"],
                       stringArray(patchItem["records"]))
            checkEqual("updateRecord 返回新值", "203.0.113.53", updated?.value ?? "")
            checkEqual("updateRecord 返回新 TTL", 7200, updated?.ttl ?? -1)
            http.drain()

            http.enqueue(json: ["detail": "Not found."], status: 404)
            let desecError = await catchError {
                _ = try await provider.listZones(account: account, credential: credential, http: http)
            }
            checkEqual("deSEC 错误状态码", 404, errorStatus(desecError) ?? -1)
            check("deSEC 错误带 detail", errorText(desecError).contains("Not found."), errorText(desecError))
            check("deSEC 错误不泄漏 Token", !errorText(desecError).contains("desec_token_xyz"), errorText(desecError))
        }

        // ==================================================== dynv6
        print("\n== dynv6 ==")
        do {
            let account = DDNSAccount(name: "dynv6", provider: .dynv6)
            let credential = DDNSCredential(primary: "dynv6_http_token")
            let provider = Dynv6DDNSProvider()
            let http = MockDDNSHTTPClient()
            let zone123 = DDNSZone(accountID: account.id, id: "123", name: "example.dynv6.net")

            http.enqueue(json: [
                ["id": 123, "name": "Example.dynv6.net"],
                ["id": 456, "name": "other.dynv6.net"],
            ])
            let zones = try? await provider.listZones(account: account, credential: credential, http: http)
            checkEqual("listZones 返回 2 个 zone", 2, zones?.count ?? -1)
            checkEqual("listZones 请求 URL", "https://dynv6.com/api/v2/zones",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listZones 用 Bearer", "Bearer dynv6_http_token",
                       http.requests.first?.headers["Authorization"] ?? "")
            checkEqual("listZones zone id 转字符串", "123", zones?.first?.id ?? "")
            checkEqual("listZones 域名小写", "example.dynv6.net", zones?.first?.name ?? "")
            http.drain()

            http.enqueue(json: [
                ["id": 11, "zoneID": 123, "name": "www", "type": "A", "data": "203.0.113.60"],
            ])
            http.enqueue(json: ["id": 123, "name": "example.dynv6.net",
                                "ipv4address": "203.0.113.61", "ipv6prefix": "2001:db8::/64"])
            let records = try? await provider.listRecords(account: account, zone: zone123,
                                                           credential: credential, http: http)
            checkEqual("listRecords 2 条（含根域名）", 3, records?.count ?? -1)
            checkEqual("listRecords 请求 URL", "https://dynv6.com/api/v2/zones/123/records",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listRecords 子记录名", "www", records?.first?.name ?? "")
            checkEqual("listRecords 子记录 ID", "11", records?.first?.recordID ?? "")
            checkEqual("listRecords 子记录值", "203.0.113.60", records?.first?.value ?? "")
            let apex4 = records?.first(where: { $0.recordID == "zone:ipv4" })
            let apex6 = records?.first(where: { $0.recordID == "zone:ipv6" })
            checkEqual("listRecords 根 A 记录值", "203.0.113.61", apex4?.value ?? "")
            checkEqual("listRecords 根 A 记录名", "@", apex4?.name ?? "")
            checkEqual("listRecords 根 AAAA 记录值", "2001:db8::/64", apex6?.value ?? "")
            checkEqual("listRecords 根记录类型", "AAAA", apex6?.type ?? "")
            http.drain()

            http.enqueue(json: ["id": 22, "zoneID": 123, "name": "home", "type": "A",
                                "data": "203.0.113.62"])
            let created = try? await provider.createRecord(account: account, zone: zone123,
                                                           name: "home", type: "A",
                                                           value: "203.0.113.62", ttl: 600,
                                                           credential: credential, http: http)
            checkEqual("createRecord 请求 URL", "https://dynv6.com/api/v2/zones/123/records",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("createRecord 用 POST", "POST", http.requests.first?.method ?? "")
            let createBody = jsonBody(http.requests.first)
            checkEqual("createRecord body name", "home", (createBody["name"] as? String) ?? "")
            checkEqual("createRecord body type", "A", (createBody["type"] as? String) ?? "")
            checkEqual("createRecord body data", "203.0.113.62", (createBody["data"] as? String) ?? "")
            checkEqual("createRecord 返回记录 ID", "22", created?.recordID ?? "")
            checkEqual("createRecord 返回记录名", "home", created?.name ?? "")
            http.drain()

            // 根域名 A 记录走 zone 的 ipv4address 字段
            http.enqueue(json: ["id": 123, "name": "example.dynv6.net",
                                "ipv4address": "203.0.113.63"])
            let rootCreated = try? await provider.createRecord(account: account, zone: zone123,
                                                               name: "@", type: "A",
                                                               value: "203.0.113.63", ttl: 600,
                                                               credential: credential, http: http)
            checkEqual("createRecord 根 A 用 PATCH zone", "PATCH",
                       http.requests.first?.method ?? "")
            checkEqual("createRecord 根 A 请求 URL", "https://dynv6.com/api/v2/zones/123",
                       http.requests.first?.url.absoluteString ?? "")
            let rootBody = jsonBody(http.requests.first)
            checkEqual("createRecord 根 A body ipv4address", "203.0.113.63",
                       (rootBody["ipv4address"] as? String) ?? "")
            checkEqual("createRecord 根 A 记录 ID", "zone:ipv4", rootCreated?.recordID ?? "")
            checkEqual("createRecord 根 A 记录名", "@", rootCreated?.name ?? "")
            checkEqual("createRecord 根 A 返回值", "203.0.113.63", rootCreated?.value ?? "")
            http.drain()

            http.enqueue(json: ["id": 11, "zoneID": 123, "name": "www", "type": "A",
                                "data": "203.0.113.64"])
            let existing = DDNSRecord(accountID: account.id, zone: zone123.name, recordID: "11",
                                      name: "www", type: "A", value: "203.0.113.60", ttl: 600)
            let updated = try? await provider.updateRecord(account: account, zone: zone123,
                                                           record: existing,
                                                           value: "203.0.113.64", ttl: 600,
                                                           credential: credential, http: http)
            checkEqual("updateRecord 用 PATCH", "PATCH", http.requests.first?.method ?? "")
            checkEqual("updateRecord 子记录 URL",
                       "https://dynv6.com/api/v2/zones/123/records/11",
                       http.requests.first?.url.absoluteString ?? "")
            let updateBody = jsonBody(http.requests.first)
            checkEqual("updateRecord body data", "203.0.113.64",
                       (updateBody["data"] as? String) ?? "")
            checkEqual("updateRecord 返回新值", "203.0.113.64", updated?.value ?? "")
            http.drain()

            // 根域名记录更新：再次 PATCH zone 的 ipv6prefix
            http.enqueue(json: ["id": 123, "ipv6prefix": "2001:db8::65"])
            let apexRecord = DDNSRecord(accountID: account.id, zone: zone123.name,
                                        recordID: "zone:ipv6", name: "@", type: "AAAA",
                                        value: "2001:db8::/64", ttl: 600)
            let apexUpdated = try? await provider.updateRecord(account: account, zone: zone123,
                                                               record: apexRecord,
                                                               value: "2001:db8::65", ttl: 600,
                                                               credential: credential, http: http)
            checkEqual("updateRecord 根 AAAA 请求 URL", "https://dynv6.com/api/v2/zones/123",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("updateRecord 根 AAAA 用 PATCH", "PATCH", http.requests.first?.method ?? "")
            let apexBody = jsonBody(http.requests.first)
            checkEqual("updateRecord 根 AAAA body ipv6prefix", "2001:db8::65",
                       (apexBody["ipv6prefix"] as? String) ?? "")
            checkEqual("updateRecord 根 AAAA 返回新值", "2001:db8::65", apexUpdated?.value ?? "")
            checkEqual("updateRecord 根 AAAA 保留记录 ID", "zone:ipv6", apexUpdated?.recordID ?? "")
            http.drain()

            http.enqueue(text: "Unauthorized", status: 401)
            let dynError = await catchError {
                _ = try await provider.listZones(account: account, credential: credential, http: http)
            }
            checkEqual("dynv6 错误状态码", 401, errorStatus(dynError) ?? -1)
            check("dynv6 错误不泄漏 Token", !errorText(dynError).contains("dynv6_http_token"), errorText(dynError))
        }

        // ==================================================== Vercel
        print("\n== Vercel ==")
        do {
            let account = DDNSAccount(name: "Vercel", provider: .vercel)
            let credential = DDNSCredential(primary: "vercel_access_token")
            let provider = VercelDDNSProvider()
            let http = MockDDNSHTTPClient()

            http.enqueue(json: [
                "domains": [
                    ["name": "www.example.com", "apexName": "example.com"],
                    ["name": "example.com", "apexName": "example.com"],
                ],
                "pagination": ["count": 2],
            ])
            let zones = try? await provider.listZones(account: account, credential: credential, http: http)
            checkEqual("listZones 按 apexName 去重为 1", 1, zones?.count ?? -1)
            checkEqual("listZones 请求 URL", "https://api.vercel.com/v5/domains?limit=100",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listZones 用 Bearer", "Bearer vercel_access_token",
                       http.requests.first?.headers["Authorization"] ?? "")
            checkEqual("listZones zone 名取 apexName", "example.com", zones?.first?.name ?? "")
            http.drain()

            http.enqueue(json: ["records": [
                ["id": "rec_1", "name": "www", "type": "A", "value": "203.0.113.70",
                 "ttl": 60, "updatedAt": 1_700_000_000_000],
                ["id": "rec_2", "name": "", "type": "AAAA", "value": "2001:db8::6", "ttl": 60],
            ]])
            let records = try? await provider.listRecords(account: account, zone: zone,
                                                           credential: credential, http: http)
            checkEqual("listRecords 返回 2 条", 2, records?.count ?? -1)
            checkEqual("listRecords 请求 URL",
                       "https://api.vercel.com/v4/domains/example.com/records?limit=100",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("listRecords 记录 ID", "rec_1", records?.first?.recordID ?? "")
            checkEqual("listRecords 相对名", "www", records?.first?.name ?? "")
            checkEqual("listRecords 值", "203.0.113.70", records?.first?.value ?? "")
            checkEqual("listRecords TTL", 60, records?.first?.ttl ?? -1)
            checkEqual("listRecords 毫秒时间戳转 Date", Date(timeIntervalSince1970: 1_700_000_000),
                       records?.first?.updatedAt ?? Date(timeIntervalSince1970: 0))
            checkEqual("listRecords 空名字归一为 @", "@", records?.last?.name ?? "")
            checkEqual("listRecords 填 zone", "example.com", records?.first?.zone ?? "")
            http.drain()

            http.enqueue(json: ["id": "rec_new", "name": "home", "type": "A",
                                "value": "203.0.113.71", "ttl": 60], status: 200)
            let created = try? await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A",
                                                           value: "203.0.113.71", ttl: 30,
                                                           credential: credential, http: http)
            checkEqual("createRecord 请求 URL",
                       "https://api.vercel.com/v2/domains/example.com/records",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("createRecord 用 POST", "POST", http.requests.first?.method ?? "")
            let createBody = jsonBody(http.requests.first)
            checkEqual("createRecord body name", "home", (createBody["name"] as? String) ?? "")
            checkEqual("createRecord body type", "A", (createBody["type"] as? String) ?? "")
            checkEqual("createRecord body value", "203.0.113.71",
                       (createBody["value"] as? String) ?? "")
            checkEqual("createRecord TTL 下限 60", 60, (createBody["ttl"] as? Int) ?? -1)
            checkEqual("createRecord 返回记录 ID", "rec_new", created?.recordID ?? "")
            checkEqual("createRecord 返回记录名", "home", created?.name ?? "")
            http.drain()

            http.enqueue(json: ["id": "rec_root", "name": "@", "type": "AAAA",
                                "value": "2001:db8::7", "ttl": 120], status: 200)
            let rootCreated = try? await provider.createRecord(account: account, zone: zone,
                                                               name: "@", type: "AAAA",
                                                               value: "2001:db8::7", ttl: 120,
                                                               credential: credential, http: http)
            checkEqual("createRecord 根域名 body name=@", "@",
                       (jsonBody(http.requests.first)["name"] as? String) ?? "")
            checkEqual("createRecord 根域名返回 @", "@", rootCreated?.name ?? "")
            http.drain()

            http.enqueue(json: ["id": "rec_1", "name": "www", "type": "A",
                                "value": "203.0.113.72", "ttl": 120], status: 200)
            let existing = DDNSRecord(accountID: account.id, zone: zone.name, recordID: "rec_1",
                                      name: "www", type: "A", value: "203.0.113.70", ttl: 60)
            let updated = try? await provider.updateRecord(account: account, zone: zone,
                                                           record: existing,
                                                           value: "203.0.113.72", ttl: 120,
                                                           credential: credential, http: http)
            checkEqual("updateRecord 请求 URL",
                       "https://api.vercel.com/v1/domains/records/rec_1",
                       http.requests.first?.url.absoluteString ?? "")
            checkEqual("updateRecord 用 PATCH", "PATCH", http.requests.first?.method ?? "")
            let updateBody = jsonBody(http.requests.first)
            checkEqual("updateRecord body type", "A", (updateBody["type"] as? String) ?? "")
            checkEqual("updateRecord body value", "203.0.113.72",
                       (updateBody["value"] as? String) ?? "")
            checkEqual("updateRecord body ttl", 120, (updateBody["ttl"] as? Int) ?? -1)
            checkEqual("updateRecord 返回新值", "203.0.113.72", updated?.value ?? "")
            checkEqual("updateRecord 返回新 TTL", 120, updated?.ttl ?? -1)
            http.drain()

            http.enqueue(json: ["error": ["code": "forbidden", "message": "Not authorized"]],
                         status: 403)
            let vercelError = await catchError {
                _ = try await provider.listZones(account: account, credential: credential, http: http)
            }
            checkEqual("Vercel 错误状态码", 403, errorStatus(vercelError) ?? -1)
            check("Vercel 错误带服务商文本", errorText(vercelError).contains("Not authorized"),
                  errorText(vercelError))
            check("Vercel 错误不泄漏 Token", !errorText(vercelError).contains("vercel_access_token"),
                  errorText(vercelError))
        }

        // ==================================================== 接口一致性
        print("\n== 接口一致性 ==")
        let providers: [any DDNSProviderAPI] = [
            PorkbunDDNSProvider(), GoDaddyDDNSProvider(), NameSiloDDNSProvider(),
            DeSECDDNSProvider(), Dynv6DDNSProvider(), VercelDDNSProvider(),
        ]
        checkEqual("六个适配器都 conform DDNSProviderAPI", 6, providers.count)
        check("六个适配器类型各不相同", Set(providers.map { String(describing: type(of: $0)) }).count == 6)

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
