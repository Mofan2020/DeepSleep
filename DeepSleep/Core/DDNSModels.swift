//
//  DDNSModels.swift
//  Deep Sleep
//
//  DDNS 工具的数据模型、校验与纯规则。**这一层不做任何 I/O**。
//
//  ## 凭据安全
//
//  `DDNSCredential` 只存在于内存与 Keychain；`DDNSAccount`（写盘 JSON）里
//  没有凭据字段，`description` / `debugDescription` 也一律打码，
//  避免 `String(describing:)` 或日志顺手把 API Key 打出来。
//
//  ## 规则语义
//
//  每条规则对应一个主机名的 A 和/或 AAAA 记录：
//   - IPv4 开启：查本机公网 IPv4，写入 `主机名.zone` 的 A 记录；
//   - IPv6 开启：查本机公网 IPv6，写入 AAAA 记录；
//   - 两者可单独开关，至少要开一个；
//   - 周期性查询公网 IP 与当前 DNS 记录，不一致就更新，记录不存在就创建。
//

import Foundation

// MARK: - 服务商

public enum DDNSProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case cloudflare
    case aliyun
    case dnspod
    case digitalOcean
    case tencentCloud
    case porkbun
    case godaddy
    case namesilo
    case desec
    case dynv6
    case cloudns
    case vercel
    case ns1
    case gcore
    case spaceship

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .cloudflare:   return "Cloudflare"
        case .aliyun:       return L10n.t("阿里云 DNS")
        case .dnspod:       return "DNSPod"
        case .digitalOcean: return "DigitalOcean"
        case .tencentCloud: return L10n.t("腾讯云 DNSPod")
        case .porkbun:      return "Porkbun"
        case .godaddy:      return "GoDaddy"
        case .namesilo:     return "NameSilo"
        case .desec:        return "deSEC"
        case .dynv6:        return "dynv6"
        case .cloudns:      return "ClouDNS"
        case .vercel:       return "Vercel"
        case .ns1:          return "NS1 Connect"
        case .gcore:        return "Gcore"
        case .spaceship:    return "Spaceship"
        }
    }

    /// 凭据输入项。界面按这张表生成输入框，绝不回显已保存的凭据。
    public var credentialFields: [DDNSCredentialField] {
        switch self {
        case .cloudflare:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("API Token"),
                                        isSecret: true,
                                        placeholder: L10n.t("具有 DNS 编辑权限的 API Token"))]
        case .aliyun:
            return Self.idSecretFields(idLabel: "AccessKey ID", secretLabel: "AccessKey Secret",
                                       idPlaceholder: L10n.t("阿里云 AccessKey ID"),
                                       secretPlaceholder: L10n.t("阿里云 AccessKey Secret"))
        case .dnspod:
            return [
                DDNSCredentialField(slot: .primary,
                                    label: L10n.t("Token ID"),
                                    isSecret: false,
                                    placeholder: L10n.t("DNSPod Token 的 ID")),
                DDNSCredentialField(slot: .secondary,
                                    label: L10n.t("Token"),
                                    isSecret: true,
                                    placeholder: L10n.t("DNSPod Token")),
            ]
        case .digitalOcean:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("API Token"),
                                        isSecret: true,
                                        placeholder: L10n.t("具有域名读写权限的 API Token"))]
        case .tencentCloud:
            return Self.idSecretFields(idLabel: "SecretId", secretLabel: "SecretKey",
                                       idPlaceholder: L10n.t("腾讯云 API 密钥的 SecretId"),
                                       secretPlaceholder: L10n.t("腾讯云 API 密钥的 SecretKey"))
        case .porkbun:
            return Self.idSecretFields(idLabel: "API Key", secretLabel: "Secret API Key",
                                       idPlaceholder: L10n.t("Porkbun API Key"),
                                       secretPlaceholder: L10n.t("Porkbun Secret API Key"))
        case .godaddy:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("个人访问令牌"),
                                        isSecret: true,
                                        placeholder: L10n.t("GoDaddy v3 Personal Access Token（以 gd_ 开头）"))]
        case .namesilo:
            return [DDNSCredentialField(slot: .primary,
                                        label: "API Key",
                                        isSecret: true,
                                        placeholder: L10n.t("NameSilo API Key"))]
        case .desec:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("API Token"),
                                        isSecret: true,
                                        placeholder: L10n.t("deSEC 账户的 API Token"))]
        case .dynv6:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("HTTP Token"),
                                        isSecret: true,
                                        placeholder: L10n.t("dynv6 账户的 HTTP Token"))]
        case .cloudns:
            return [
                DDNSCredentialField(slot: .primary,
                                    label: L10n.t("Auth ID"),
                                    isSecret: false,
                                    placeholder: L10n.t("ClouDNS Auth ID 或 Sub Auth ID")),
                DDNSCredentialField(slot: .secondary,
                                    label: L10n.t("Auth Password"),
                                    isSecret: true,
                                    placeholder: L10n.t("ClouDNS Auth Password")),
            ]
        case .vercel:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("Access Token"),
                                        isSecret: true,
                                        placeholder: L10n.t("Vercel 账户的 Access Token"))]
        case .ns1:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("API Key"),
                                        isSecret: true,
                                        placeholder: L10n.t("NS1 Connect API Key"))]
        case .gcore:
            return [DDNSCredentialField(slot: .primary,
                                        label: L10n.t("API Token"),
                                        isSecret: true,
                                        placeholder: L10n.t("Gcore API Token"))]
        case .spaceship:
            return [
                DDNSCredentialField(slot: .primary,
                                    label: L10n.t("API Key"),
                                    isSecret: false,
                                    placeholder: L10n.t("Spaceship API Key")),
                DDNSCredentialField(slot: .secondary,
                                    label: L10n.t("API Secret"),
                                    isSecret: true,
                                    placeholder: L10n.t("Spaceship API Secret")),
            ]
        }
    }

    private static func idSecretFields(idLabel: String,
                                       secretLabel: String,
                                       idPlaceholder: String,
                                       secretPlaceholder: String) -> [DDNSCredentialField] {
        [
            DDNSCredentialField(slot: .primary, label: idLabel, isSecret: false, placeholder: idPlaceholder),
            DDNSCredentialField(slot: .secondary, label: secretLabel, isSecret: true, placeholder: secretPlaceholder),
        ]
    }

    public var needsSecondaryCredential: Bool {
        credentialFields.contains { $0.slot == .secondary }
    }
}

