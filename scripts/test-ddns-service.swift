//
//  test-ddns-service.swift
//  DeepSleep 回归测试
//
//  DDNS 服务层：账户与凭据存储、DNS 条目刷新、规则校验、
//  IPv4 / IPv6 自动同步（创建/更新/缓存/失败保留）、周期到期判断、
//  批量同步共享公网 IP 查询、存档往返。
//
//  全部依赖注入：假的 DNS 服务商适配器、假公网 IP、内存 Keychain、
//  内存存档、可控时钟。**不联网、不碰真实钥匙串、不写用户配置。**
//

import Foundation

// MARK: - 测试替身

/// 可控时钟。所有日期从 2026-12-16 12:00:00 UTC 起算。
final class DDNSTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init() {
        current = Date(timeIntervalSince1970: 1_797_422_400)
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

final class FakeIPProvider: @unchecked Sendable {
    enum Stored {
        case success(String)
        case failure(String)
    }

    private let lock = NSLock()
    private var results: [DDNSAddressFamily: Stored] = [:]
    private var record: [DDNSAddressFamily] = []

    func set(_ family: DDNSAddressFamily, address: String) {
        lock.lock()
        results[family] = .success(address)
        lock.unlock()
    }

    func fail(_ family: DDNSAddressFamily, message: String) {
        lock.lock()
        results[family] = .failure(message)
        lock.unlock()
    }

    func fetch(_ family: DDNSAddressFamily) async throws -> String {
        lock.lock()
        record.append(family)
        let result = results[family]
        lock.unlock()
        switch result {
        case .success(let address):
            return address
        case .failure(let message):
            throw DDNSIPFetchError.allSourcesFailed(family: family, reason: message)
        case .none:
            throw DDNSIPFetchError.allSourcesFailed(family: family, reason: "未配置")
        }
    }

    var calls: [DDNSAddressFamily] {
        lock.lock()
        defer { lock.unlock() }
        return record
    }

    func resetCalls() {
        lock.lock()
        record.removeAll()
        lock.unlock()
    }
}

final class FakeDDNSProvider: DDNSProviderAPI, @unchecked Sendable {

    private let lock = NSLock()
    private var zoneStore: [DDNSZone] = []
    private var recordStore: [String: [DDNSRecord]] = [:]
    private var calls: [String] = []
    private var failZoneList: String?
    private var failRecordListZone: String?
    private var failCreate: String?
    private var failUpdate: String?
    private var nextID = 100

    func configureZones(_ zones: [DDNSZone]) {
        lock.lock()
        zoneStore = zones
        lock.unlock()
    }

    func configureRecords(_ records: [DDNSRecord], zone: String) {
        lock.lock()
        recordStore[zone] = records
        lock.unlock()
    }

    func setFailures(zones: String? = nil,
                     recordsZone: String? = nil,
                     create: String? = nil,
                     update: String? = nil) {
        lock.lock()
        failZoneList = zones
        failRecordListZone = recordsZone
        failCreate = create
        failUpdate = update
        lock.unlock()
    }

    private func appendCall(_ call: String) {
        lock.lock()
        calls.append(call)
        lock.unlock()
    }

    var recordedCalls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    var storedRecordCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordStore.values.reduce(0) { $0 + $1.count }
    }

    func record(zone: String, name: String, type: String) -> DDNSRecord? {
        lock.lock()
        defer { lock.unlock() }
        return recordStore[zone]?.first {
            $0.name.lowercased() == name.lowercased() && $0.type == type
        }
    }

    func listZones(account: DDNSAccount,
                   credential: DDNSCredential,
                   http: DDNSHTTPClient) async throws -> [DDNSZone] {
        appendCall("listZones:\(account.id.uuidString)")
        lock.lock()
        defer { lock.unlock() }
        if let failZoneList { throw DDNSProviderError.message(failZoneList) }
        return zoneStore
    }

