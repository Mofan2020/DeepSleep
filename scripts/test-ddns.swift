//
//  test-ddns.swift
//  DeepSleep 回归测试
//
//  DDNS 的纯逻辑与四家服务商适配器：
//   - 模型校验、凭据打码、规则归一化；
//   - 公网 IP 地址族校验与多来源回退；
//   - Cloudflare / DigitalOcean / DNSPod / 阿里云的请求构造与响应解析
//     （注入 mock HTTP，不联网、不用真实凭据）；
//   - JSON 存档往返与损坏隔离、内存凭据存储。
//
//  `scripts/run-all-tests.sh` 的 `ddns` 项编译本文件与对应 Core 文件。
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
        enqueue(response: DDNSHTTPResponse(statusCode: status,
                                           body: Data(text.utf8)))
    }

    func enqueue(response: DDNSHTTPResponse) {
        lock.lock()
        stubs.append(.response(response))
        lock.unlock()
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

    var lastRequest: DDNSHTTPRequest? {
        requests.last
    }

    func drain() {
        lock.lock()
        stubs.removeAll()
        recorded.removeAll()
        lock.unlock()
    }
}

func responseJSON(_ object: Any, status: Int = 200) -> DDNSHTTPResponse {
    let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    return DDNSHTTPResponse(statusCode: status, body: data)
}

func bodyText(_ request: DDNSHTTPRequest?) -> String {
    guard let request, let body = request.body else { return "" }
    return String(decoding: body, as: UTF8.self)
}

func formFields(_ request: DDNSHTTPRequest?) -> [String: String] {
    var result: [String: String] = [:]
    for pair in bodyText(request).split(separator: "&", omittingEmptySubsequences: true) {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first else { continue }
        let key = String(first).replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            ?? String(first)
        let rawValue = parts.count > 1 ? String(parts[1]) : ""
        let value = rawValue.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
            ?? rawValue
        result[key] = value
    }
    return result
}

func jsonBody(_ request: DDNSHTTPRequest?) -> [String: Any] {
    guard let request, let body = request.body,
          let object = try? JSONSerialization.jsonObject(with: body),
          let dictionary = object as? [String: Any] else {
        return [:]
    }
    return dictionary
}

// MARK: - 测试入口

@main
struct DDNSTests {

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

        // ------------------------------------------------------ 模型与校验
        print("== 模型与校验 ==")

        checkEqual("服务商共 15 家", 15, DDNSProviderKind.allCases.count)
        checkEqual("Cloudflare 只有一个 Token 字段",
                   1, DDNSProviderKind.cloudflare.credentialFields.count)
        checkEqual("阿里云有 AccessKey ID / Secret 两个字段",
                   2, DDNSProviderKind.aliyun.credentialFields.count)
        check("阿里云需要第二凭据", DDNSProviderKind.aliyun.needsSecondaryCredential)
        check("DNSPod 需要第二凭据", DDNSProviderKind.dnspod.needsSecondaryCredential)
        check("Cloudflare 不需要第二凭据", !DDNSProviderKind.cloudflare.needsSecondaryCredential)
        check("DigitalOcean 不需要第二凭据", !DDNSProviderKind.digitalOcean.needsSecondaryCredential)
        check("Cloudflare Token 字段是密文输入",
              DDNSProviderKind.cloudflare.credentialFields.first?.isSecret == true)
        check("阿里云 AccessKey Secret 是密文输入",
              DDNSProviderKind.aliyun.credentialFields.last?.isSecret == true)

        let secretToken = "cf-super-secret-token-123456"
        let credential = DDNSCredential(primary: secretToken)
        check("凭据 description 不含明文",
              !String(describing: credential).contains(secretToken),
              String(describing: credential))
        check("凭据 debugDescription 不含明文",
              !String(reflecting: credential).contains(secretToken),
              String(reflecting: credential))
        check("凭据 description 说明了打码",
              String(describing: credential).contains("<redacted>"))
        let pair = DDNSCredential(primary: "AKID-example", secondary: "SECRET-example")
        check("双字段凭据 description 不含 Secret",
              !String(describing: pair).contains("SECRET-example"))

        checkEqual("空账户名报错",
                   [DDNSValidationError.emptyAccountName],
                   DDNSValidator.validateAccount(name: "", provider: .cloudflare,
                                                  credential: credential))
        let longName = String(repeating: "a", count: 41)
        check("超长账户名报错",
              DDNSValidator.validateAccount(name: longName, provider: .cloudflare,
                                            credential: credential).contains(.accountNameTooLong))
        check("空 Token 报错",
              DDNSValidator.validateAccount(name: "主账户", provider: .cloudflare,
                                            credential: DDNSCredential(primary: "   ")).contains(.emptyPrimaryCredential))
        check("阿里云缺 Secret 报错",
              DDNSValidator.validateAccount(name: "主账户", provider: .aliyun,
                                            credential: DDNSCredential(primary: "AKID")).contains(.missingSecondaryCredential))
        check("凭据含换行报错",
              DDNSValidator.validateAccount(name: "主账户", provider: .cloudflare,
                                            credential: DDNSCredential(primary: "abc\ndef")).contains(.credentialContainsControlCharacters))
        check("凭据过长报错",
              DDNSValidator.validateAccount(name: "主账户", provider: .cloudflare,
                                            credential: DDNSCredential(primary: String(repeating: "x", count: 5000))).contains(.credentialTooLong))
        check("合法账户无错误",
              DDNSValidator.validateAccount(name: "主账户", provider: .cloudflare,
                                            credential: credential).isEmpty)
        check("合法双字段账户无错误",
              DDNSValidator.validateAccount(name: "阿里云", provider: .aliyun,
                                            credential: pair).isEmpty)

