//
//  test-ddns-extra-b.swift
//  DeepSleep 回归测试
//
//  ClouDNS / NS1 Connect / Gcore / Spaceship / 腾讯云 DNSPod 五家适配器：
//  用 mock HTTP 断言请求方法、URL、关键请求头、请求体与响应解析。
//  不联网、不用真实凭据。
//
//  编译：
//    swiftc -parse-as-library Shared/L10n.swift \
//      DeepSleep/Core/DDNSHTTP.swift DeepSleep/Core/DDNSModels.swift \
//      DeepSleep/Core/DDNSProviders.swift DeepSleep/Core/DDNSProvidersExtraB.swift \
//      scripts/test-ddns-extra-b.swift -o /tmp/t_ddns_b
//

import Foundation

// MARK: - mock HTTP

final class MockExtraBHTTPClient: DDNSHTTPClient, @unchecked Sendable {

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

    func enqueue(status: Int) {
        enqueue(response: DDNSHTTPResponse(statusCode: status, body: Data()))
    }

    func enqueue(response: DDNSHTTPResponse) {
        lock.lock()
        stubs.append(.response(response))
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

    var lastRequest: DDNSHTTPRequest? { requests.last }

    func drain() {
        lock.lock()
        stubs.removeAll()
        recorded.removeAll()
        lock.unlock()
    }
}

// MARK: - 取值工具

func bodyText(_ request: DDNSHTTPRequest?) -> String {
    guard let request, let body = request.body else { return "" }
    return String(decoding: body, as: UTF8.self)
}

func formFields(_ request: DDNSHTTPRequest?) -> [String: String] {
    var result: [String: String] = [:]
    for pair in bodyText(request).split(separator: "&", omittingEmptySubsequences: true) {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first else { continue }
        let key = String(first).removingPercentEncoding ?? String(first)
        let rawValue = parts.count > 1 ? String(parts[1]) : ""
        let value = rawValue.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            ?? rawValue
        result[key] = value
    }
    return result
}

func jsonObject(_ request: DDNSHTTPRequest?) -> [String: Any] {
    guard let request, let body = request.body,
          let object = try? JSONSerialization.jsonObject(with: body),
          let dictionary = object as? [String: Any] else { return [:] }
    return dictionary
}

func jsonArray(_ request: DDNSHTTPRequest?) -> [[String: Any]] {
    guard let request, let body = request.body,
          let object = try? JSONSerialization.jsonObject(with: body),
          let array = object as? [[String: Any]] else { return [] }
    return array
}

func queryFields(_ url: URL) -> [String: String] {
    var result: [String: String] = [:]
    guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return result }
    for item in components.queryItems ?? [] {
        result[item.name] = item.value ?? ""
    }
    return result
}

/// HTTP 头按大小写不敏感取。
func header(_ request: DDNSHTTPRequest?, _ name: String) -> String {
    guard let request else { return "" }
    for (key, value) in request.headers where key.lowercased() == name.lowercased() {
        return value
    }
    return ""
}

// MARK: - 测试入口

@main
struct DDNSExtraBTests {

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

        func isHTTPError(_ error: Error?) -> DDNSProviderError? {
            if case .http(let status, let message)? = error as? DDNSProviderError {
                _ = status
                _ = message
                return error as? DDNSProviderError
            }
            return nil
        }

        let account = DDNSAccount(name: "主账户", provider: .cloudns)
        let zone = DDNSZone(accountID: account.id, id: "1", name: "example.com")

        // ====================================================== ClouDNS
        print("== ClouDNS ==")