    func listRecords(account: DDNSAccount,
                     zone: DDNSZone,
                     credential: DDNSCredential,
                     http: DDNSHTTPClient) async throws -> [DDNSRecord] {
        appendCall("listRecords:\(zone.name)")
        lock.lock()
        defer { lock.unlock() }
        if let failRecordListZone, failRecordListZone == zone.name {
            throw DDNSProviderError.message("列出记录失败")
        }
        return recordStore[zone.name] ?? []
    }

    func createRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      name: String,
                      type: String,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        appendCall("create:\(zone.name):\(name):\(type):\(value):\(ttl)")
        lock.lock()
        defer { lock.unlock() }
        if let failCreate { throw DDNSProviderError.message(failCreate) }
        nextID += 1
        let record = DDNSRecord(accountID: account.id,
                                zone: zone.name,
                                recordID: "new-\(nextID)",
                                name: name,
                                type: type,
                                value: value,
                                ttl: ttl)
        recordStore[zone.name, default: []].append(record)
        return record
    }

    func updateRecord(account: DDNSAccount,
                      zone: DDNSZone,
                      record: DDNSRecord,
                      value: String,
                      ttl: Int,
                      credential: DDNSCredential,
                      http: DDNSHTTPClient) async throws -> DDNSRecord {
        appendCall("update:\(zone.name):\(record.name):\(record.type):\(value):\(ttl)")
        lock.lock()
        defer { lock.unlock() }
        if let failUpdate { throw DDNSProviderError.message(failUpdate) }
        var updated = record
        updated.value = value
        updated.ttl = ttl
        var list = recordStore[zone.name] ?? []
        if let index = list.firstIndex(where: { $0.recordID == record.recordID }) {
            list[index] = updated
        } else {
            list.append(updated)
        }
        recordStore[zone.name] = list
        return updated
    }
}

/// 服务层测试用不到真实 HTTP（服务商适配器是假的），只提供满足协议的占位。
struct NoopDDNSHTTPClient: DDNSHTTPClient {
    func send(_ request: DDNSHTTPRequest) async throws -> DDNSHTTPResponse {
        DDNSHTTPResponse(statusCode: 599, body: Data())
    }
}

// MARK: - 测试入口

@main
struct DDNSServiceTests {

    @MainActor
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

        let clock = DDNSTestClock()
        let http = NoopDDNSHTTPClient()
        let credentials = DDNSMemoryCredentialStore()
        let store = DDNSMemoryStore()
        let ip = FakeIPProvider()
        let fake = FakeDDNSProvider()

        let service = DDNSService(
            http: http,
            credentialStore: credentials,
            store: store,
            publicIPProvider: { family in try await ip.fetch(family) },
            providerFactory: { _ in fake },
            now: { clock.now },
            sleeper: { _ in },
            loopInterval: 1)

        // ------------------------------------------------------ 账户与凭据
        print("== 账户与凭据 ==")
        let emptyAdd = service.addAccount(name: "主账户", provider: .cloudflare,
                                          credential: DDNSCredential(primary: "   "))
        check("空 Token 不能添加账户", emptyAdd.contains(.emptyPrimaryCredential))
        checkEqual("校验失败不保存凭据", 0, credentials.saveCount)
        checkEqual("校验失败不写存档", 0, store.saveCount)
        checkEqual("校验失败不添加账户", 0, service.accounts.count)

        let addErrors = service.addAccount(
            name: " 我的域名 ",
            provider: .cloudflare,
            credential: DDNSCredential(primary: " cf-secret-token "))
        checkEqual("合法账户保存成功", [], addErrors)
        checkEqual("账户名去空白", "我的域名", service.accounts.first?.name)
        guard let account = service.accounts.first else {
            print("账户未创建，后续测试终止")
            exit(1)
        }
        checkEqual("凭据存入凭据存储", "cf-secret-token",
                   (try? credentials.load(for: account.id))?.primary ?? "")
        checkEqual("凭据只保存一次", 1, credentials.saveCount)
        check("存档 JSON 不含凭据明文",
              !((try? JSONEncoder().encode(store.archive)) ?? Data()).isEmpty
                && !String(decoding: (try? JSONEncoder().encode(store.archive)) ?? Data(),
                           as: UTF8.self).contains("cf-secret-token"))
        checkEqual("账户落盘", 1, store.load()?.accounts.count)

