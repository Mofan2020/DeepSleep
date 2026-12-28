//
//  KeychainVault.swift
//  Deep Sleep
//
//  全应用唯一的钥匙串条目：所有需要保密的凭据（DDNS、证书私钥、数据库密码、
//  AI 保活 Key、SMTP 密码等）都存进同一个 generic password 条目，
//  service 固定 `com.skyc8266.deepsleep.vault`，值为 JSON（key → base64 Data）。
//
//  为什么集中：
//    - 系统授权是**按条目**进行的，条目越多，用户要点的「允许」越多；
//    - 合并后只有一条，授权一次所有凭据都能读。
//
//  旧版本的独立条目（ddns / certificate / database-credential / keepalive / email）
//  会在首次读取时自动迁移进 vault 并删除旧条目。迁移失败（用户取消授权等）时
//  旧条目保持不动，下一次读取会再试。
//

import Foundation
import Security

public enum KeychainVaultError: Error, LocalizedError {
    case encodingFailed
    case keychain(status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return L10n.t("凭据编码失败")
        case .keychain(let status):
            if let text = SecCopyErrorMessageString(status, nil) as String? {
                return L10n.f("钥匙串操作失败：{0}（状态码 {1}）", text, Int(status))
            }
            return L10n.f("钥匙串操作失败（状态码 {0}）", Int(status))
        }
    }
}

/// 集中条目里的 key 命名规则。迁移与读写共用这一份，避免两边拼错。
public enum VaultKey {
    public static func ddns(_ id: UUID) -> String { "ddns.\(id.uuidString)" }
    public static func certificate(_ id: UUID) -> String { "certificate.\(id.uuidString)" }
    public static func database(_ id: UUID) -> String { "database.\(id.uuidString)" }
    public static func keepAlive(account: String) -> String { "keepalive.\(account)" }
    public static let emailPassword = "email.smtp-password"
}

public final class KeychainVault: @unchecked Sendable {

    /// 唯一条目的 service / account。改名会让已有凭据找不到，不要改。
    public static let service = "com.skyc8266.deepsleep.vault"
    public static let account = "vault"

    public static let shared = KeychainVault()

    /// 旧版独立条目的 service 名。迁移完成后会从钥匙串里删掉。
    public enum LegacyService {
        public static let ddns = "com.skyc8266.deepsleep.ddns"
        public static let certificate = "com.skyc8266.deepsleep.certificate"
        public static let database = "com.skyc8266.deepsleep.database-credential"
        public static let keepalive = "com.skyc8266.deepsleep.keepalive"
        public static let email = "com.skyc8266.deepsleep.email"
    }

    private let lock = NSRecursiveLock()
    private var values: [String: Data]?

    public init() {}

    // MARK: - 读

    public func data(forKey key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        if let value = values?[key] { return value }
        // vault 里没有：再试一次旧的独立条目（可能上次迁移时用户取消了授权）。
        if let source = Self.legacySource(forKey: key),
           let legacy = Self.readData(service: source.service, account: source.account) {
            try? mergeAndPersistLocked(key: key, data: legacy, deleteLegacy: source)
            return values?[key] ?? legacy
        }
        return nil
    }

    public func string(forKey key: String) -> String? {
        guard let data = data(forKey: key) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func allKeys() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        return (values ?? [:]).keys.sorted()
    }

    // MARK: - 写

    public func setData(_ data: Data?, forKey key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        var current = values ?? [:]
        if let data {
            if current[key] == data { return }
            current[key] = data
        } else {
            let removedFromVault = current.removeValue(forKey: key) != nil
            if !removedFromVault {
                // vault 里没有，但旧版独立条目可能还在：删除凭据时一起清掉，避免下次读取又冒出来。
                if let source = Self.legacySource(forKey: key) {
                    Self.deleteItem(service: source.service, account: source.account)
                }
                return
            }
        }
        try persistLocked(current)
        values = current
        // 已写进 vault 的 key，旧条目不再需要。
        if let source = Self.legacySource(forKey: key) {
            Self.deleteItem(service: source.service, account: source.account)
        }
    }

    public func setString(_ string: String?, forKey key: String) throws {
        try setData(string?.data(using: .utf8), forKey: key)
    }

    // MARK: - 探测（TrustMe 用）

    /// 读取条目内容，返回状态与数据（不读密钥材料以外的信息）。
    public struct ReadResult: Sendable {
        public let status: OSStatus
        public let data: Data?

        public init(status: OSStatus, data: Data?) {
            self.status = status
            self.data = data
        }
    }

    /// 实际读取条目内容。返回 errSecSuccess 就说明当前应用真的能读。
    /// `nonInteractive` 为 true 时带上「不要弹授权框」的标记：能读则成功，需要授权则
    /// 返回 errSecInteractionNotAllowed / errSecAuthFailed（旧式 ACL 可能忽略标记并等待授权）。
    @discardableResult
    public static func readRaw(service: String, account: String, nonInteractive: Bool) -> ReadResult {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if nonInteractive {
            query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            query[kSecUseNoAuthenticationUI as String] = true
        }
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        return ReadResult(status: status, data: item as? Data)
    }

    /// 只读内容、不保留数据；兼容旧调用点。
    @discardableResult
    public static func probeRead(service: String, account: String, nonInteractive: Bool) -> OSStatus {
        readRaw(service: service, account: account, nonInteractive: nonInteractive).status
    }

    // MARK: - 迁移

    /// 把旧版独立条目全部搬进 vault。TrustMe 的「一键授权/迁移」也可以直接调用。
    /// 返回迁移成功的条目数量。
    @discardableResult
    public func migrateLegacyNow() -> Int {
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        return migrateLegacyLocked()
    }

