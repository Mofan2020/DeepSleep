//
//  DDNSService.swift
//  Deep Sleep
//
//  DDNS 工具的服务层：服务商账户（凭据在 Keychain）、DNS 条目列表、
//  规则增删改、公网 IP 查询、记录创建/更新与周期同步。
//
//  ## 自动确保有效
//
//  应用启动时 `shared.start()` 起一个常驻循环；每 `loopInterval` 秒检查
//  哪些规则到了各自的 `intervalSeconds`：
//     1. 按规则开启的地址族查本机公网 IPv4 / IPv6（一次批量查询，多规则共享）；
//     2. 向服务商列出该区域的记录；
//     3. find 目标主机名的 A / AAAA 记录：
//          - 值或 TTL 不一致 → 更新；
//          - 没有记录 → 创建；
//          - 已经一致 → 不动；
//     4. 把最近结果写进 `ruleStates`（界面显示、并用于下次到期判断）。
//  循环只处理 `isEnabled == true` 的规则；失败的规则照样记 `lastCheckedAt`，
//  避免每 15 秒打一次失败请求，手动「立即同步」不受间隔限制。
//
//  ## 测试注入
//
//  HTTP、凭据存储、配置存储、公网 IP provider、服务商适配器工厂、时钟
//  全都从 init 注入；测试不联网、不碰钥匙串、不写用户配置。
//

import Foundation
import Combine

public typealias DDNSProviderFactory = @Sendable (DDNSProviderKind) -> any DDNSProviderAPI

@MainActor
public final class DDNSService: ObservableObject {

    // MARK: 共享实例

    public static let shared = DDNSService(
        http: DDNSURLSessionHTTPClient(),
        credentialStore: DDNSKeychainStore(),
        store: DDNSPersistence(),
        publicIPProvider: DDNSDefaultPublicIPFetcher.defaultProvider,
        providerFactory: { DDNSProviders.api(for: $0) })

    // MARK: 发布状态

    @Published public private(set) var accounts: [DDNSAccount] = []
    @Published public private(set) var rules: [DDNSRule] = []
    @Published public private(set) var ruleStates: [UUID: DDNSRuleState] = [:]
    @Published public private(set) var records: [DDNSRecord] = []
    @Published public private(set) var zones: [DDNSZone] = []
    @Published public private(set) var accountErrors: [UUID: String] = [:]
    @Published public private(set) var refreshingAccountIDs: Set<UUID> = []
    @Published public private(set) var syncingRuleIDs: Set<UUID> = []
    @Published public private(set) var isRunning = false
    @Published public private(set) var isRefreshingRecords = false
    @Published public private(set) var lastError: String?

    // MARK: 依赖

    private let http: any DDNSHTTPClient
    private let credentialStore: any DDNSCredentialStoring
    private let store: any DDNSStoring
    private let publicIPProvider: DDNSIPProvider
    private let providerFactory: DDNSProviderFactory
    private let now: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async -> Void
    private let loopInterval: TimeInterval

    /// 运行日志出口，由应用层接到 SleepController；测试里不设置。
    public var onLog: ((String, Bool) -> Void)?

    private var loaded = false
    private var loopTask: Task<Void, Never>?
    private var zonesCache: [UUID: [DDNSZone]] = [:]
    private var lastPersist = Date.distantPast
    private let persistThrottle: TimeInterval = 5

    // MARK: 初始化