        credentials.failNextSave = true
        let failedAdd = service.addAccount(name: "失败账户", provider: .digitalOcean,
                                           credential: DDNSCredential(primary: "do-token"))
        check("凭据保存失败时账户添加失败",
              failedAdd.contains { if case .credentialStoreFailed = $0 { return true } else { return false } })
        checkEqual("凭据保存失败不新增账户", 1, service.accounts.count)
        checkEqual("凭据保存失败不会泄露 Token 到错误文案",
                   false,
                   failedAdd.contains { $0.message.contains("do-token") })

        let badUpdate = service.updateAccount(
            id: account.id, name: "改名",
            credential: DDNSCredential(primary: ""))
        check("更新时空凭据被拒绝", badUpdate.contains(.emptyPrimaryCredential))
        checkEqual("更新校验失败不改名称", "我的域名", service.accounts.first?.name)
        checkEqual("更新校验失败不改已存凭据", "cf-secret-token",
                   (try? credentials.load(for: account.id))?.primary ?? "")

        let renamed = service.updateAccount(id: account.id, name: "家里", credential: nil)
        checkEqual("只改名称成功", [], renamed)
        checkEqual("名称为新值", "家里", service.accounts.first?.name)
        checkEqual("不改凭据时凭据保留", "cf-secret-token",
                   (try? credentials.load(for: account.id))?.primary ?? "")

        let rotated = service.updateAccount(
            id: account.id, name: "家里", credential: DDNSCredential(primary: "cf-rotated"))
        checkEqual("替换凭据成功", [], rotated)
        checkEqual("凭据已替换", "cf-rotated",
                   (try? credentials.load(for: account.id))?.primary ?? "")
        checkEqual("替换凭据只增加一次 save", 2, credentials.saveCount)

        // ------------------------------------------------------ 刷新 DNS 条目
        print("\n== 刷新 DNS 条目 ==")
        let zoneA = DDNSZone(accountID: account.id, id: "z1", name: "example.com")
        let zoneB = DDNSZone(accountID: account.id, id: "z2", name: "example.org")
        fake.configureZones([zoneA, zoneB])
        fake.configureRecords([
            DDNSRecord(accountID: account.id, zone: "example.com", recordID: "r1",
                       name: "www", type: "A", value: "198.51.100.1", ttl: 600),
            DDNSRecord(accountID: account.id, zone: "example.com", recordID: "r2",
                       name: "@", type: "A", value: "198.51.100.2", ttl: 600),
        ], zone: "example.com")
        fake.configureRecords([
            DDNSRecord(accountID: account.id, zone: "example.org", recordID: "r3",
                       name: "home", type: "AAAA", value: "2001:db8::1", ttl: 600),
        ], zone: "example.org")

        await service.refreshRecords()
        checkEqual("刷新后列出全部记录", 3, service.records.count)
        checkEqual("刷新后缓存两个区域", 2, service.zones.count)
        check("刷新调用了两个区域的 listRecords",
              fake.recordedCalls.contains("listRecords:example.com")
                && fake.recordedCalls.contains("listRecords:example.org"))
        check("刷新无账户错误", service.accountErrors.isEmpty)
        // 条目是聚合的：按 zone 替换，不留下旧值。
        let beforeRefreshRecords = service.records
        fake.setFailures(recordsZone: "example.com")
        await service.refreshRecords(accountID: account.id)
        checkEqual("某个区域失败时保留该账户已有条目", 3, service.records.count)
        check("区域失败写入账户错误",
              service.accountErrors[account.id]?.contains("列出记录失败") == true)
        fake.setFailures()