        checkEqual("区域名归一化", "example.com", DDNSValidator.normalizeZone(" Example.COM. "))
        checkEqual("非法区域（无点）", nil, DDNSValidator.normalizeZone("localhost"))
        checkEqual("非法区域（连字符在开头）", nil, DDNSValidator.normalizeZone("-bad.com"))
        checkEqual("非法区域（中文暂不接受）", nil, DDNSValidator.normalizeZone("例子.测试"))
        checkEqual("根记录归一化", "@", DDNSValidator.normalizeRecordName(" @ "))
        checkEqual("相对主机记录归一化", "www", DDNSValidator.normalizeRecordName("WWW."))
        checkEqual("多级相对主机记录", "a.b", DDNSValidator.normalizeRecordName("a.b"))
        checkEqual("空主机记录不当作根", nil, DDNSValidator.normalizeRecordName(""))
        checkEqual("主机记录不允许点开头", nil, DDNSValidator.normalizeRecordName(".www"))
        checkEqual("主机记录不允许空格", nil, DDNSValidator.normalizeRecordName("my host"))
        checkEqual("fullName 根域名", "example.com",
                   DDNSValidator.fullName(zone: "example.com", name: "@"))
        checkEqual("fullName 子域名", "www.example.com",
                   DDNSValidator.fullName(zone: "example.com", name: "www"))

        let account = DDNSAccount(name: "主账户", provider: .cloudflare)
        let baseRule = DDNSRule(accountID: account.id, zone: "example.com",
                                name: "www", ipv4Enabled: true, ipv6Enabled: false)
        check("合法规则无错误", DDNSValidator.validateRule(baseRule, accounts: [account]).isEmpty)
        var badRule = baseRule
        badRule.accountID = UUID()
        check("规则引用不存在的账户报错",
              DDNSValidator.validateRule(badRule, accounts: [account]).contains(.accountNotFound))
        badRule = baseRule
        badRule.ipv4Enabled = false
        badRule.ipv6Enabled = false
        check("两个地址族都关闭报错",
              DDNSValidator.validateRule(badRule, accounts: [account]).contains(.noAddressFamilySelected))
        badRule = baseRule
        badRule.ttl = 10
        check("TTL 越界报错",
              DDNSValidator.validateRule(badRule, accounts: [account]).contains(.invalidTTL))
        badRule = baseRule
        badRule.intervalSeconds = 5
        check("同步间隔越界报错",
              DDNSValidator.validateRule(badRule, accounts: [account]).contains(.invalidInterval))
        badRule = baseRule
        badRule.name = "bad name"
        check("非法主机记录报错",
              DDNSValidator.validateRule(badRule, accounts: [account]).contains(.invalidRecordName))
        let cleanedRule = DDNSValidator.sanitized(
            DDNSRule(accountID: account.id, zone: " Example.COM. ",
                     name: " WWW ", ttl: 10, intervalSeconds: 999999))
        checkEqual("清洗后 zone 归一化", "example.com", cleanedRule.zone)
        checkEqual("清洗后 name 归一化", "www", cleanedRule.name)
        checkEqual("清洗后 TTL 夹到下限", DDNSValidator.ttlRange.lowerBound, cleanedRule.ttl)
        checkEqual("清洗后间隔夹到上限", DDNSValidator.intervalRange.upperBound,
                   cleanedRule.intervalSeconds)

        // ------------------------------------------------------ 公网 IP
        print("\n== 公网 IP 地址 ==")
        checkEqual("IPv4 合法", "1.2.3.4",
                   DDNSIPAddress.validated(" 1.2.3.4\n", family: .ipv4))
        checkEqual("IPv4 拒绝 IPv6 文本", nil,
                   DDNSIPAddress.validated("2001:db8::1", family: .ipv4))
        checkEqual("IPv4 拒绝 CIDR", nil,
                   DDNSIPAddress.validated("1.2.3.4/24", family: .ipv4))
        checkEqual("IPv4 拒绝 HTML", nil,
                   DDNSIPAddress.validated("<html>error</html>", family: .ipv4))
        checkEqual("IPv6 合法并压缩", "2001:db8::1",
                   DDNSIPAddress.validated("2001:0DB8:0000:0000:0000:0000:0000:0001", family: .ipv6))
        checkEqual("IPv6 拒绝 IPv4 文本", nil,
                   DDNSIPAddress.validated("1.2.3.4", family: .ipv6))
        checkEqual("IPv6 拒绝 zone id", nil,
                   DDNSIPAddress.validated("fe80::1%en0", family: .ipv6))