public enum DDNSCredentialSlot: String, Codable, Sendable {
    case primary
    case secondary
}

public struct DDNSCredentialField: Equatable, Sendable, Identifiable {
    public var slot: DDNSCredentialSlot
    public var label: String
    public var isSecret: Bool
    public var placeholder: String

    public var id: String { slot.rawValue }

    public init(slot: DDNSCredentialSlot,
                label: String,
                isSecret: Bool,
                placeholder: String) {
        self.slot = slot
        self.label = label
        self.isSecret = isSecret
        self.placeholder = placeholder
    }
}

// MARK: - 凭据

/// 一个服务商的 API 凭据。`primary` 是单独的 Token，或双字段服务商的第一项；
/// `secondary` 是双字段服务商的密钥。只在内存与 Keychain 里存在。
public struct DDNSCredential: Codable, Equatable, Sendable,
                             CustomStringConvertible, CustomDebugStringConvertible {
    public var primary: String
    public var secondary: String?

    public init(primary: String, secondary: String? = nil) {
        self.primary = primary
        self.secondary = secondary
    }

    public func value(for slot: DDNSCredentialSlot) -> String {
        switch slot {
        case .primary: return primary
        case .secondary: return secondary ?? ""
        }
    }

    public var description: String {
        "DDNSCredential(primary: <redacted>, secondary: \(secondary == nil ? "nil" : "<redacted>"))"
    }

    public var debugDescription: String { description }
}

// MARK: - 账户 / 区域 / 记录

/// 保存的 DNS 服务商账户。**只含非敏感元数据**，凭据在 Keychain。
public struct DDNSAccount: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var provider: DDNSProviderKind
    public var createdAt: Date

    public init(id: UUID = UUID(),
                name: String,
                provider: DDNSProviderKind,
                createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.provider = provider
        self.createdAt = createdAt
    }
}

public struct DDNSZone: Equatable, Hashable, Sendable {
    public var accountID: UUID
    /// 服务商内部区域 ID（Cloudflare zone id / DNSPod domain id）；有的服务商用域名当 ID。
    public var id: String
    public var name: String

    public init(accountID: UUID, id: String, name: String) {
        self.accountID = accountID
        self.id = id
        self.name = name
    }
}

/// 一条 DNS 记录。`name` 是相对主机记录（`@` 表示根域名）。
public struct DDNSRecord: Codable, Equatable, Sendable, Identifiable {
    public var accountID: UUID
    public var zone: String
    /// 服务商内部的记录 ID。
    public var recordID: String
    /// 相对主机记录：`@`、`www`、`a.b`。
    public var name: String
    /// `A` / `AAAA` / `CNAME` / `TXT` 等。
    public var type: String
    public var value: String
    public var ttl: Int
    public var enabled: Bool
    /// 服务商线路（阿里云 / DNSPod 用）；没有则为 nil。
    public var line: String?
    public var updatedAt: Date?