        // 新区域出现后刷新能补上
        let zoneC = DDNSZone(accountID: account.id, id: "z3", name: "new.example")
        fake.configureZones([zoneA, zoneB, zoneC])
        fake.configureRecords([
            DDNSRecord(accountID: account.id, zone: "new.example", recordID: "r4",
                       name: "api", type: "A", value: "203.0.113.4", ttl: 300),
        ], zone: "new.example")
        await service.refreshRecords(accountID: account.id)
        checkEqual("新区域刷新后加入缓存", 4, service.records.count)
        check("刷新成功后清掉旧账户错误", service.accountErrors[account.id] == nil)
        checkEqual("旧条目仍在", beforeRefreshRecords.count + 1, service.records.count)

        // ------------------------------------------------------ 规则校验
        print("\n== 规则校验 ==")
        let rule = DDNSRule(accountID: account.id, zone: "Example.COM.",
                            name: " HOME ", ipv4Enabled: true, ipv6Enabled: false,
                            ttl: 600, intervalSeconds: 300)
        let addRuleErrors = service.addRule(rule)
        checkEqual("合法规则添加成功", [], addRuleErrors)
        guard let savedRule = service.rules.first(where: { $0.id == rule.id }) else {
            print("规则未创建，后续测试终止")
            exit(1)
        }
        checkEqual("规则 zone 归一化", "example.com", savedRule.zone)
        checkEqual("规则 name 归一化", "home", savedRule.name)
        checkEqual("规则 fqdn", "home.example.com", savedRule.fqdn)

        let duplicate = service.addRule(DDNSRule(
            id: UUID(), accountID: account.id, zone: "EXAMPLE.com",
            name: "home", ipv4Enabled: false, ipv6Enabled: true))
        check("相同域名的重复规则被拒绝", duplicate.contains(.duplicateRule))
        checkEqual("重复规则未加入", 1, service.rules.count)

        let badRule = service.addRule(DDNSRule(
            id: UUID(), accountID: account.id, zone: "example.com", name: "bad",
            ipv4Enabled: false, ipv6Enabled: false))
        check("两个地址族都关的规则被拒绝",
              badRule.contains(.noAddressFamilySelected))
        checkEqual("非法规则未加入", 1, service.rules.count)

        // ------------------------------------------------------ 自动同步
        print("\n== 自动同步 ===")
        ip.set(.ipv4, address: "203.0.113.10")
        ip.set(.ipv6, address: "2001:db8::10")
        fake.configureRecords([], zone: "example.com")
        fake.setFailures()
        ip.resetCalls()

        await service.syncRule(id: savedRule.id)
        checkEqual("首次同步只查询 IPv4", [.ipv4], ip.calls)
        check("不存在的记录会被创建",
              fake.record(zone: "example.com", name: "home", type: "A") != nil)
        check("首次同步调用一次 create",
              fake.recordedCalls.filter { $0.hasPrefix("create:") }.count == 1)
        let created = fake.record(zone: "example.com", name: "home", type: "A")
        checkEqual("新记录值", "203.0.113.10", created?.value)
        checkEqual("新记录 TTL", 600, created?.ttl)
        checkEqual("缓存里出现新记录", true,
                   service.records.contains { $0.recordID == created?.recordID })
        var state = service.state(for: savedRule.id)
        checkEqual("状态记录 IPv4", "203.0.113.10", state.lastIPv4 ?? "")
        check("状态记录动作", state.lastAction?.contains("已创建 A home.example.com") == true,
              state.lastAction ?? "")
        check("状态有成功时间", state.lastSuccessAt == clock.now)
        check("状态无错误", state.lastError == nil)

        // 同一 IP 再同步：不应 update/create
        let createCallsBefore = fake.recordedCalls.filter { $0.hasPrefix("create:") }.count
        let updateCallsBefore = fake.recordedCalls.filter { $0.hasPrefix("update:") }.count
        await service.syncRule(id: savedRule.id)
        checkEqual("IP 未变时不重复创建", createCallsBefore,
                   fake.recordedCalls.filter { $0.hasPrefix("create:") }.count)
        checkEqual("IP 未变时不重复更新", updateCallsBefore,
                   fake.recordedCalls.filter { $0.hasPrefix("update:") }.count)
        state = service.state(for: savedRule.id)
        check("状态提示已是最新", state.lastAction?.contains("已是最新") == true,
              state.lastAction ?? "")