        let ipHTTP = MockDDNSHTTPClient()
        ipHTTP.enqueue(text: "server error", status: 500)
        ipHTTP.enqueue(text: "<html>not an ip</html>")
        ipHTTP.enqueue(text: " 203.0.113.9\n")
        let endpoints: [DDNSAddressFamily: [URL]] = [
            .ipv4: ["https://v4-a.example/ip", "https://v4-b.example/ip",
                    "https://v4-c.example/ip"].compactMap { URL(string: $0) },
            .ipv6: ["https://v6-a.example/ip", "https://v6-b.example/ip"].compactMap { URL(string: $0) },
        ]
        let fetcher = DDNSDefaultPublicIPFetcher(endpoints: endpoints)
        let fetched4 = try? await fetcher.fetch(.ipv4, http: ipHTTP)
        checkEqual("IPv4 多来源回退到第三个", "203.0.113.9", fetched4)
        checkEqual("IPv4 失败来源依次尝试", 3, ipHTTP.requests.count)
        checkEqual("按顺序请求第一个来源", "v4-a.example", ipHTTP.requests.first?.url.host)
        checkEqual("重试请求第三个来源", "v4-c.example", ipHTTP.requests.last?.url.host)
        check("请求不带凭据头", ipHTTP.requests.allSatisfy { request in
            request.headers.keys.allSatisfy { $0.lowercased() != "authorization" }
        })

        let ipHTTPv6 = MockDDNSHTTPClient()
        ipHTTPv6.enqueue(text: "1.2.3.4") // v6 来源返回了 v4，必须拒收
        ipHTTPv6.enqueue(text: "2001:DB8::5")
        let fetched6 = try? await fetcher.fetch(.ipv6, http: ipHTTPv6)
        checkEqual("IPv6 回退并归一化", "2001:db8::5", fetched6)
        checkEqual("IPv6 第一来源被拒后请求第二次", 2, ipHTTPv6.requests.count)

        let ipHTTPFail = MockDDNSHTTPClient()
        ipHTTPFail.enqueue(text: "oops", status: 502)
        let failure = await catchError {
            _ = try await fetcher.fetch(.ipv4, http: ipHTTPFail)
        }
        if let fetchError = failure as? DDNSIPFetchError {
            if case .allSourcesFailed(let family, let reason) = fetchError {
                checkEqual("全部失败时报告地址族", .ipv4, family)
                check("失败原因包含来源主机", reason.contains("v4-a.example"), reason)
            } else {
                check("全部失败错误类型", false, "\(fetchError)")
            }
        } else {
            check("全部失败应抛 DDNSIPFetchError", false, "\(String(describing: failure))")
        }
        check("默认来源含 IPv4 与 IPv6",
              DDNSDefaultPublicIPFetcher.defaultEndpointStrings[.ipv4]?.isEmpty == false
                && DDNSDefaultPublicIPFetcher.defaultEndpointStrings[.ipv6]?.isEmpty == false)
        check("默认来源全部 HTTPS",
              (DDNSDefaultPublicIPFetcher.defaultEndpointStrings.values.flatMap { $0 })
                .allSatisfy { $0.hasPrefix("https://") })

        // ------------------------------------------------------ Cloudflare
        print("\n== Cloudflare ==")
        let cfHTTP = MockDDNSHTTPClient()
        cfHTTP.enqueue(json: [
            "success": true,
            "result": [["id": "zone-1", "name": "Example.com"]],
            "result_info": ["total_pages": 1],
        ])
        let cfToken = "cf-token-secret"
        let cfCred = DDNSCredential(primary: cfToken)
        let cfZoneResult = try? await CloudflareDDNSProvider().listZones(
            account: DDNSAccount(name: "CF", provider: .cloudflare),
            credential: cfCred, http: cfHTTP)
        checkEqual("Cloudflare 列出区域", ["zone-1"], cfZoneResult?.map(\.id) ?? [])
        checkEqual("Cloudflare 区域名小写", "example.com", cfZoneResult?.first?.name)
        let cfZoneReq = cfHTTP.lastRequest
        checkEqual("Cloudflare 区域请求方法", "GET", cfZoneReq?.method)
        check("Cloudflare 区域路径含 /zones",
              cfZoneReq?.url.absoluteString.contains("/zones?per_page=50&page=1") == true,
              cfZoneReq?.url.absoluteString ?? "")
        checkEqual("Cloudflare 使用 Bearer Token",
                   "Bearer \(cfToken)", cfZoneReq?.headers["Authorization"])