    public init(http: any DDNSHTTPClient = DDNSURLSessionHTTPClient(),
                credentialStore: any DDNSCredentialStoring = DDNSKeychainStore(),
                store: any DDNSStoring = DDNSPersistence(),
                publicIPProvider: @escaping DDNSIPProvider = DDNSDefaultPublicIPFetcher.defaultProvider,
                providerFactory: @escaping DDNSProviderFactory = { DDNSProviders.api(for: $0) },
                now: @escaping @Sendable () -> Date = { Date() },
                sleeper: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                },
                loopInterval: TimeInterval = 15) {
        self.http = http
        self.credentialStore = credentialStore
        self.store = store
        self.publicIPProvider = publicIPProvider
        self.providerFactory = providerFactory
        self.now = now
        self.sleeper = sleeper
        self.loopInterval = loopInterval
    }

    deinit {
        loopTask?.cancel()
    }

    // MARK: 加载与循环

    public func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let archive = store.load() else { return }
        accounts = archive.accounts
        rules = archive.rules
        var states: [UUID: DDNSRuleState] = [:]
        for (key, value) in archive.ruleStates {
            if let id = UUID(uuidString: key) { states[id] = value }
        }
        ruleStates = states
    }

    public func start() {
        loadIfNeeded()
        guard loopTask == nil else { return }
        isRunning = true
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.syncDueRules()
                if Task.isCancelled { break }
                await self.sleeper(self.loopInterval)
            }
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
    }

    // MARK: 账户

    @discardableResult
    public func addAccount(name: String,
                           provider: DDNSProviderKind,
                           credential: DDNSCredential) -> [DDNSValidationError] {
        loadIfNeeded()
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned = cleanedCredential(credential, provider: provider)
        let errors = DDNSValidator.validateAccount(name: trimmedName,
                                                    provider: provider,
                                                    credential: cleaned)
        if !errors.isEmpty { return errors }
        let account = DDNSAccount(name: trimmedName, provider: provider, createdAt: now())
        do {
            try credentialStore.save(cleaned, for: account.id)
        } catch {
            return [.credentialStoreFailed(shortDDNSText(friendlyError(error), limit: 120))]
        }
        accounts.append(account)
        persist(force: true)
        return []
    }

    /// 修改账户名称；`credential` 非空时同时替换 Keychain 里的凭据。
    /// 传 nil 表示保留已保存的凭据。
    @discardableResult
    public func updateAccount(id: UUID,
                              name: String,
                              credential: DDNSCredential?) -> [DDNSValidationError] {
        loadIfNeeded()
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            return [.accountNotFound]
        }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var errors = validateAccountName(trimmedName)
        if errors.isEmpty, let credential {
            let provider = accounts[index].provider
            let cleaned = cleanedCredential(credential, provider: provider)
            errors = DDNSValidator.validateAccount(name: trimmedName,
                                                    provider: provider,
                                                    credential: cleaned)
            if errors.isEmpty {
                do {
                    try credentialStore.save(cleaned, for: id)
                } catch {
                    return [.credentialStoreFailed(shortDDNSText(friendlyError(error), limit: 120))]
                }
            }
        }
        if !errors.isEmpty { return errors }
        accounts[index].name = trimmedName
        persist(force: true)
        return []
    }

    /// 删除账户：同时删除 Keychain 凭据、该账户的规则与缓存。
    /// 钥匙串删除失败时保留账户元数据并返回 false，避免凭据悄悄残留成孤儿。
    @discardableResult
    public func removeAccount(id: UUID) -> Bool {
        loadIfNeeded()
        do {
            try credentialStore.delete(for: id)
        } catch {
            lastError = L10n.f("删除凭据失败：{0}",
                               shortDDNSText(friendlyError(error)))
            return false
        }
        accounts.removeAll { $0.id == id }
        removeRules(where: { $0.accountID == id })
        zonesCache.removeValue(forKey: id)
        zones.removeAll { $0.accountID == id }
        records.removeAll { $0.accountID == id }
        accountErrors.removeValue(forKey: id)
        publishZones()
        persist(force: true)
        return true
    }

    public func credentialExists(for accountID: UUID) -> Bool {
        (try? credentialStore.load(for: accountID)) != nil
    }

    // MARK: 刷新 DNS 条目

    public func refreshRecords(accountID: UUID? = nil) async {
        loadIfNeeded()
        guard !isRefreshingRecords else { return }
        let targets = accounts.filter { accountID == nil || $0.id == accountID }
        guard !targets.isEmpty else { return }
        isRefreshingRecords = true
        refreshingAccountIDs = Set(targets.map(\.id))
        defer {
            isRefreshingRecords = false
            refreshingAccountIDs = []
        }
        var newRecords = records.filter { record in
            !targets.contains { $0.id == record.accountID }
        }
        for account in targets {
            do {
                let credential = try loadCredential(for: account.id)
                let api = providerFactory(account.provider)
                let loadedZones = try await api.listZones(account: account,
                                                          credential: credential,
                                                          http: http)
                zonesCache[account.id] = loadedZones
                publishZones()
                var accountRecords: [DDNSRecord] = []
                for zone in loadedZones {
                    let zoneRecords = try await api.listRecords(account: account,
                                                                zone: zone,
                                                                credential: credential,
                                                                http: http)
                    accountRecords.append(contentsOf: zoneRecords)
                }
                newRecords.append(contentsOf: accountRecords)
                accountErrors.removeValue(forKey: account.id)
            } catch {
                let message = friendlyError(error)
                accountErrors[account.id] = message
                // 失败时保留该账户上次已列出的条目，别把用户看到的列表清空。
                newRecords.append(contentsOf: records.filter { $0.accountID == account.id })
            }
        }
        records = newRecords
        sortRecords()
    }

    // MARK: 规则

    @discardableResult
    public func addRule(_ rule: DDNSRule) -> [DDNSValidationError] {
        loadIfNeeded()
        var cleaned = DDNSValidator.sanitized(rule)
        cleaned.createdAt = now()
        let errors = validateRule(cleaned)
        if !errors.isEmpty { return errors }
        rules.append(cleaned)
        sortRules()
        persist(force: true)
        return []
    }

    @discardableResult
    public func updateRule(_ rule: DDNSRule) -> [DDNSValidationError] {
        loadIfNeeded()
        guard let index = rules.firstIndex(where: { $0.id == rule.id }) else {
            return [.accountNotFound]
        }
        var cleaned = DDNSValidator.sanitized(rule)
        cleaned.createdAt = rules[index].createdAt
        let errors = validateRule(cleaned)
        if !errors.isEmpty { return errors }
        rules[index] = cleaned
        sortRules()
        persist(force: true)
        return []
    }

    public func removeRule(id: UUID) {
        loadIfNeeded()
        rules.removeAll { $0.id == id }
        ruleStates.removeValue(forKey: id)
        persist(force: true)
    }

    public func setRuleEnabled(id: UUID, enabled: Bool) {
        loadIfNeeded()
        guard let index = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[index].isEnabled = enabled
        persist(force: true)
    }

    public func state(for ruleID: UUID) -> DDNSRuleState {
        ruleStates[ruleID] ?? DDNSRuleState()
    }

    // MARK: 同步

    /// 到期的已启用规则跑一轮（常驻循环调用；测试可直接调用）。
    public func syncDueRules() async {
        loadIfNeeded()
        let timestamp = now()
        let due = rules.filter { rule in
            guard rule.isEnabled, !syncingRuleIDs.contains(rule.id) else { return false }
            guard let last = ruleStates[rule.id]?.lastCheckedAt else { return true }
            if last > timestamp { return true } // 系统时钟回拨过，别卡死
            return timestamp.timeIntervalSince(last) >= Double(rule.intervalSeconds)
        }
        await syncRules(due, timestamp: timestamp)
    }

    /// 手动同步一条规则，不受同步间隔限制。
    public func syncRule(id: UUID) async {
        loadIfNeeded()
        guard let rule = rules.first(where: { $0.id == id }) else { return }
        await syncRules([rule], timestamp: now())
    }

    /// 手动同步全部已启用规则。
    public func syncAllRules() async {
        loadIfNeeded()
        let targets = rules.filter(\.isEnabled)
        await syncRules(targets, timestamp: now())
    }

    // MARK: 内部：同步

    private struct IPResolution {
        var value: String?
        var error: String?
    }

    private func syncRules(_ targets: [DDNSRule], timestamp: Date) async {
        let pending = targets.filter { !syncingRuleIDs.contains($0.id) }
        guard !pending.isEmpty else { return }
        // 先占住规则 ID 再开始查 IP：查询公网 IP 期间用户的「立即同步」或
        // 另一轮循环再次点到同一规则时会被挡住，不会对同一域名并发出两套写请求。
        for rule in pending { syncingRuleIDs.insert(rule.id) }
        defer { for rule in pending { syncingRuleIDs.remove(rule.id) } }
        // 一批规则只查一次同族公网 IP，多规则共享。
        var families = Set<DDNSAddressFamily>()
        for rule in pending {
            if rule.ipv4Enabled { families.insert(.ipv4) }
            if rule.ipv6Enabled { families.insert(.ipv6) }
        }
        var ipResults: [DDNSAddressFamily: IPResolution] = [:]
        for family in families {
            ipResults[family] = await resolveIP(family)
        }
        for rule in pending {
            if Task.isCancelled { break }
            guard let current = rules.first(where: { $0.id == rule.id }) else { continue }
            await syncOne(current, timestamp: timestamp, ipResults: ipResults)
        }
    }

    private func resolveIP(_ family: DDNSAddressFamily) async -> IPResolution {
        do {
            let raw = try await publicIPProvider(family)
            guard let address = DDNSIPAddress.validated(raw, family: family) else {
                return IPResolution(value: nil,
                                    error: L10n.f("返回的不是合法 {0} 地址",
                                                  family.displayName))
            }
            return IPResolution(value: address, error: nil)
        } catch {
            return IPResolution(value: nil, error: friendlyError(error))
        }
    }

    private func syncOne(_ rule: DDNSRule,
                         timestamp: Date,
                         ipResults: [DDNSAddressFamily: IPResolution]) async {
        var state = ruleStates[rule.id] ?? DDNSRuleState()
        let previousError = state.lastError
        state.lastCheckedAt = timestamp
        var actions: [String] = []
        var errors: [String] = []
        var changed = false

        func reportFailure(_ message: String) {
            if previousError != message {
                onLog?("DDNS：\(rule.fqdn) 同步失败：\(message)", true)
            }
        }

        guard let account = accounts.first(where: { $0.id == rule.accountID }) else {
            state.lastAction = nil
            state.lastError = DDNSValidationError.accountNotFound.message
            ruleStates[rule.id] = state
            reportFailure(state.lastError ?? "")
            persist()
            return
        }

        do {
            let credential = try loadCredential(for: account.id)
            let api = providerFactory(account.provider)
            guard let zone = try await resolveZone(named: rule.zone,
                                                   account: account,
                                                   credential: credential,
                                                   api: api) else {
                state.lastAction = nil
                state.lastError = L10n.f("服务商账户里找不到域名 {0}", rule.zone)
                ruleStates[rule.id] = state
                reportFailure(state.lastError ?? "")
                persist()
                return
            }
            let zoneRecords = try await api.listRecords(account: account,
                                                        zone: zone,
                                                        credential: credential,
                                                        http: http)
            replaceCachedRecords(accountID: account.id,
                                 zone: zone.name,
                                 with: zoneRecords)

            let families: [(DDNSAddressFamily, Bool)] = [
                (.ipv4, rule.ipv4Enabled),
                (.ipv6, rule.ipv6Enabled),
            ]
            for (family, enabled) in families where enabled {
                let resolution = ipResults[family] ?? IPResolution(value: nil,
                                                                   error: L10n.t("未获取地址"))
                guard let address = resolution.value else {
                    errors.append("\(family.displayName)：\(resolution.error ?? L10n.t("未获取地址"))")
                    continue
                }
                if family == .ipv4 { state.lastIPv4 = address }
                if family == .ipv6 { state.lastIPv6 = address }
                let type = family.recordType
                let matching = zoneRecords.first {
                    $0.name.lowercased() == rule.name.lowercased()
                        && $0.type.uppercased() == type
                }
                do {
                    if let existing = matching {
                        if existing.value == address && existing.ttl == rule.ttl {
                            actions.append(L10n.f("{0} 记录已是最新：{1}", type, rule.fqdn))
                        } else {
                            let updated = try await api.updateRecord(
                                account: account,
                                zone: zone,
                                record: existing,
                                value: address,
                                ttl: rule.ttl,
                                credential: credential,
                                http: http)
                            upsertCachedRecord(updated)
                            changed = true
                            actions.append(L10n.f("已更新 {0} {1} → {2}",
                                                  type, rule.fqdn, address))
                        }
                    } else {
                        let created = try await api.createRecord(
                            account: account,
                            zone: zone,
                            name: rule.name,
                            type: type,
                            value: address,
                            ttl: rule.ttl,
                            credential: credential,
                            http: http)
                        upsertCachedRecord(created)
                        changed = true
                        actions.append(L10n.f("已创建 {0} {1} → {2}",
                                              type, rule.fqdn, address))
                    }
                } catch {
                    errors.append(L10n.f("{0} 更新失败：{1}", type, friendlyError(error)))
                }
            }
        } catch {
            errors.append(friendlyError(error))
        }

        state.lastAction = actions.isEmpty ? nil : actions.joined(separator: "；")
        if errors.isEmpty {
            state.lastError = nil
            state.lastSuccessAt = timestamp
            if previousError != nil {
                onLog?("DDNS：\(rule.fqdn) 同步已恢复", false)
            }
            if changed {
                onLog?("DDNS：\(rule.fqdn) \(actions.joined(separator: "；"))", false)
            }
        } else {
            state.lastError = errors.joined(separator: "；")
            reportFailure(errors.joined(separator: "；"))
        }
        ruleStates[rule.id] = state
        persist()
    }

    private func resolveZone(named raw: String,
                             account: DDNSAccount,
                             credential: DDNSCredential,
                             api: any DDNSProviderAPI) async throws -> DDNSZone? {
        let target = (DDNSValidator.normalizeZone(raw) ?? raw.lowercased())
        if let cached = zonesCache[account.id],
           let found = cached.first(where: { $0.name.lowercased() == target }) {
            return found
        }
        // 缓存里没有（首次同步，或服务商那边刚新建域名）→ 强制拉一次。
        let loaded = try await api.listZones(account: account,
                                             credential: credential,
                                             http: http)
        zonesCache[account.id] = loaded
        publishZones()
        return loaded.first(where: { $0.name.lowercased() == target })
    }

    // MARK: 内部：缓存

    private func replaceCachedRecords(accountID: UUID,
                                      zone: String,
                                      with fresh: [DDNSRecord]) {
        let targetZone = zone.lowercased()
        records.removeAll {
            $0.accountID == accountID && $0.zone.lowercased() == targetZone
        }
        records.append(contentsOf: fresh)
        sortRecords()
    }

    private func upsertCachedRecord(_ record: DDNSRecord) {
        if let index = records.firstIndex(where: { $0.id == record.id }) {
            records[index] = record
        } else {
            records.append(record)
        }
        sortRecords()
    }

    private func sortRecords() {
        records.sort { lhs, rhs in
            if lhs.zone != rhs.zone { return lhs.zone < rhs.zone }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            if lhs.type != rhs.type { return lhs.type < rhs.type }
            return lhs.value < rhs.value
        }
    }

    private func sortRules() {
        rules.sort { lhs, rhs in
            if lhs.zone != rhs.zone { return lhs.zone < rhs.zone }
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.createdAt < rhs.createdAt
        }
    }

    private func publishZones() {
        zones = zonesCache.values.flatMap { $0 }.sorted { lhs, rhs in
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            return lhs.accountID.uuidString < rhs.accountID.uuidString
        }
    }

    // MARK: 内部：校验与辅助

    private func loadCredential(for accountID: UUID) throws -> DDNSCredential {
        guard let credential = try credentialStore.load(for: accountID) else {
            throw DDNSValidationError.credentialMissing
        }
        return credential
    }

    private func cleanedCredential(_ credential: DDNSCredential,
                                   provider: DDNSProviderKind) -> DDNSCredential {
        let primary = credential.primary
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var secondary = credential.secondary?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !provider.needsSecondaryCredential || (secondary?.isEmpty ?? true) {
            secondary = nil
        }
        return DDNSCredential(primary: primary, secondary: secondary)
    }

    private func validateAccountName(_ name: String) -> [DDNSValidationError] {
        var errors: [DDNSValidationError] = []
        if name.isEmpty { errors.append(.emptyAccountName) }
        if name.count > DDNSValidator.accountNameMaxLength { errors.append(.accountNameTooLong) }
        return errors
    }

    private func validateRule(_ rule: DDNSRule) -> [DDNSValidationError] {
        var errors = DDNSValidator.validateRule(rule, accounts: accounts)
        if errors.isEmpty, isDuplicate(rule) {
            errors.append(.duplicateRule)
        }
        return errors
    }

    private func isDuplicate(_ rule: DDNSRule) -> Bool {
        rules.contains { existing in
            existing.id != rule.id
                && existing.accountID == rule.accountID
                && existing.zone.lowercased() == rule.zone.lowercased()
                && existing.name.lowercased() == rule.name.lowercased()
        }
    }

    private func removeRules(where predicate: (DDNSRule) -> Bool) {
        let removed = rules.filter(predicate)
        guard !removed.isEmpty else { return }
        let ids = Set(removed.map(\.id))
        rules.removeAll { ids.contains($0.id) }
        for id in ids { ruleStates.removeValue(forKey: id) }
    }

    private func friendlyError(_ error: Error) -> String {
        let text: String
        if let localized = error as? LocalizedError,
           let description = localized.errorDescription, !description.isEmpty {
            text = description
        } else {
            text = (error as NSError).localizedDescription
        }
        return shortDDNSText(text, limit: 220)
    }

    // MARK: 内部：持久化

    private func persist(force: Bool = false) {
        let stamp = now()
        if !force, stamp.timeIntervalSince(lastPersist) < persistThrottle { return }
        lastPersist = stamp
        let states = Dictionary(uniqueKeysWithValues: ruleStates.map {
            ($0.key.uuidString, $0.value)
        })
        let archive = DDNSArchive(savedAt: stamp,
                                  accounts: accounts,
                                  rules: rules,
                                  ruleStates: states)
        if !store.save(archive) {
            let detail = (store as? DDNSPersistence)?.lastError
            let message = detail ?? L10n.t("DDNS 配置保存失败")
            if lastError != message {
                onLog?("DDNS：\(message)", true)
            }
            lastError = message
        } else {
            lastError = nil
        }
    }
}