        // IP 变化：更新
        ip.set(.ipv4, address: "203.0.113.11")
        await service.syncRule(id: savedRule.id)
        checkEqual("IP 变化后更新记录", "203.0.113.11",
                   fake.record(zone: "example.com", name: "home", type: "A")?.value)
        checkEqual("缓存同步更新", "203.0.113.11",
                   service.records.first { $0.zone == "example.com" && $0.name == "home" }?.value)
        state = service.state(for: savedRule.id)
        check("状态动作是更新", state.lastAction?.contains("已更新 A home.example.com") == true,
              state.lastAction ?? "")

        // 双栈规则
        let dualRule = DDNSRule(accountID: account.id, zone: "example.com",
                                name: "dual", ipv4Enabled: true, ipv6Enabled: true,
                                ttl: 300, intervalSeconds: 300)
        checkEqual("双栈规则添加成功", [], service.addRule(dualRule))
        ip.resetCalls()
        await service.syncRule(id: dualRule.id)
        checkEqual("双栈规则查询 IPv4 与 IPv6", Set(ip.calls), Set([.ipv4, .ipv6]))
        checkEqual("双栈创建 A 记录", "203.0.113.11",
                   fake.record(zone: "example.com", name: "dual", type: "A")?.value)
        checkEqual("双栈创建 AAAA 记录", "2001:db8::10",
                   fake.record(zone: "example.com", name: "dual", type: "AAAA")?.value)
        let dualState = service.state(for: dualRule.id)
        checkEqual("双栈状态 IPv4", "203.0.113.11", dualState.lastIPv4 ?? "")
        checkEqual("双栈状态 IPv6", "2001:db8::10", dualState.lastIPv6 ?? "")
        check("双栈动作含两条创建", (dualState.lastAction ?? "").contains("已创建 AAAA dual.example.com"),
              dualState.lastAction ?? "")

        // 只改 IPv6：A 不动，AAAA 更新
        let dualAUpdatesBefore = fake.recordedCalls.filter {
            $0.hasPrefix("update:example.com:dual:A:")
        }.count
        ip.set(.ipv6, address: "2001:db8::11")
        await service.syncRule(id: dualRule.id)
        checkEqual("A 未变不更新", dualAUpdatesBefore,
                   fake.recordedCalls.filter { $0.hasPrefix("update:example.com:dual:A:") }.count)
        checkEqual("AAAA 已更新", "2001:db8::11",
                   fake.record(zone: "example.com", name: "dual", type: "AAAA")?.value)

        // IPv6 获取失败：A 照常，AAAA 不动并报错
        let v6FailRule = DDNSRule(accountID: account.id, zone: "example.com",
                                  name: "v6fail", ipv4Enabled: true, ipv6Enabled: true,
                                  ttl: 600, intervalSeconds: 300)
        checkEqual("IPv6 失败用例规则添加成功", [], service.addRule(v6FailRule))
        ip.fail(.ipv6, message: "没有 IPv6 出口")
        await service.syncRule(id: v6FailRule.id)
        checkEqual("IPv6 失败仍更新 IPv4", "203.0.113.11",
                   fake.record(zone: "example.com", name: "v6fail", type: "A")?.value)
        checkEqual("IPv6 失败不创建 AAAA", nil,
                   fake.record(zone: "example.com", name: "v6fail", type: "AAAA")?.value)
        let v6FailState = service.state(for: v6FailRule.id)
        check("错误记录 IPv6 获取失败",
              v6FailState.lastError?.contains("IPv6") == true,
              v6FailState.lastError ?? "")
        check("部分成功不标记 lastSuccessAt", v6FailState.lastSuccessAt == nil)
        checkEqual("状态仍记录已拿到的 IPv4", "203.0.113.11", v6FailState.lastIPv4 ?? "")