        cfHTTP.drain()
        cfHTTP.enqueue(json: [
            "success": true,
            "result": [[
                "id": "rec-1", "name": "www.Example.com", "type": "A",
                "content": "198.51.100.7", "ttl": 600,
                "modified_on": "2026-12-16T10:00:00.000Z",
            ]],
            "result_info": ["total_pages": 1],
        ])
        let cfZone = DDNSZone(accountID: UUID(), id: "zone-1", name: "example.com")
        let cfAccount = DDNSAccount(name: "CF", provider: .cloudflare)
        let cfRec = try? await CloudflareDDNSProvider().listRecords(
            account: cfAccount, zone: cfZone, credential: cfCred, http: cfHTTP)
        checkEqual("Cloudflare 解析记录值", "198.51.100.7", cfRec?.first?.value)
        checkEqual("Cloudflare 解析相对主机名", "www", cfRec?.first?.name)
        checkEqual("Cloudflare 解析 fqdn", "www.example.com", cfRec?.first?.fqdn)
        check("Cloudflare 解析修改时间", cfRec?.first?.updatedAt != nil)
        check("Cloudflare 记录路径含 zone id",
              cfHTTP.lastRequest?.url.path.contains("/zones/zone-1/dns_records") == true)

        cfHTTP.drain()
        cfHTTP.enqueue(json: [
            "success": true,
            "result": [
                "id": "rec-2", "name": "home.example.com", "type": "A",
                "content": "203.0.113.5", "ttl": 300,
            ],
        ])
        let cfCreated = try? await CloudflareDDNSProvider().createRecord(
            account: cfAccount, zone: cfZone, name: "home", type: "A",
            value: "203.0.113.5", ttl: 300, credential: cfCred, http: cfHTTP)
        checkEqual("Cloudflare 创建记录", "rec-2", cfCreated?.recordID)
        checkEqual("Cloudflare 创建方法是 POST", "POST", cfHTTP.lastRequest?.method)
        let cfCreateBody = jsonBody(cfHTTP.lastRequest)
        checkEqual("Cloudflare 创建发送完整域名", "home.example.com", cfCreateBody["name"] as? String)
        checkEqual("Cloudflare 创建发送 content", "203.0.113.5", cfCreateBody["content"] as? String)
        checkEqual("Cloudflare 创建不开启代理", false, cfCreateBody["proxied"] as? Bool)

        cfHTTP.drain()
        cfHTTP.enqueue(json: [
            "success": true,
            "result": [
                "id": "rec-2", "name": "home.example.com", "type": "A",
                "content": "203.0.113.6", "ttl": 600,
            ],
        ])
        var cfExisting = cfCreated ?? DDNSRecord(accountID: UUID(), zone: "example.com",
                                                 recordID: "rec-2", name: "home", type: "A",
                                                 value: "203.0.113.5", ttl: 300)
        cfExisting.accountID = cfAccount.id
        let cfUpdated = try? await CloudflareDDNSProvider().updateRecord(
            account: cfAccount, zone: cfZone, record: cfExisting,
            value: "203.0.113.6", ttl: 600, credential: cfCred, http: cfHTTP)
        checkEqual("Cloudflare 更新返回新值", "203.0.113.6", cfUpdated?.value)
        checkEqual("Cloudflare 更新用 PATCH", "PATCH", cfHTTP.lastRequest?.method)
        let cfUpdateBody = jsonBody(cfHTTP.lastRequest)
        checkEqual("Cloudflare 更新只发 content 与 ttl", "203.0.113.6", cfUpdateBody["content"] as? String)
        checkEqual("Cloudflare 更新 ttl", 600, cfUpdateBody["ttl"] as? Int)

        cfHTTP.drain()
        cfHTTP.enqueue(json: ["success": false, "errors": [["message": "Invalid token"]]],
                       status: 403)
        let cfError = await catchError {
            _ = try await CloudflareDDNSProvider().listZones(
                account: cfAccount, credential: cfCred, http: cfHTTP)
        }
        check("Cloudflare 失败带服务商消息",
              (cfError?.localizedDescription ?? "").contains("Invalid token"),
              cfError?.localizedDescription ?? "")
        check("Cloudflare 错误不含 Token",
              !(cfError?.localizedDescription ?? "").contains(cfToken))

        // ------------------------------------------------------ DigitalOcean
        print("\n== DigitalOcean ==")
        let doHTTP = MockDDNSHTTPClient()
        doHTTP.enqueue(json: ["domains": [["name": "Example.com"]],
                              "links": [:], "meta": ["total": 1]])
        let doAccount = DDNSAccount(name: "DO", provider: .digitalOcean)
        let doCred = DDNSCredential(primary: "do-token-secret")
        let doZones = try? await DigitalOceanDDNSProvider().listZones(
            account: doAccount, credential: doCred, http: doHTTP)
        checkEqual("DO 列出域名", ["example.com"], doZones?.map(\.name) ?? [])
        check("DO 请求 /v2/domains",
              doHTTP.lastRequest?.url.absoluteString.contains("/v2/domains?per_page=200&page=1") == true)
        checkEqual("DO 用 Bearer", "Bearer do-token-secret",
                   doHTTP.lastRequest?.headers["Authorization"])