    /// 把刚刚成功读出来的旧条目并入 vault（TrustMe 授权成功后调用）。
    /// 传入 `data` 时直接使用已读出的内容，避免再次读取触发第二次系统授权。
    @discardableResult
    public func absorbLegacyItem(service: String, account: String, data: Data? = nil) -> Bool {
        guard let key = Self.vaultKey(forLegacyService: service, account: account) else { return false }
        lock.lock()
        defer { lock.unlock() }
        loadLocked()
        let payload: Data
        if let data {
            payload = data
        } else {
            guard let read = Self.readRaw(service: service, account: account, nonInteractive: false).data else {
                return false
            }
            payload = read
        }
        var dict = values ?? [:]
        if dict[key] == nil { dict[key] = payload }
        do {
            try persistLocked(dict)
        } catch {
            return false
        }
        values = dict
        Self.deleteItem(service: service, account: account)
        return true
    }

    public static func vaultKey(forLegacyService service: String, account: String) -> String? {
        switch service {
        case LegacyService.ddns:        return "ddns.\(account)"
        case LegacyService.certificate: return "certificate.\(account)"
        case LegacyService.database:    return "database.\(account)"
        case LegacyService.keepalive:   return "keepalive.\(account)"
        case LegacyService.email:       return account == "smtp-password" ? VaultKey.emailPassword : nil
        default:                        return nil
        }
    }

    /// 当前钥匙串里还没有迁移走的旧条目（只读属性，不读密文、不弹窗）。
    public static func legacyItems() -> [(service: String, account: String)] {
        var found: [(String, String)] = []
        let services = [
            LegacyService.ddns,
            LegacyService.certificate,
            LegacyService.database,
            LegacyService.keepalive,
            LegacyService.email,
        ]
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let rows = result as? [[String: Any]] else { continue }
            for row in rows {
                if let account = row[kSecAttrAccount as String] as? String {
                    found.append((service, account))
                }
            }
        }
        return found
    }

    // MARK: - 内部

    private func loadLocked() {
        guard values == nil else { return }
        var loaded: [String: Data] = [:]
        if let raw = Self.readData(service: Self.service, account: Self.account) {
            if let decoded = try? JSONDecoder().decode([String: Data].self, from: raw) {
                loaded = decoded
            }
        }
        values = loaded
        // 不在加载时批量读取所有旧条目：那会在一次操作里连续弹出多个授权框。
        // 旧条目按 key 惰性迁移（见 data(forKey:) / absorbLegacyItem）。
    }

    @discardableResult
    private func migrateLegacyLocked() -> Int {
        var dict = values ?? [:]
        var changed = false
        var migrated = 0
        let services: [(service: String, keyForAccount: (String) -> String)] = [
            (LegacyService.ddns, { "ddns.\($0)" }),
            (LegacyService.certificate, { "certificate.\($0)" }),
            (LegacyService.database, { "database.\($0)" }),
            (LegacyService.keepalive, { "keepalive.\($0)" }),
            (LegacyService.email, { _ in VaultKey.emailPassword }),
        ]
        for (service, keyForAccount) in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                  let rows = result as? [[String: Any]] else { continue }
            for row in rows {
                guard let account = row[kSecAttrAccount as String] as? String else { continue }
                let key = keyForAccount(account)
                // vault 已经有这个 key 就只清旧条目，不覆盖新值。
                if let existing = dict[key] {
                    _ = existing
                    Self.deleteItem(service: service, account: account)
                    continue
                }
                guard let data = Self.readData(service: service, account: account) else { continue }
                dict[key] = data
                changed = true
                migrated += 1
                Self.deleteItem(service: service, account: account)
            }
        }
        if changed {
            values = dict
            if let merged = values {
                try? persistLocked(merged)
            }
        }
        return migrated
    }

    private func mergeAndPersistLocked(key: String,
                                       data: Data,
                                       deleteLegacy source: (service: String, account: String)) throws {
        var dict = values ?? [:]
        dict[key] = data
        try persistLocked(dict)
        values = dict
        Self.deleteItem(service: source.service, account: source.account)
    }

    private func persistLocked(_ dict: [String: Data]) throws {
        let encoded: Data
        do {
            encoded = try JSONEncoder().encode(dict)
        } catch {
            throw KeychainVaultError.encodingFailed
        }
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
        ]
        let update = SecItemUpdate(baseQuery as CFDictionary,
                                   [kSecValueData as String: encoded] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else {
            throw KeychainVaultError.keychain(status: update)
        }
        var add = baseQuery
        add[kSecValueData as String] = encoded
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        // 刻意不设 kSecAttrSynchronizable：不同步到 iCloud。
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainVaultError.keychain(status: status)
        }
    }

    private static func readData(service: String, account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    private static func deleteItem(service: String, account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func legacySource(forKey key: String) -> (service: String, account: String)? {
        if key == VaultKey.emailPassword {
            return (LegacyService.email, "smtp-password")
        }
        if key.hasPrefix("ddns.") {
            return (LegacyService.ddns, String(key.dropFirst("ddns.".count)))
        }
        if key.hasPrefix("certificate.") {
            return (LegacyService.certificate, String(key.dropFirst("certificate.".count)))
        }
        if key.hasPrefix("database.") {
            return (LegacyService.database, String(key.dropFirst("database.".count)))
        }
        if key.hasPrefix("keepalive.") {
            return (LegacyService.keepalive, String(key.dropFirst("keepalive.".count)))
        }
        return nil
    }
}