        // 服务商创建失败
        let failingRule = DDNSRule(accountID: account.id, zone: "example.com",
                                   name: "failing", ipv4Enabled: true, ipv6Enabled: false)
        checkEqual("创建失败用例规则添加成功", [], service.addRule(failingRule))
        ip.set(.ipv4, address: "203.0.113.11")
        fake.setFailures(create: "配额不足")
        await service.syncRule(id: failingRule.id)
        let failingState = service.state(for: failingRule.id)
        check("服务商创建失败写入状态错误",
              failingState.lastError?.contains("配额不足") == true,
              failingState.lastError ?? "")
        check("创建失败不标记成功", failingState.lastSuccessAt == nil)
        check("创建失败无缓存记录", !service.records.contains { $0.name == "failing" })
        fake.setFailures()

        // 凭据被删：同步报错但不调用服务商
        let credentiallessRule = DDNSRule(accountID: account.id, zone: "example.com",
                                          name: "nocred", ipv4Enabled: true, ipv6Enabled: false)
        checkEqual("无凭据用例规则添加成功", [], service.addRule(credentiallessRule))
        try? credentials.delete(for: account.id)
        let listCallsBefore = fake.recordedCalls.filter { $0.hasPrefix("listRecords") }.count
        await service.syncRule(id: credentiallessRule.id)
        let noCredState = service.state(for: credentiallessRule.id)
        check("缺少凭据报错",
              noCredState.lastError?.contains("凭据") == true,
              noCredState.lastError ?? "")
        checkEqual("缺少凭据时不调用服务商", listCallsBefore,
                   fake.recordedCalls.filter { $0.hasPrefix("listRecords") }.count)
        try? credentials.save(DDNSCredential(primary: "cf-rotated"), for: account.id)

        // ------------------------------------------------------ 到期与批量
        print("\n== 到期判断与批量同步 ==")
        // 前面同步用例的规则会按 300 秒到期，先全部停用，只留下两条到期用例。
        for existing in service.rules {
            service.setRuleEnabled(id: existing.id, enabled: false)
        }
        let dueA = DDNSRule(accountID: account.id, zone: "example.com",
                            name: "duea", ipv4Enabled: true, ipv6Enabled: false,
                            ttl: 600, intervalSeconds: 300)
        let dueB = DDNSRule(accountID: account.id, zone: "example.com",
                            name: "dueb", ipv4Enabled: true, ipv6Enabled: false,
                            ttl: 600, intervalSeconds: 600)
        checkEqual("到期用例规则添加", [], service.addRule(dueA))
        checkEqual("到期用例规则添加 2", [], service.addRule(dueB))
        ip.set(.ipv4, address: "203.0.113.20")
        ip.resetCalls()
        fake.configureRecords([], zone: "example.com")

        // 停用规则不参与周期同步；其余从未同步过的到期规则照常跑
        service.setRuleEnabled(id: dueA.id, enabled: false)
        await service.syncDueRules()
        checkEqual("停用规则不参与周期同步", nil,
                   service.state(for: dueA.id).lastCheckedAt)
        check("停用规则不创建记录",
              fake.record(zone: "example.com", name: "duea", type: "A") == nil)
        check("未同步过的 dueB 会被周期同步",
              service.state(for: dueB.id).lastCheckedAt != nil)

        // 推进 10 秒，启用 dueA：只有 dueA 到期（dueB 刚检查过）
        clock.advance(10)
        service.setRuleEnabled(id: dueA.id, enabled: true)
        ip.resetCalls()
        await service.syncDueRules()
        check("启用后的 dueA 会被周期同步",
              service.state(for: dueA.id).lastCheckedAt != nil)
        checkEqual("dueB 未到间隔不重复同步", 1, ip.calls.count)
        checkEqual("dueA 创建记录", "203.0.113.20",
                   fake.record(zone: "example.com", name: "duea", type: "A")?.value)