        doHTTP.drain()
        doHTTP.enqueue(json: ["domain_records": [[
            "id": 42, "name": "www", "type": "A", "data": "198.51.100.8", "ttl": 1800,
        ]], "links": [:], "meta": ["total": 1]])
        let doZone = DDNSZone(accountID: doAccount.id, id: "example.com", name: "example.com")
        let doRecords = try? await DigitalOceanDDNSProvider().listRecords(
            account: doAccount, zone: doZone, credential: doCred, http: doHTTP)
        checkEqual("DO 记录 ID 转字符串", "42", doRecords?.first?.recordID)
        checkEqual("DO 记录值", "198.51.100.8", doRecords?.first?.value)
        checkEqual("DO 相对主机名", "www", doRecords?.first?.name)

        doHTTP.drain()
        doHTTP.enqueue(json: ["domain_record": [
            "id": 7, "name": "home", "type": "AAAA", "data": "2001:db8::7", "ttl": 600,
        ]])
        let doCreated = try? await DigitalOceanDDNSProvider().createRecord(
            account: doAccount, zone: doZone, name: "home", type: "AAAA",
            value: "2001:db8::7", ttl: 600, credential: doCred, http: doHTTP)
        checkEqual("DO 创建记录", "7", doCreated?.recordID)
        checkEqual("DO 创建 POST", "POST", doHTTP.lastRequest?.method)
        let doBody = jsonBody(doHTTP.lastRequest)
        checkEqual("DO 创建 data", "2001:db8::7", doBody["data"] as? String)
        checkEqual("DO 创建 name", "home", doBody["name"] as? String)

        doHTTP.drain()
        doHTTP.enqueue(json: ["domain_record": [
            "id": 7, "name": "home", "type": "AAAA", "data": "2001:db8::8", "ttl": 900,
        ]])
        let doUpdated = try? await DigitalOceanDDNSProvider().updateRecord(
            account: doAccount, zone: doZone,
            record: doCreated ?? DDNSRecord(accountID: doAccount.id, zone: "example.com",
                                            recordID: "7", name: "home", type: "AAAA",
                                            value: "2001:db8::7", ttl: 600),
            value: "2001:db8::8", ttl: 900, credential: doCred, http: doHTTP)
        checkEqual("DO 更新值", "2001:db8::8", doUpdated?.value)
        checkEqual("DO 更新 PUT", "PUT", doHTTP.lastRequest?.method)
        check("DO 更新路径含记录 ID",
              doHTTP.lastRequest?.url.path.hasSuffix("/v2/domains/example.com/records/7") == true)
        let doUpdateBody = jsonBody(doHTTP.lastRequest)
        checkEqual("DO 更新带 type", "AAAA", doUpdateBody["type"] as? String)
        checkEqual("DO 更新带 name", "home", doUpdateBody["name"] as? String)

        doHTTP.drain()
        doHTTP.enqueue(json: ["id": "bad", "message": "Domain not found"], status: 404)
        let doError = await catchError {
            _ = try await DigitalOceanDDNSProvider().listRecords(
                account: doAccount, zone: doZone, credential: doCred, http: doHTTP)
        }
        check("DO 错误带消息", (doError?.localizedDescription ?? "").contains("Domain not found"))

        // ------------------------------------------------------ DNSPod
        print("\n== DNSPod ==")
        let dpHTTP = MockDDNSHTTPClient()
        let dpAccount = DDNSAccount(name: "DNSPod", provider: .dnspod)
        let dpCred = DDNSCredential(primary: "12345", secondary: "dp-token-secret")
        dpHTTP.enqueue(json: [
            "status": ["code": "1", "message": "ok"],
            "domain": [["id": "900", "name": "Example.com"]],
        ])
        let dpZones = try? await DNSPodProvider().listZones(
            account: dpAccount, credential: dpCred, http: dpHTTP)
        checkEqual("DNSPod 列出域名", ["900"], dpZones?.map(\.id) ?? [])
        let dpReq = dpHTTP.lastRequest
        checkEqual("DNSPod 方法是 POST", "POST", dpReq?.method)
        checkEqual("DNSPod 端点", "https://dnsapi.cn/Domain.List", dpReq?.url.absoluteString)
        checkEqual("DNSPod 表单 Content-Type",
                   "application/x-www-form-urlencoded", dpReq?.headers["Content-Type"])
        check("DNSPod 带 User-Agent", dpReq?.headers["User-Agent"]?.contains("DeepSleep") == true)
        let dpFields = formFields(dpReq)
        checkEqual("DNSPod login_token 组合", "12345,dp-token-secret", dpFields["login_token"])
        checkEqual("DNSPod format=json", "json", dpFields["format"])
        checkEqual("DNSPod error_on_empty=no", "no", dpFields["error_on_empty"])