    public init(accountID: UUID,
                zone: String,
                recordID: String,
                name: String,
                type: String,
                value: String,
                ttl: Int,
                enabled: Bool = true,
                line: String? = nil,
                updatedAt: Date? = nil) {
        self.accountID = accountID
        self.zone = zone
        self.recordID = recordID
        self.name = name
        self.type = type
        self.value = value
        self.ttl = ttl
        self.enabled = enabled
        self.line = line
        self.updatedAt = updatedAt
    }

    /// 列表展示用的唯一 ID：同一服务商不同账户/区域的记录 ID 可能相同。
    public var id: String {
        "\(accountID.uuidString)|\(zone.lowercased())|\(recordID)"
    }

    public var fqdn: String {
        DDNSValidator.fullName(zone: zone, name: name)
    }
}

// MARK: - 规则与状态

public enum DDNSAddressFamily: String, Codable, CaseIterable, Sendable {
    case ipv4
    case ipv6

    public var displayName: String { self == .ipv4 ? "IPv4" : "IPv6" }

    public var recordType: String { self == .ipv4 ? "A" : "AAAA" }
}

/// 一条动态域名规则。
public struct DDNSRule: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var accountID: UUID
    /// 区域/主域名，例如 `example.com`。
    public var zone: String
    /// 相对主机记录，`@` 表示根域名。
    public var name: String
    public var ipv4Enabled: Bool
    public var ipv6Enabled: Bool
    public var ttl: Int
    /// 自动同步间隔（秒）。
    public var intervalSeconds: Int
    public var isEnabled: Bool
    public var createdAt: Date

    public init(id: UUID = UUID(),
                accountID: UUID,
                zone: String,
                name: String,
                ipv4Enabled: Bool = true,
                ipv6Enabled: Bool = false,
                ttl: Int = 600,
                intervalSeconds: Int = 300,
                isEnabled: Bool = true,
                createdAt: Date = Date()) {
        self.id = id
        self.accountID = accountID
        self.zone = zone
        self.name = name
        self.ipv4Enabled = ipv4Enabled
        self.ipv6Enabled = ipv6Enabled
        self.ttl = ttl
        self.intervalSeconds = intervalSeconds
        self.isEnabled = isEnabled
        self.createdAt = createdAt
    }

    public var fqdn: String {
        DDNSValidator.fullName(zone: zone, name: name)
    }
}

/// 一条规则的最近一次同步结果（UI 展示 + 避免重复写）。
public struct DDNSRuleState: Codable, Equatable, Sendable {
    public var lastCheckedAt: Date?
    public var lastIPv4: String?
    public var lastIPv6: String?
    public var lastAction: String?
    public var lastError: String?
    public var lastSuccessAt: Date?

    public init(lastCheckedAt: Date? = nil,
                lastIPv4: String? = nil,
                lastIPv6: String? = nil,
                lastAction: String? = nil,
                lastError: String? = nil,
                lastSuccessAt: Date? = nil) {
        self.lastCheckedAt = lastCheckedAt
        self.lastIPv4 = lastIPv4
        self.lastIPv6 = lastIPv6
        self.lastAction = lastAction
        self.lastError = lastError
        self.lastSuccessAt = lastSuccessAt
    }

    public var hasError: Bool {
        guard let lastError else { return false }
        return !lastError.isEmpty
    }
}

// MARK: - 校验

public enum DDNSValidationError: Error, Equatable, Sendable, LocalizedError {
    case emptyAccountName
    case accountNameTooLong
    case emptyPrimaryCredential
    case missingSecondaryCredential
    case credentialContainsControlCharacters
    case credentialTooLong
    case accountNotFound
    case emptyZone
    case invalidZone
    case invalidRecordName
    case noAddressFamilySelected
    case invalidTTL
    case invalidInterval
    case duplicateRule
    case credentialStoreFailed(String)
    case credentialMissing

    public var message: String {
        switch self {
        case .emptyAccountName: return L10n.t("账户名称不能为空")
        case .accountNameTooLong: return L10n.t("账户名称最多 40 个字符")
        case .emptyPrimaryCredential: return L10n.t("请填写 API Key")
        case .missingSecondaryCredential: return L10n.t("请填写 Secret / Token")
        case .credentialContainsControlCharacters:
            return L10n.t("API Key 不能包含换行或控制字符")
        case .credentialTooLong: return L10n.t("API Key 过长")
        case .accountNotFound: return L10n.t("找不到对应的服务商账户")
        case .emptyZone: return L10n.t("请填写域名")
        case .invalidZone: return L10n.t("域名格式不正确")
        case .invalidRecordName: return L10n.t("主机记录格式不正确（例如 @ 或 www）")
        case .noAddressFamilySelected: return L10n.t("至少开启 IPv4 或 IPv6 其中一项")
        case .invalidTTL: return L10n.t("TTL 必须在 60 到 86400 秒之间")
        case .invalidInterval: return L10n.t("同步间隔必须在 30 到 86400 秒之间")
        case .duplicateRule: return L10n.t("这个域名已经有相同的规则")
        case .credentialStoreFailed(let reason):
            return L10n.f("保存凭据失败：{0}", reason)
        case .credentialMissing: return L10n.t("找不到已保存的凭据，请重新填写 API Key")
        }
    }