        let checkedAt = clock.now
        clock.advance(299)
        ip.resetCalls()
        await service.syncDueRules()
        checkEqual("未到同步间隔不重复同步", 0, ip.calls.count)
        checkEqual("lastCheckedAt 保持", checkedAt,
                   service.state(for: dueA.id).lastCheckedAt ?? Date.distantPast)
        clock.advance(2)
        await service.syncDueRules()
        checkEqual("超过同步间隔重新同步", [.ipv4], ip.calls)
        check("新的 lastCheckedAt 更新",
              (service.state(for: dueA.id).lastCheckedAt ?? Date.distantPast) > checkedAt)

        // syncAllRules 忽略间隔，仍共享 IP 查询
        clock.advance(1)
        ip.resetCalls()
        await service.syncAllRules()
        checkEqual("手动全部同步共享一次 IP 查询", [.ipv4], ip.calls)

        // ------------------------------------------------------ 存档往返
        print("\n== 存档与重新加载 ==")
        check("存档里有账户", store.load()?.accounts.count == 1)
        check("存档里有规则", (store.load()?.rules.count ?? 0) >= 5)
        check("存档里有规则状态",
              store.load()?.ruleStates[dueA.id.uuidString] != nil)
        let archiveData = (try? JSONEncoder().encode(store.load())) ?? Data()
        let archiveText = String(decoding: archiveData, as: UTF8.self)
        check("存档不含凭据明文", !archiveText.contains("cf-rotated"))

        let reloaded = DDNSService(
            http: http,
            credentialStore: credentials,
            store: store,
            publicIPProvider: { family in try await ip.fetch(family) },
            providerFactory: { _ in fake },
            now: { clock.now },
            sleeper: { _ in },
            loopInterval: 1)
        reloaded.loadIfNeeded()
        checkEqual("重新加载账户", service.accounts, reloaded.accounts)
        checkEqual("重新加载规则", service.rules, reloaded.rules)
        checkEqual("重新加载规则状态", service.state(for: dueA.id).lastIPv4,
                   reloaded.state(for: dueA.id).lastIPv4)
        checkEqual("重新加载不触发记录列表", [], reloaded.records)

        // 保存失败要让服务暴露 lastError，而不是静默丢掉配置
        store.failNextSave = true
        let failSaveRule = DDNSRule(accountID: account.id, zone: "example.com",
                                    name: "savefail", ipv4Enabled: true, ipv6Enabled: false)
        checkEqual("保存失败时规则仍在内存", [], reloaded.addRule(failSaveRule))
        check("保存失败暴露 lastError",
              reloaded.lastError?.contains("保存失败") == true,
              reloaded.lastError ?? "")

        // 删除账户连带删除凭据、规则、记录
        let deleteCountBefore = credentials.deleteCount
        let removed = service.removeAccount(id: account.id)
        check("删除账户成功", removed)
        checkEqual("删除账户删除凭据", deleteCountBefore + 1, credentials.deleteCount)
        checkEqual("删除账户清空账户", 0, service.accounts.count)
        checkEqual("删除账户清空规则", 0, service.rules.count)
        checkEqual("删除账户清空记录", 0, service.records.count)
        checkEqual("删除账户清空缓存区域", 0, service.zones.count)
        check("删除账户后凭据不可读",
              (try? credentials.load(for: account.id)) == nil)

        // 启动/停止循环（不真的等 1 秒，只验证状态切换）
        let idleService = DDNSService(
            http: http,
            credentialStore: DDNSMemoryCredentialStore(),
            store: DDNSMemoryStore(),
            publicIPProvider: { family in try await ip.fetch(family) },
            providerFactory: { _ in fake },
            now: { clock.now },
            sleeper: { seconds in
                try? await Task.sleep(nanoseconds: UInt64(max(0.01, seconds) * 1_000_000_000))
            },
            loopInterval: 5)
        idleService.start()
        check("start 后 isRunning 为 true", idleService.isRunning)
        idleService.stop()
        check("stop 后 isRunning 为 false", !idleService.isRunning)

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