        dpHTTP.drain()
        dpHTTP.enqueue(json: [
            "status": ["code": "1", "message": "ok"],
            "records": [[
                "id": "r1", "name": "www", "type": "A", "value": "198.51.100.9",
                "ttl": "600", "enabled": "1", "line_id": "0",
            ]],
        ])
        let dpZone = DDNSZone(accountID: dpAccount.id, id: "900", name: "example.com")
        let dpRecords = try? await DNSPodProvider().listRecords(
            account: dpAccount, zone: dpZone, credential: dpCred, http: dpHTTP)
        checkEqual("DNSPod 记录值", "198.51.100.9", dpRecords?.first?.value)
        checkEqual("DNSPod 记录启用状态", true, dpRecords?.first?.enabled)
        checkEqual("DNSPod 记录线路", "0", dpRecords?.first?.line)
        let dpListFields = formFields(dpHTTP.lastRequest)
        checkEqual("DNSPod 列表传 domain_id", "900", dpListFields["domain_id"])
        checkEqual("DNSPod 列表 length", "3000", dpListFields["length"])

        dpHTTP.drain()
        dpHTTP.enqueue(json: [
            "status": ["code": "1"],
            "record": ["id": "r2", "name": "home", "type": "A",
                       "value": "203.0.113.11", "ttl": "300", "enabled": "1", "line_id": "0"],
        ])
        let dpCreated = try? await DNSPodProvider().createRecord(
            account: dpAccount, zone: dpZone, name: "home", type: "A",
            value: "203.0.113.11", ttl: 300, credential: dpCred, http: dpHTTP)
        checkEqual("DNSPod 创建记录", "r2", dpCreated?.recordID)
        let dpCreateFields = formFields(dpHTTP.lastRequest)
        checkEqual("DNSPod 创建 Action", "https://dnsapi.cn/Record.Create",
                   dpHTTP.lastRequest?.url.absoluteString)
        checkEqual("DNSPod 创建 sub_domain", "home", dpCreateFields["sub_domain"])
        checkEqual("DNSPod 创建 record_type", "A", dpCreateFields["record_type"])
        checkEqual("DNSPod 创建 record_line_id", "0", dpCreateFields["record_line_id"])
        checkEqual("DNSPod 创建 value", "203.0.113.11", dpCreateFields["value"])

        dpHTTP.drain()
        dpHTTP.enqueue(json: [
            "status": ["code": "1"],
            "record": ["id": "r1", "name": "www", "type": "A",
                       "value": "203.0.113.12", "ttl": "900", "enabled": "1", "line_id": "7"],
        ])
        var dpExisting = dpRecords?.first ?? DDNSRecord(accountID: dpAccount.id, zone: "example.com",
                                                        recordID: "r1", name: "www", type: "A",
                                                        value: "198.51.100.9", ttl: 600)
        dpExisting.line = "7"
        let dpUpdated = try? await DNSPodProvider().updateRecord(
            account: dpAccount, zone: dpZone, record: dpExisting,
            value: "203.0.113.12", ttl: 900, credential: dpCred, http: dpHTTP)
        checkEqual("DNSPod 更新值", "203.0.113.12", dpUpdated?.value)
        let dpUpdateFields = formFields(dpHTTP.lastRequest)
        checkEqual("DNSPod 更新 record_id", "r1", dpUpdateFields["record_id"])
        checkEqual("DNSPod 更新沿用线路", "7", dpUpdateFields["record_line_id"])
        checkEqual("DNSPod 更新 Action", "https://dnsapi.cn/Record.Modify",
                   dpHTTP.lastRequest?.url.absoluteString)

        dpHTTP.drain()
        dpHTTP.enqueue(json: ["status": ["code": "0", "message": "bad token"]])
        let dpError = await catchError {
            _ = try await DNSPodProvider().listZones(account: dpAccount,
                                                     credential: dpCred, http: dpHTTP)
        }
        check("DNSPod HTTP 200 但 code 不是 1 要报错",
              (dpError?.localizedDescription ?? "").contains("bad token"),
              dpError?.localizedDescription ?? "")
        check("DNSPod 错误不含 Token",
              !(dpError?.localizedDescription ?? "").contains("dp-token-secret"))

        // ------------------------------------------------------ 阿里云
        print("\n== 阿里云 DNS ==")
        checkEqual("阿里云 percentEncode 规范",
                   "a%20b%2Ac~d%2F%C3%A9",
                   DDNSEncoding.percentEncode("a b*c~d/é"))
        let sigParams: [String: String] = [
            "AccessKeyId": "testid",
            "Action": "DescribeDomains",
            "Format": "JSON",
            "SignatureMethod": "HMAC-SHA1",
            "SignatureNonce": "fixed-nonce",
            "SignatureVersion": "1.0",
            "Timestamp": "2026-12-16T12:00:00Z",
            "Version": "2015-01-09",
            "PageNumber": "1",
            "PageSize": "100",
        ]
        let canonical = AliyunDDNSProvider.canonicalQuery(sigParams)
        check("阿里云 canonical 排序",
              canonical.hasPrefix("AccessKeyId=testid&Action=DescribeDomains&Format=JSON"),
              canonical)
        checkEqual("阿里云签名（独立 HMAC-SHA1 参考值）",
                   "9siQa0h6AoIiK2Xv+3v9DZHr9kM=",
                   AliyunDDNSProvider.signature(params: sigParams, method: "POST",
                                                accessKeySecret: "test-secret"))