    public var errorDescription: String? { message }
}

public enum DDNSValidator {
    public static let accountNameMaxLength = 40
    public static let credentialMaxLength = 4096
    public static let ttlRange = 60...86400
    public static let intervalRange = 30...86400

    /// 把区域名归一化为小写、去掉结尾的点；不合法返回 nil。
    public static func normalizeZone(_ raw: String) -> String? {
        var zone = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while zone.hasSuffix(".") { zone.removeLast() }
        guard !zone.isEmpty, zone.count <= 253 else { return nil }
        let labels = zone.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  label.first != "-", label.last != "-",
                  label.allSatisfy({ isHostChar($0) }) else { return nil }
        }
        return zone
    }

    /// 相对主机记录：`@` 或点分标签。空字符串不是根域名 —— 要求用户明确写 `@`，
    /// 避免漏填时把记录悄悄绑到根域名。
    public static func normalizeRecordName(_ raw: String) -> String? {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty else { return nil }
        if name == "@" { return "@" }
        guard name.count <= 253 else { return nil }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  label.first != "-", label.last != "-",
                  label.allSatisfy({ isHostChar($0) }) else { return nil }
        }
        return name
    }

    private static func isHostChar(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        switch ascii {
        case 97...122: return true // a-z
        case 48...57: return true  // 0-9
        case 45, 95: return true   // - _
        default: return false
        }
    }

    public static func fullName(zone: String, name: String) -> String {
        if name == "@" || name.isEmpty { return zone }
        return "\(name).\(zone)"
    }

    public static func validateAccount(name: String,
                                       provider: DDNSProviderKind,
                                       credential: DDNSCredential) -> [DDNSValidationError] {
        var errors: [DDNSValidationError] = []
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { errors.append(.emptyAccountName) }
        if trimmed.count > accountNameMaxLength { errors.append(.accountNameTooLong) }

        let primary = credential.primary.trimmingCharacters(in: .whitespacesAndNewlines)
        if primary.isEmpty { errors.append(.emptyPrimaryCredential) }
        if provider.needsSecondaryCredential {
            let secondary = (credential.secondary ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if secondary.isEmpty { errors.append(.missingSecondaryCredential) }
        }
        let values = [credential.primary, credential.secondary ?? ""]
        for value in values {
            if value.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0)
            }) {
                errors.append(.credentialContainsControlCharacters)
                break
            }
        }
        if values.contains(where: { $0.count > credentialMaxLength }) {
            errors.append(.credentialTooLong)
        }
        return errors
    }

    public static func validateRule(_ rule: DDNSRule,
                                    accounts: [DDNSAccount]) -> [DDNSValidationError] {
        var errors: [DDNSValidationError] = []
        if !accounts.contains(where: { $0.id == rule.accountID }) {
            errors.append(.accountNotFound)
        }
        if rule.zone.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append(.emptyZone)
        } else if normalizeZone(rule.zone) == nil {
            errors.append(.invalidZone)
        }
        if normalizeRecordName(rule.name) == nil {
            errors.append(.invalidRecordName)
        }
        if !rule.ipv4Enabled && !rule.ipv6Enabled {
            errors.append(.noAddressFamilySelected)
        }
        if !ttlRange.contains(rule.ttl) { errors.append(.invalidTTL) }
        if !intervalRange.contains(rule.intervalSeconds) { errors.append(.invalidInterval) }
        return errors
    }

    /// 保存前归一化：去空白、域名/主机小写。
    public static func sanitized(_ rule: DDNSRule) -> DDNSRule {
        var result = rule
        let zone = normalizeZone(rule.zone) ?? rule.zone.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = normalizeRecordName(rule.name) ?? rule.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        result.zone = zone
        result.name = name
        result.ttl = min(max(rule.ttl, ttlRange.lowerBound), ttlRange.upperBound)
        result.intervalSeconds = min(max(rule.intervalSeconds, intervalRange.lowerBound),
                                     intervalRange.upperBound)
        return result
    }

    public static func sanitized(_ account: DDNSAccount) -> DDNSAccount {
        var result = account
        result.name = String(account.name.trimmingCharacters(in: .whitespacesAndNewlines)
            .prefix(accountNameMaxLength))
        return result
    }
}