        do {
            let http = MockExtraBHTTPClient()
            let provider = ClouDNSDDNSProvider()
            let cred = DDNSCredential(primary: "cloudns-id", secondary: "cloudns-secret")

            http.enqueue(json: [
                "1": ["name": "Example.COM", "type": "master"],
                "2": ["name": "two.org", "type": "master"],
            ])
            let zones = try await provider.listZones(account: account, credential: cred, http: http)
            checkEqual("ClouDNS 区域数量", 2, zones.count)
            checkEqual("ClouDNS 区域名小写", "example.com", zones.first?.name ?? "")
            checkEqual("ClouDNS 区域 ID 取键", "1", zones.first?.id ?? "")
            let req = http.lastRequest
            checkEqual("ClouDNS list-zones 方法", "POST", req?.method ?? "")
            checkEqual("ClouDNS list-zones 地址", "https://api.cloudns.net/dns/list-zones.json",
                       req?.url.absoluteString ?? "")
            let fields = formFields(req)
            checkEqual("ClouDNS 表单带 auth-id", "cloudns-id", fields["auth-id"] ?? "")
            checkEqual("ClouDNS 表单带 auth-password", "cloudns-secret", fields["auth-password"] ?? "")

            http.drain()
            http.enqueue(json: [
                "101": ["id": "101", "type": "A", "host": "www", "record": "1.2.3.4", "ttl": "3600"],
                "102": ["id": "102", "type": "TXT", "host": "", "record": "v=spf1", "ttl": "3600"],
            ])
            let records = try await provider.listRecords(account: account, zone: zone,
                                                          credential: cred, http: http)
            checkEqual("ClouDNS 记录数量", 2, records.count)
            checkEqual("ClouDNS 子域名相对名", "www", records.first?.name ?? "")
            checkEqual("ClouDNS 根记录为 @", "@", records.last?.name ?? "")
            checkEqual("ClouDNS 记录值", "1.2.3.4", records.first?.value ?? "")
            checkEqual("ClouDNS 记录 TTL", 3600, records.first?.ttl ?? 0)
            checkEqual("ClouDNS 记录 ID", "101", records.first?.recordID ?? "")
            let listReq = http.lastRequest
            checkEqual("ClouDNS records 地址", "https://api.cloudns.net/dns/records.json",
                       listReq?.url.absoluteString ?? "")
            checkEqual("ClouDNS records domain-name", "example.com",
                       formFields(listReq)["domain-name"] ?? "")

            http.drain()
            http.enqueue(json: ["status": "Success", "data": ["id": "555"]])
            let created = try await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A", value: "5.6.7.8",
                                                           ttl: 600, credential: cred, http: http)
            checkEqual("ClouDNS 创建记录 ID", "555", created.recordID)
            checkEqual("ClouDNS 创建记录值", "5.6.7.8", created.value)
            let createReq = http.lastRequest
            checkEqual("ClouDNS add-record 地址", "https://api.cloudns.net/dns/add-record.json",
                       createReq?.url.absoluteString ?? "")
            let createFields = formFields(createReq)
            checkEqual("ClouDNS add-record host", "home", createFields["host"] ?? "")
            checkEqual("ClouDNS add-record type", "A", createFields["type"] ?? "")
            checkEqual("ClouDNS add-record record", "5.6.7.8", createFields["record"] ?? "")
            checkEqual("ClouDNS add-record ttl", "600", createFields["ttl"] ?? "")
            checkEqual("ClouDNS add-record domain", "example.com",
                       createFields["domain-name"] ?? "")

            http.drain()
            http.enqueue(json: ["status": "Success"])
            let updated = try await provider.updateRecord(account: account, zone: zone,
                                                           record: created, value: "9.9.9.9",
                                                           ttl: 120, credential: cred, http: http)
            checkEqual("ClouDNS 更新后值", "9.9.9.9", updated.value)
            checkEqual("ClouDNS 更新后 TTL", 120, updated.ttl)
            let modifyReq = http.lastRequest
            checkEqual("ClouDNS modify-record 地址", "https://api.cloudns.net/dns/modify-record.json",
                       modifyReq?.url.absoluteString ?? "")
            let modifyFields = formFields(modifyReq)
            checkEqual("ClouDNS modify-record record-id", "555", modifyFields["record-id"] ?? "")
            checkEqual("ClouDNS modify-record record", "9.9.9.9", modifyFields["record"] ?? "")
            checkEqual("ClouDNS modify-record ttl", "120", modifyFields["ttl"] ?? "")