        let aliHTTP = MockDDNSHTTPClient()
        let aliAccount = DDNSAccount(name: "阿里云", provider: .aliyun)
        let aliCred = DDNSCredential(primary: "ak-test", secondary: "sk-super-secret")
        aliHTTP.enqueue(json: [
            "RequestId": "req-1", "TotalCount": 1, "PageNumber": 1, "PageSize": 100,
            "Domains": ["Domain": [["DomainName": "Example.com"]]],
        ])
        let aliZones = try? await AliyunDDNSProvider().listZones(
            account: aliAccount, credential: aliCred, http: aliHTTP)
        checkEqual("阿里云列出区域", ["example.com"], aliZones?.map(\.name) ?? [])
        let aliReq = aliHTTP.lastRequest
        checkEqual("阿里云方法是 POST", "POST", aliReq?.method)
        checkEqual("阿里云端点", "https://alidns.aliyuncs.com/", aliReq?.url.absoluteString)
        let aliFields = formFields(aliReq)
        checkEqual("阿里云 Action", "DescribeDomains", aliFields["Action"])
        checkEqual("阿里云 Version", "2015-01-09", aliFields["Version"])
        checkEqual("阿里云 AccessKeyId", "ak-test", aliFields["AccessKeyId"])
        check("阿里云请求带 Signature", !(aliFields["Signature"] ?? "").isEmpty)
        check("阿里云请求带 SignatureNonce", !(aliFields["SignatureNonce"] ?? "").isEmpty)
        check("阿里云请求体不含 AccessKey Secret",
              !bodyText(aliReq).contains("sk-super-secret"))
        var unsigned = aliFields
        unsigned.removeValue(forKey: "Signature")
        let expectedSig = AliyunDDNSProvider.signature(params: unsigned, method: "POST",
                                                         accessKeySecret: "sk-super-secret")
        checkEqual("阿里云请求签名可复算", expectedSig, aliFields["Signature"])

        aliHTTP.drain()
        aliHTTP.enqueue(json: [
            "RequestId": "req-2", "TotalCount": 2, "PageNumber": 1, "PageSize": 500,
            "DomainRecords": ["Record": [
                ["RecordId": "r1", "RR": "www", "Type": "A", "Value": "198.51.100.20",
                 "TTL": 600, "Line": "default", "Status": "ENABLE"],
                ["RecordId": "r2", "RR": "@", "Type": "A", "Value": "198.51.100.21",
                 "TTL": 600, "Line": "default", "Status": "DISABLE"],
            ]],
        ])
        let aliZone = DDNSZone(accountID: aliAccount.id, id: "example.com", name: "example.com")
        let aliRecords = try? await AliyunDDNSProvider().listRecords(
            account: aliAccount, zone: aliZone, credential: aliCred, http: aliHTTP)
        checkEqual("阿里云记录数", 2, aliRecords?.count)
        checkEqual("阿里云记录值", "198.51.100.20", aliRecords?.first?.value)
        checkEqual("阿里云根记录 @", "@", aliRecords?.last?.name)
        checkEqual("阿里云 DISABLE 映射为未启用", false, aliRecords?.last?.enabled)
        checkEqual("阿里云记录线路", "default", aliRecords?.first?.line)
        let aliListFields = formFields(aliHTTP.lastRequest)
        checkEqual("阿里云列表传 DomainName", "example.com", aliListFields["DomainName"])
        checkEqual("阿里云列表分页", "500", aliListFields["PageSize"])

        aliHTTP.drain()
        aliHTTP.enqueue(json: ["RequestId": "req-3", "RecordId": "r3"])
        let aliCreated = try? await AliyunDDNSProvider().createRecord(
            account: aliAccount, zone: aliZone, name: "home", type: "AAAA",
            value: "2001:db8::3", ttl: 600, credential: aliCred, http: aliHTTP)
        checkEqual("阿里云创建返回 RecordId", "r3", aliCreated?.recordID)
        let aliCreateFields = formFields(aliHTTP.lastRequest)
        checkEqual("阿里云创建 Action", "AddDomainRecord", aliCreateFields["Action"])
        checkEqual("阿里云创建 RR", "home", aliCreateFields["RR"])
        checkEqual("阿里云创建 Type", "AAAA", aliCreateFields["Type"])
        checkEqual("阿里云创建 Value", "2001:db8::3", aliCreateFields["Value"])

        aliHTTP.drain()
        aliHTTP.enqueue(json: ["RequestId": "req-4", "RecordId": "r1"])
        var aliExisting = aliRecords?.first ?? DDNSRecord(
            accountID: aliAccount.id, zone: "example.com", recordID: "r1",
            name: "www", type: "A", value: "198.51.100.20", ttl: 600, line: "default")
        aliExisting.line = "default"
        let aliUpdated = try? await AliyunDDNSProvider().updateRecord(
            account: aliAccount, zone: aliZone, record: aliExisting,
            value: "203.0.113.30", ttl: 300, credential: aliCred, http: aliHTTP)
        checkEqual("阿里云更新值", "203.0.113.30", aliUpdated?.value)
        let aliUpdateFields = formFields(aliHTTP.lastRequest)
        checkEqual("阿里云更新 Action", "UpdateDomainRecord", aliUpdateFields["Action"])
        checkEqual("阿里云更新 RecordId", "r1", aliUpdateFields["RecordId"])
        checkEqual("阿里云更新 RR", "www", aliUpdateFields["RR"])
        checkEqual("阿里云更新 Line", "default", aliUpdateFields["Line"])
        checkEqual("阿里云更新 Value", "203.0.113.30", aliUpdateFields["Value"])

        aliHTTP.drain()
        aliHTTP.enqueue(json: ["RequestId": "req-5",
                               "Code": "InvalidAccessKeyId.NotFound",
                               "Message": "Specified access key is not found."],
                        status: 404)
        let aliError = await catchError {
            _ = try await AliyunDDNSProvider().listZones(
                account: aliAccount, credential: aliCred, http: aliHTTP)
        }
        let aliErrorText = aliError?.localizedDescription ?? ""
        check("阿里云错误带 Code 与 Message",
              aliErrorText.contains("InvalidAccessKeyId.NotFound")
                && aliErrorText.contains("Specified access key is not found."),
              aliErrorText)
        check("阿里云错误不含 Secret", !aliErrorText.contains("sk-super-secret"))

        // ------------------------------------------------------ 存档与凭据存储
        print("\n== 存档与凭据存储 ==")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepsleep-ddns-test-\(UUID().uuidString)",
                                    isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistence = DDNSPersistence(directory: tempDir)
        let archiveAccount = DDNSAccount(name: "主账户", provider: .cloudflare,
                                         createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let rule = DDNSRule(id: UUID(), accountID: archiveAccount.id, zone: "example.com",
                            name: "home", ipv4Enabled: true, ipv6Enabled: true,
                            ttl: 600, intervalSeconds: 300,
                            createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        let archive = DDNSArchive(savedAt: Date(timeIntervalSince1970: 1_700_000_000),
                                  accounts: [archiveAccount], rules: [rule],
                                  ruleStates: [rule.id.uuidString:
                                                DDNSRuleState(lastCheckedAt: Date(timeIntervalSince1970: 1_700_000_100),
                                                              lastIPv4: "203.0.113.1",
                                                              lastAction: "ok")])
        check("写入存档成功", persistence.save(archive))
        let loaded = persistence.load()
        checkEqual("存档往返账户", [archiveAccount], loaded?.accounts ?? [])
        checkEqual("存档往返规则", [rule], loaded?.rules ?? [])
        checkEqual("存档往返状态", "203.0.113.1",
                   loaded?.ruleStates[rule.id.uuidString]?.lastIPv4)
        let archiveText = (try? String(contentsOf: persistence.fileURL, encoding: .utf8)) ?? ""
        check("存档 JSON 不含凭据明文", !archiveText.contains(secretToken))
        check("存档 JSON 不含账户 Secret", !archiveText.contains("sk-super-secret"))

        // 损坏的存档要隔离，不能静默覆盖。
        try? Data("{broken".utf8).write(to: persistence.fileURL)
        let loadedBroken: DDNSArchive? = persistence.load()
        checkEqual("损坏存档读取返回 nil", nil, loadedBroken)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: tempDir.path)) ?? []
        check("损坏存档已留副本",
              files.contains { $0.hasPrefix("ddns.json.broken-decode-") }, "\(files)")

        let memoryStore = DDNSMemoryStore()
        memoryStore.failNextSave = true
        check("内存存档可模拟失败", !memoryStore.save(archive))
        check("失败后存档仍为空", memoryStore.load() == nil)
        check("正常保存成功", memoryStore.save(archive))
        checkEqual("保存计数", 1, memoryStore.saveCount)

        let legacy = try? JSONDecoder().decode(DDNSArchive.self, from: Data("{}".utf8))
        check("旧版/空存档字段有默认值", legacy?.accounts.isEmpty == true && legacy?.rules.isEmpty == true)

        let credStore = DDNSMemoryCredentialStore()
        try? credStore.save(DDNSCredential(primary: "token-1"), for: account.id)
        checkEqual("内存凭据存储可读回", "token-1",
                   (try? credStore.load(for: account.id))?.primary ?? "")
        checkEqual("内存凭据保存计数", 1, credStore.saveCount)
        credStore.failNextSave = true
        let saveFailed = await catchError {
            try credStore.save(DDNSCredential(primary: "token-2"), for: account.id)
        }
        check("内存凭据可模拟保存失败", saveFailed != nil)
        checkEqual("保存失败不改旧凭据", "token-1",
                   (try? credStore.load(for: account.id))?.primary ?? "")
        try? credStore.delete(for: account.id)
        let deletedCredential = try? credStore.load(for: account.id)
        check("删除后读不到凭据", deletedCredential == nil)
        checkEqual("凭据删除计数", 1, credStore.deleteCount)

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