            http.drain()
            http.enqueue(json: ["status": "Failed", "statusDescription": "Invalid auth-id"])
            let err = await catchError {
                _ = try await provider.listZones(account: account, credential: cred, http: http)
            }
            let errText = err?.localizedDescription ?? ""
            check("ClouDNS 业务失败抛错", err is DDNSProviderError, errText)
            check("ClouDNS 错误带服务商说明", errText.contains("Invalid auth-id"), errText)
            check("ClouDNS 错误不含凭据", !errText.contains("cloudns-secret") && !errText.contains("cloudns-id"),
                  errText)
        } catch {
            check("ClouDNS 用例异常", false, "\(error)")
        }

        // ====================================================== NS1 Connect
        print("\n== NS1 Connect ==")

        do {
            let http = MockExtraBHTTPClient()
            let provider = NS1DDNSProvider()
            let cred = DDNSCredential(primary: "ns1-api-key")

            http.enqueue(json: [
                ["name": "Example.com", "id": "zone-1"],
                ["zone": "two.org"],
            ])
            let zones = try await provider.listZones(account: account, credential: cred, http: http)
            checkEqual("NS1 区域数量", 2, zones.count)
            checkEqual("NS1 区域名小写", "example.com", zones.first?.name ?? "")
            checkEqual("NS1 区域 ID", "zone-1", zones.first?.id ?? "")
            checkEqual("NS1 缺 id 时用域名", "two.org", zones.last?.id ?? "")
            let zonesReq = http.lastRequest
            checkEqual("NS1 zones 方法", "GET", zonesReq?.method ?? "")
            checkEqual("NS1 zones 地址", "https://api.nsone.net/v1/zones",
                       zonesReq?.url.absoluteString ?? "")
            checkEqual("NS1 鉴权头", "ns1-api-key", header(zonesReq, "X-NSONE-Key"))

            http.drain()
            http.enqueue(json: [
                "zone": "example.com",
                "records": [
                    [
                        "domain": "www.example.com", "type": "A", "ttl": 300,
                        "answers": [["answer": ["1.2.3.4"]]],
                        "updated_at": 1_700_000_000,
                    ],
                    [
                        "domain": "example.com", "type": "TXT", "ttl": 3600,
                        "answers": [["answer": ["a", "b"]]],
                    ],
                ],
            ])
            let records = try await provider.listRecords(account: account, zone: zone,
                                                          credential: cred, http: http)
            checkEqual("NS1 记录数量", 2, records.count)
            checkEqual("NS1 子域名相对名", "www", records.first?.name ?? "")
            checkEqual("NS1 记录复合 ID", "example.com/www.example.com/A",
                       records.first?.recordID ?? "")
            checkEqual("NS1 记录值", "1.2.3.4", records.first?.value ?? "")
            checkEqual("NS1 多条 answer 合并", "a,b", records.last?.value ?? "")
            checkEqual("NS1 根记录为 @", "@", records.last?.name ?? "")
            checkEqual("NS1 根记录复合 ID", "example.com/example.com/TXT",
                       records.last?.recordID ?? "")
            check("NS1 解析 updated_at",
                  records.first?.updatedAt == Date(timeIntervalSince1970: 1_700_000_000))
            let listReq = http.lastRequest
            checkEqual("NS1 records 地址", "https://api.nsone.net/v1/zones/example.com",
                       listReq?.url.absoluteString ?? "")
            checkEqual("NS1 records 鉴权头", "ns1-api-key", header(listReq, "X-NSONE-Key"))

            http.drain()
            http.enqueue(json: [
                "domain": "home.example.com", "type": "A", "ttl": 120,
                "answers": [["answer": ["5.6.7.8"]]], "zone": "example.com",
            ])
            let created = try await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A", value: "5.6.7.8",
                                                           ttl: 120, credential: cred, http: http)
            checkEqual("NS1 创建后记录 ID", "example.com/home.example.com/A", created.recordID)
            checkEqual("NS1 创建后相对名", "home", created.name)
            let createReq = http.lastRequest
            checkEqual("NS1 create 方法", "PUT", createReq?.method ?? "")
            checkEqual("NS1 create 地址",
                       "https://api.nsone.net/v1/zones/example.com/home.example.com/A",
                       createReq?.url.absoluteString ?? "")
            let createBody = jsonObject(createReq)
            checkEqual("NS1 create body domain", "home.example.com", createBody["domain"] as? String ?? "")
            checkEqual("NS1 create body zone", "example.com", createBody["zone"] as? String ?? "")
            checkEqual("NS1 create body type", "A", createBody["type"] as? String ?? "")
            checkEqual("NS1 create body ttl", 120, createBody["ttl"] as? Int ?? 0)
            let answers = (createBody["answers"] as? [[String: Any]]) ?? []
            let answerList = (answers.first?["answer"] as? [String]) ?? []
            checkEqual("NS1 create body answers", ["5.6.7.8"], answerList)

            http.drain()
            http.enqueue(json: [
                "domain": "home.example.com", "type": "A", "ttl": 600,
                "answers": [["answer": ["9.9.9.9"]]], "zone": "example.com",
            ])
            let updated = try await provider.updateRecord(account: account, zone: zone,
                                                           record: created, value: "9.9.9.9",
                                                           ttl: 600, credential: cred, http: http)
            checkEqual("NS1 更新后值", "9.9.9.9", updated.value)
            checkEqual("NS1 更新后 TTL", 600, updated.ttl)
            let updateReq = http.lastRequest
            checkEqual("NS1 update 方法", "PUT", updateReq?.method ?? "")
            checkEqual("NS1 update 地址",
                       "https://api.nsone.net/v1/zones/example.com/home.example.com/A",
                       updateReq?.url.absoluteString ?? "")
            checkEqual("NS1 update ttl", 600, jsonObject(updateReq)["ttl"] as? Int ?? 0)

            http.drain()
            http.enqueue(json: ["message": "Zone not found"], status: 404)
            let err = await catchError {
                _ = try await provider.listZones(account: account, credential: cred, http: http)
            }
            let errText = err?.localizedDescription ?? ""
            check("NS1 404 抛 DDNSProviderError.http", isHTTPError(err) != nil, errText)
            check("NS1 错误带服务商 message", errText.contains("Zone not found"), errText)
            check("NS1 错误不含 API Key", !errText.contains("ns1-api-key"), errText)
        } catch {
            check("NS1 用例异常", false, "\(error)")
        }

        // ====================================================== Gcore
        print("\n== Gcore ==")

        do {
            let http = MockExtraBHTTPClient()
            let provider = GcoreDDNSProvider()
            let cred = DDNSCredential(primary: "gcore-token")

            http.enqueue(json: [
                "zones": [["id": 10, "name": "Example.com"], ["id": 11, "name": "two.org"]],
                "total_amount": 2,
            ])
            let zones = try await provider.listZones(account: account, credential: cred, http: http)
            checkEqual("Gcore 区域数量", 2, zones.count)
            checkEqual("Gcore 区域名小写", "example.com", zones.first?.name ?? "")
            checkEqual("Gcore 区域 ID 转字符串", "10", zones.first?.id ?? "")
            let zonesReq = http.lastRequest
            checkEqual("Gcore zones 方法", "GET", zonesReq?.method ?? "")
            checkEqual("Gcore zones 路径", "/dns/v2/zones",
                       zonesReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            checkEqual("Gcore zones 主机", "api.gcore.com",
                       zonesReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.host } ?? "")
            checkEqual("Gcore 鉴权头", "APIKey gcore-token", header(zonesReq, "Authorization"))
            checkEqual("Gcore zones limit", "100", queryFields(zonesReq!.url)["limit"] ?? "")

            http.drain()
            http.enqueue(json: [
                "rrsets": [
                    [
                        "name": "www.example.com", "type": "A", "ttl": 120,
                        "resource_records": [["content": ["1.2.3.4"], "enabled": true]],
                    ],
                    [
                        "name": "example.com.", "type": "AAAA", "ttl": 300,
                        "resource_records": [["content": ["::1"], "enabled": false]],
                    ],
                ],
                "total_amount": 2,
            ])
            let records = try await provider.listRecords(account: account, zone: zone,
                                                          credential: cred, http: http)
            checkEqual("Gcore 记录数量", 2, records.count)
            checkEqual("Gcore 子域名相对名", "www", records.first?.name ?? "")
            checkEqual("Gcore 复合 ID", "www.example.com/A", records.first?.recordID ?? "")
            checkEqual("Gcore 记录值", "1.2.3.4", records.first?.value ?? "")
            checkEqual("Gcore 根记录为 @", "@", records.last?.name ?? "")
            checkEqual("Gcore 根记录复合 ID", "example.com/AAAA", records.last?.recordID ?? "")
            checkEqual("Gcore enabled 解析", false, records.last?.enabled ?? true)
            let listReq = http.lastRequest
            checkEqual("Gcore rrsets 路径", "/dns/v2/zones/example.com/rrsets",
                       listReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")

            http.drain()
            http.enqueue(json: [
                "name": "home.example.com", "type": "A", "ttl": 120,
                "resource_records": [["content": ["5.6.7.8"], "enabled": true]],
            ])
            let created = try await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A", value: "5.6.7.8",
                                                           ttl: 120, credential: cred, http: http)
            checkEqual("Gcore 创建后记录 ID", "home.example.com/A", created.recordID)
            checkEqual("Gcore 创建后相对名", "home", created.name)
            let createReq = http.lastRequest
            checkEqual("Gcore create 方法", "POST", createReq?.method ?? "")
            checkEqual("Gcore create 路径", "/dns/v2/zones/example.com/home.example.com/A",
                       createReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            let createBody = jsonObject(createReq)
            checkEqual("Gcore create body ttl", 120, createBody["ttl"] as? Int ?? 0)
            let resourceRecords = (createBody["resource_records"] as? [[String: Any]]) ?? []
            checkEqual("Gcore create content", ["5.6.7.8"],
                       (resourceRecords.first?["content"] as? [String]) ?? [])
            checkEqual("Gcore create enabled", true, resourceRecords.first?["enabled"] as? Bool ?? false)

            http.drain()
            http.enqueue(json: [
                "name": "home.example.com", "type": "A", "ttl": 600,
                "resource_records": [["content": ["9.9.9.9"], "enabled": true]],
            ])
            let updated = try await provider.updateRecord(account: account, zone: zone,
                                                           record: created, value: "9.9.9.9",
                                                           ttl: 600, credential: cred, http: http)
            checkEqual("Gcore 更新后值", "9.9.9.9", updated.value)
            checkEqual("Gcore 更新后 TTL", 600, updated.ttl)
            let updateReq = http.lastRequest
            checkEqual("Gcore update 方法", "PUT", updateReq?.method ?? "")
            checkEqual("Gcore update 路径", "/dns/v2/zones/example.com/home.example.com/A",
                       updateReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            checkEqual("Gcore update ttl", 600, jsonObject(updateReq)["ttl"] as? Int ?? 0)

            http.drain()
            http.enqueue(json: ["message": "rrset not found"], status: 404)
            let err = await catchError {
                _ = try await provider.listRecords(account: account, zone: zone,
                                                   credential: cred, http: http)
            }
            let errText = err?.localizedDescription ?? ""
            check("Gcore 404 抛 DDNSProviderError.http", isHTTPError(err) != nil, errText)
            check("Gcore 错误带 message", errText.contains("rrset not found"), errText)
            check("Gcore 错误不含 Token", !errText.contains("gcore-token"), errText)
        } catch {
            check("Gcore 用例异常", false, "\(error)")
        }

        // ====================================================== Spaceship
        print("\n== Spaceship ==")

        do {
            let http = MockExtraBHTTPClient()
            let provider = SpaceshipDDNSProvider()
            let cred = DDNSCredential(primary: "sp-key", secondary: "sp-secret")

            http.enqueue(json: [
                "items": [["name": "Example.com"], ["name": "two.org"]],
                "total": 2,
            ])
            let zones = try await provider.listZones(account: account, credential: cred, http: http)
            checkEqual("Spaceship 区域数量", 2, zones.count)
            checkEqual("Spaceship 区域名小写", "example.com", zones.first?.name ?? "")
            checkEqual("Spaceship 区域 ID 用域名", "example.com", zones.first?.id ?? "")
            let zonesReq = http.lastRequest
            checkEqual("Spaceship domains 方法", "GET", zonesReq?.method ?? "")
            checkEqual("Spaceship domains 地址", "/api/v1/domains",
                       zonesReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            checkEqual("Spaceship X-API-Key", "sp-key", header(zonesReq, "X-API-Key"))
            checkEqual("Spaceship X-API-Secret", "sp-secret", header(zonesReq, "X-API-Secret"))

            http.drain()
            http.enqueue(json: [
                "items": [
                    ["name": "www", "type": "A", "address": "1.2.3.4", "ttl": 300],
                    ["name": "@", "type": "TXT", "address": "v=spf1", "ttl": 600],
                ],
                "total": 2,
            ])
            let records = try await provider.listRecords(account: account, zone: zone,
                                                          credential: cred, http: http)
            checkEqual("Spaceship 记录数量", 2, records.count)
            checkEqual("Spaceship 子域名", "www", records.first?.name ?? "")
            checkEqual("Spaceship 记录值", "1.2.3.4", records.first?.value ?? "")
            checkEqual("Spaceship 记录 TTL", 300, records.first?.ttl ?? 0)
            checkEqual("Spaceship 根记录为 @", "@", records.last?.name ?? "")
            checkEqual("Spaceship 记录复合 ID", "www/A/1.2.3.4", records.first?.recordID ?? "")
            let listReq = http.lastRequest
            checkEqual("Spaceship records 路径", "/api/v1/dns/records/example.com",
                       listReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            checkEqual("Spaceship records take", "500",
                       listReq.map { queryFields($0.url)["take"] ?? "" } ?? "")

            http.drain()
            http.enqueue(status: 204)
            let created = try await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A", value: "5.6.7.8",
                                                           ttl: 600, credential: cred, http: http)
            checkEqual("Spaceship 创建后值", "5.6.7.8", created.value)
            checkEqual("Spaceship 创建后相对名", "home", created.name)
            checkEqual("Spaceship 创建后复合 ID", "home/A/5.6.7.8", created.recordID)
            let createReq = http.lastRequest
            checkEqual("Spaceship create 方法", "PUT", createReq?.method ?? "")
            checkEqual("Spaceship create 路径", "/api/v1/dns/records/example.com",
                       createReq.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            let createBody = jsonObject(createReq)
            checkEqual("Spaceship create force", true, createBody["force"] as? Bool ?? false)
            let items = (createBody["items"] as? [[String: Any]]) ?? []
            checkEqual("Spaceship create item name", "home", items.first?["name"] as? String ?? "")
            checkEqual("Spaceship create item type", "A", items.first?["type"] as? String ?? "")
            checkEqual("Spaceship create item address", "5.6.7.8", items.first?["address"] as? String ?? "")
            checkEqual("Spaceship create item ttl", 600, items.first?["ttl"] as? Int ?? 0)
            checkEqual("Spaceship create 鉴权头", "sp-secret", header(createReq, "X-API-Secret"))

            http.drain()
            http.enqueue(status: 204)
            http.enqueue(status: 204)
            let updated = try await provider.updateRecord(account: account, zone: zone,
                                                           record: created, value: "9.9.9.9",
                                                           ttl: 120, credential: cred, http: http)
            checkEqual("Spaceship 更新后值", "9.9.9.9", updated.value)
            checkEqual("Spaceship 更新后 TTL", 120, updated.ttl)
            checkEqual("Spaceship 更新发两次请求", 2, http.requests.count)
            let requests = http.requests
            checkEqual("Spaceship 先删除旧记录", "DELETE", requests.first?.method ?? "")
            checkEqual("Spaceship 删除路径", "/api/v1/dns/records/example.com",
                       requests.first.flatMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.path } ?? "")
            let deleteItems = jsonArray(requests.first)
            checkEqual("Spaceship 删除旧地址", "5.6.7.8", deleteItems.first?["address"] as? String ?? "")
            checkEqual("Spaceship 删除记录名", "home", deleteItems.first?["name"] as? String ?? "")
            checkEqual("Spaceship 再写入新记录", "PUT", requests.last?.method ?? "")
            let newItems = (jsonObject(requests.last)["items"] as? [[String: Any]]) ?? []
            checkEqual("Spaceship 写入新地址", "9.9.9.9", newItems.first?["address"] as? String ?? "")
            checkEqual("Spaceship 写入新 TTL", 120, newItems.first?["ttl"] as? Int ?? 0)

            http.drain()
            http.enqueue(json: ["detail": "Unauthorized"], status: 401)
            let err = await catchError {
                _ = try await provider.listZones(account: account, credential: cred, http: http)
            }
            let errText = err?.localizedDescription ?? ""
            check("Spaceship 401 抛 DDNSProviderError.http", isHTTPError(err) != nil, errText)
            check("Spaceship 错误带 detail", errText.contains("Unauthorized"), errText)
            check("Spaceship 错误不含 Secret",
                  !errText.contains("sp-secret") && !errText.contains("sp-key"), errText)
        } catch {
            check("Spaceship 用例异常", false, "\(error)")
        }

        // ====================================================== 腾讯云 DNSPod
        print("\n== 腾讯云 DNSPod ==")

        do {
            // TC3 签名：与 Python hashlib/hmac 独立算出的结果对齐。
            let fixedBody = Data("{}".utf8)
            checkEqual("TC3 SHA256 摘要",
                       "44136fa355b3678a1146ad16f7e8649e94fb4fc21fe77e8310c060f61caaff8a",
                       TencentCloudDDNSProvider.sha256Hex(fixedBody))
            checkEqual("TC3 日期取 UTC", "2023-11-14",
                       TencentCloudDDNSProvider.utcDateString(timestamp: 1_700_000_000))
            let auth = TencentCloudDDNSProvider.authorization(
                secretId: "AKIDtest", secretKey: "SECRET123",
                timestamp: 1_700_000_000, body: fixedBody)
            checkEqual("TC3 Authorization 与参考实现一致",
                       "TC3-HMAC-SHA256 Credential=AKIDtest/2023-11-14/dnspod/tc3_request, SignedHeaders=content-type;host, Signature=e6410bbe8ebd9c79a29e25d29c02f2024f4b39fc2c001bfb28bb1f8de7782b23",
                       auth)

            let http = MockExtraBHTTPClient()
            let provider = TencentCloudDDNSProvider()
            let cred = DDNSCredential(primary: "AKIDtest", secondary: "SECRET123")

            http.enqueue(json: [
                "Response": [
                    "DomainList": [["DomainId": 123, "DomainName": "Example.com"]],
                    "DomainCountInfo": ["TotalCount": 1],
                ],
            ])
            let zones = try await provider.listZones(account: account, credential: cred, http: http)
            checkEqual("腾讯云区域数量", 1, zones.count)
            checkEqual("腾讯云区域 ID 用 DomainId", "123", zones.first?.id ?? "")
            checkEqual("腾讯云区域名小写", "example.com", zones.first?.name ?? "")
            let zonesReq = http.lastRequest
            checkEqual("腾讯云请求方法", "POST", zonesReq?.method ?? "")
            checkEqual("腾讯云请求地址", "https://dnspod.tencentcloudapi.com",
                       zonesReq?.url.absoluteString ?? "")
            checkEqual("腾讯云 Host 头", "dnspod.tencentcloudapi.com",
                       header(zonesReq, "Host"))
            checkEqual("腾讯云 X-TC-Action", "DescribeDomainList",
                       header(zonesReq, "X-TC-Action"))
            checkEqual("腾讯云 X-TC-Version", "2021-03-23",
                       header(zonesReq, "X-TC-Version"))
            check("腾讯云 X-TC-Timestamp 为数字",
                  Int(header(zonesReq, "X-TC-Timestamp")) != nil,
                  header(zonesReq, "X-TC-Timestamp"))
            check("腾讯云未设置空 Region 头", header(zonesReq, "X-TC-Region").isEmpty)
            checkEqual("腾讯云 Content-Type", "application/json; charset=utf-8",
                       header(zonesReq, "Content-Type"))
            checkEqual("腾讯云 DescribeDomainList 分页参数", 100,
                       jsonObject(zonesReq)["Limit"] as? Int ?? 0)
            let ts = Int(header(zonesReq, "X-TC-Timestamp")) ?? 0
            let expectedAuth = TencentCloudDDNSProvider.authorization(
                secretId: "AKIDtest", secretKey: "SECRET123",
                timestamp: ts, body: zonesReq?.body ?? Data())
            checkEqual("腾讯云 Authorization 与请求体一致", expectedAuth,
                       header(zonesReq, "Authorization"))
            check("腾讯云 Authorization 含凭据范围",
                  header(zonesReq, "Authorization").contains("Credential=AKIDtest/")
                    && header(zonesReq, "Authorization").contains("/dnspod/tc3_request"),
                  header(zonesReq, "Authorization"))

            http.drain()
            http.enqueue(json: [
                "Response": [
                    "RecordList": [[
                        "RecordId": 456, "SubDomain": "www", "RecordType": "A",
                        "RecordLine": "默认", "Value": "1.2.3.4", "TTL": 600,
                        "Enabled": 1, "UpdatedOn": "2023-11-14 12:00:00",
                    ]],
                    "RecordCountInfo": ["TotalCount": 1],
                ],
            ])
            let records = try await provider.listRecords(account: account, zone: zone,
                                                          credential: cred, http: http)
            checkEqual("腾讯云记录数量", 1, records.count)
            checkEqual("腾讯云记录 ID 用 RecordId", "456", records.first?.recordID ?? "")
            checkEqual("腾讯云子域名", "www", records.first?.name ?? "")
            checkEqual("腾讯云记录值", "1.2.3.4", records.first?.value ?? "")
            checkEqual("腾讯云记录 TTL", 600, records.first?.ttl ?? 0)
            checkEqual("腾讯云记录线路", "默认", records.first?.line ?? "")
            checkEqual("腾讯云记录 enabled", true, records.first?.enabled ?? false)
            let listReq = http.lastRequest
            checkEqual("腾讯云 DescribeRecordList Action", "DescribeRecordList",
                       header(listReq, "X-TC-Action"))
            checkEqual("腾讯云 DescribeRecordList Domain", "example.com",
                       jsonObject(listReq)["Domain"] as? String ?? "")

            http.drain()
            http.enqueue(json: ["Response": ["RecordId": 789]])
            let created = try await provider.createRecord(account: account, zone: zone,
                                                           name: "home", type: "A", value: "5.6.7.8",
                                                           ttl: 300, credential: cred, http: http)
            checkEqual("腾讯云创建后记录 ID", "789", created.recordID)
            checkEqual("腾讯云创建后值", "5.6.7.8", created.value)
            let createReq = http.lastRequest
            checkEqual("腾讯云 CreateRecord Action", "CreateRecord", header(createReq, "X-TC-Action"))
            let createBody = jsonObject(createReq)
            checkEqual("腾讯云 CreateRecord Domain", "example.com", createBody["Domain"] as? String ?? "")
            checkEqual("腾讯云 CreateRecord SubDomain", "home", createBody["SubDomain"] as? String ?? "")
            checkEqual("腾讯云 CreateRecord RecordType", "A", createBody["RecordType"] as? String ?? "")
            checkEqual("腾讯云 CreateRecord RecordLine", "默认", createBody["RecordLine"] as? String ?? "")
            checkEqual("腾讯云 CreateRecord Value", "5.6.7.8", createBody["Value"] as? String ?? "")
            checkEqual("腾讯云 CreateRecord TTL", 300, createBody["TTL"] as? Int ?? 0)

            http.drain()
            http.enqueue(json: ["Response": ["RecordId": 789]])
            let updated = try await provider.updateRecord(account: account, zone: zone,
                                                           record: created, value: "9.9.9.9",
                                                           ttl: 120, credential: cred, http: http)
            checkEqual("腾讯云更新后值", "9.9.9.9", updated.value)
            checkEqual("腾讯云更新后 TTL", 120, updated.ttl)
            let updateReq = http.lastRequest
            checkEqual("腾讯云 ModifyRecord Action", "ModifyRecord", header(updateReq, "X-TC-Action"))
            let updateBody = jsonObject(updateReq)
            checkEqual("腾讯云 ModifyRecord RecordId 为数字", 789, updateBody["RecordId"] as? Int ?? 0)
            checkEqual("腾讯云 ModifyRecord Value", "9.9.9.9", updateBody["Value"] as? String ?? "")
            checkEqual("腾讯云 ModifyRecord TTL", 120, updateBody["TTL"] as? Int ?? 0)

            http.drain()
            http.enqueue(json: [
                "Response": [
                    "Error": ["Code": "AuthFailure.SignatureFailure",
                              "Message": "The provided credentials could not be validated."],
                ],
            ])
            let err = await catchError {
                _ = try await provider.listZones(account: account, credential: cred, http: http)
            }
            let errText = err?.localizedDescription ?? ""
            check("腾讯云 HTTP 200 内的 Error 也抛错", isHTTPError(err) != nil, errText)
            check("腾讯云错误带 Code 与 Message",
                  errText.contains("AuthFailure.SignatureFailure")
                    && errText.contains("could not be validated"), errText)
            check("腾讯云错误不含 SecretKey", !errText.contains("SECRET123"), errText)

            http.drain()
            http.enqueue(text: "internal error", status: 500)
            let httpErr = await catchError {
                _ = try await provider.listZones(account: account, credential: cred, http: http)
            }
            let httpErrText = httpErr?.localizedDescription ?? ""
            check("腾讯云非 JSON 500 抛 DDNSProviderError.http", isHTTPError(httpErr) != nil, httpErrText)
            check("腾讯云 500 错误不含 SecretKey", !httpErrText.contains("SECRET123"), httpErrText)
        } catch {
            check("腾讯云用例异常", false, "\(error)")
        }

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
