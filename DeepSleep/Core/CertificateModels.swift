//
//  CertificateModels.swift
//  Deep Sleep
//
//  证书工具的数据模型：自签 CA、签发的叶子证书、校验规则与备份格式。
//  凭据（私钥）不在这里，只在 Keychain；本文件的数据可以安全写入
//  `certificates.json`。
//

import Foundation
import Security
import Darwin

// MARK: - 密钥算法

public enum CertificateKeyAlgorithm: String, Codable, CaseIterable, Identifiable, Sendable {
    case rsa2048
    case rsa3072
    case rsa4096

    public var id: String { rawValue }

    public var bits: Int {
        switch self {
        case .rsa2048: return 2048
        case .rsa3072: return 3072
        case .rsa4096: return 4096
        }
    }

    public var title: String {
        switch self {
        case .rsa2048: return "RSA 2048"
        case .rsa3072: return "RSA 3072"
        case .rsa4096: return "RSA 4096"
        }
    }

    public init?(bits: Int) {
        switch bits {
        case 2048: self = .rsa2048
        case 3072: self = .rsa3072
        case 4096: self = .rsa4096
        default: return nil
        }
    }
}

// MARK: - 信任

public enum CertificateTrustDomain: String, Codable, Sendable {
    case user
    case admin

    public var title: String {
        switch self {
        case .user:  return L10n.t("当前用户")
        case .admin: return L10n.t("所有用户（系统级）")
        }
    }
}

public enum CertificateTrustScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case userOnly
    case systemOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic:  return L10n.t("自动（优先系统级）")
        case .userOnly:   return L10n.t("仅当前用户")
        case .systemOnly: return L10n.t("系统级（需特权助手）")
        }
    }
}

public struct CertificateTrustStatus: Equatable, Sendable {
    public var userTrusted: Bool
    public var adminTrusted: Bool

    public init(userTrusted: Bool = false, adminTrusted: Bool = false) {
        self.userTrusted = userTrusted
        self.adminTrusted = adminTrusted
    }

    public static let untrusted = CertificateTrustStatus()

    public var isTrusted: Bool { userTrusted || adminTrusted }

    public var summary: String {
        if adminTrusted { return L10n.t("系统信任") }
        if userTrusted { return L10n.t("用户信任") }
        return L10n.t("未信任")
    }
}

// MARK: - 证书用途

public enum CertificatePurpose: String, Codable, CaseIterable, Identifiable, Sendable {
    case email
    case document
    case codeSigning
    case tlsServer

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .email:       return L10n.t("电邮（S/MIME）")
        case .document:    return L10n.t("文档签名")
        case .codeSigning: return L10n.t("代码签名")
        case .tlsServer:   return L10n.t("SSL / TLS 服务器")
        }
    }

    public var summary: String {
        switch self {
        case .email:       return L10n.t("用于邮件签名与加密，需要至少一个邮箱地址。")
        case .document:    return L10n.t("用于 PDF 等文档签名与不可否认签名。")
        case .codeSigning: return L10n.t("用于本地代码或脚本签名。")
        case .tlsServer:   return L10n.t("用于 HTTPS 等 TLS 服务，需要 DNS 或 IP 主题备用名称。")
        }
    }

    public var symbol: String {
        switch self {
        case .email:       return "envelope.open.fill"
        case .document:    return "doc.text.fill"
        case .codeSigning: return "chevron.left.forwardslash.chevron.right"
        case .tlsServer:   return "lock.shield.fill"
        }
    }

    public var defaultValidityDays: Int {
        switch self {
        case .email:       return 365
        case .document:    return 365
        case .codeSigning: return 365
        case .tlsServer:   return 365
        }
    }

    /// KeyUsage 使用的 bit（0 = digitalSignature，1 = nonRepudiation，
    /// 2 = keyEncipherment，5 = keyCertSign，6 = cRLSign）。
    public var keyUsageBits: [Int] {
        switch self {
        case .email:       return [0, 1, 2]
        case .document:    return [0, 1]
        case .codeSigning: return [0]
        case .tlsServer:   return [0, 2]
        }
    }

    /// ExtendedKeyUsage OID 列表（DER 的点分形式）。
    public var extendedKeyUsageOIDs: [[Int]] {
        switch self {
        case .email:       return [[1, 3, 6, 1, 5, 5, 7, 3, 4]]
        case .document:    return [[1, 3, 6, 1, 5, 5, 7, 3, 36]]
        case .codeSigning: return [[1, 3, 6, 1, 5, 5, 7, 3, 3]]
        case .tlsServer:   return [[1, 3, 6, 1, 5, 5, 7, 3, 1]]
        }
    }
}

// MARK: - 主题

public struct CertificateSubject: Codable, Hashable, Sendable {
    public var commonName: String
    public var organization: String
    public var organizationalUnit: String
    public var country: String
    public var emailAddress: String

    public init(commonName: String = "",
                organization: String = "",
                organizationalUnit: String = "",
                country: String = "",
                emailAddress: String = "") {
        self.commonName = commonName
        self.organization = organization
        self.organizationalUnit = organizationalUnit
        self.country = country
        self.emailAddress = emailAddress
    }

    public var sanitized: CertificateSubject {
        CertificateSubject(
            commonName: commonName.trimmingCharacters(in: .whitespacesAndNewlines),
            organization: organization.trimmingCharacters(in: .whitespacesAndNewlines),
            organizationalUnit: organizationalUnit.trimmingCharacters(in: .whitespacesAndNewlines),
            country: country.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
            emailAddress: emailAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    public var displayName: String {
        let cn = commonName.trimmingCharacters(in: .whitespacesAndNewlines)
        return cn.isEmpty ? L10n.t("未命名") : cn
    }

    public var summaryLine: String {
        var parts: [String] = []
        if !commonName.isEmpty { parts.append("CN=\(commonName)") }
        if !organization.isEmpty { parts.append("O=\(organization)") }
        if !organizationalUnit.isEmpty { parts.append("OU=\(organizationalUnit)") }
        if !country.isEmpty { parts.append("C=\(country)") }
        if !emailAddress.isEmpty { parts.append("E=\(emailAddress)") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - CA 记录

public struct CertificateAuthority: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var subject: CertificateSubject
    public var keyAlgorithm: CertificateKeyAlgorithm
    public var validityDays: Int
    public var renewBeforeDays: Int
    public var autoRenew: Bool
    public var certificatePEM: String
    public var serialHex: String
    public var subjectKeyIdentifierHex: String
    public var createdAt: Date
    public var notBefore: Date
    public var notAfter: Date
    public var isImported: Bool
    public var renewalCount: Int
    public var lastRenewedAt: Date?
    public var lastError: String?
    /// 本工具是否往**当前用户**信任域写过这张 CA。
    ///
    /// 为什么自己记一份：非 root 进程读不到系统级（admin）信任域，
    /// 只靠 `SecTrustSettingsCopyTrustSettings` 判断，界面上会把
    /// 「已经写入系统信任」显示成「未信任」。这里记工具自己的写入事实，
    /// 系统读数仍然作为另一个来源，两边取并集。
    public var trustUserDomain: Bool
    /// 本工具是否往**系统级**（admin）信任域写过这张 CA。
    public var trustAdminDomain: Bool

    public init(id: UUID = UUID(),
                name: String,
                subject: CertificateSubject,
                keyAlgorithm: CertificateKeyAlgorithm,
                validityDays: Int = 3650,
                renewBeforeDays: Int = 30,
                autoRenew: Bool = true,
                certificatePEM: String,
                serialHex: String,
                subjectKeyIdentifierHex: String,
                createdAt: Date,
                notBefore: Date,
                notAfter: Date,
                isImported: Bool = false,
                renewalCount: Int = 0,
                lastRenewedAt: Date? = nil,
                lastError: String? = nil,
                trustUserDomain: Bool = false,
                trustAdminDomain: Bool = false) {
        self.id = id
        self.name = name
        self.subject = subject
        self.keyAlgorithm = keyAlgorithm
        self.validityDays = validityDays
        self.renewBeforeDays = renewBeforeDays
        self.autoRenew = autoRenew
        self.certificatePEM = certificatePEM
        self.serialHex = serialHex
        self.subjectKeyIdentifierHex = subjectKeyIdentifierHex
        self.createdAt = createdAt
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.isImported = isImported
        self.renewalCount = renewalCount
        self.lastRenewedAt = lastRenewedAt
        self.lastError = lastError
        self.trustUserDomain = trustUserDomain
        self.trustAdminDomain = trustAdminDomain
    }

    /// 解码时新旧字段都按「可选 + 默认值」处理：这两个字段是后加的，
    /// 旧存档里没有，不能让整份存档解不出来。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        subject = try container.decode(CertificateSubject.self, forKey: .subject)
        keyAlgorithm = try container.decode(CertificateKeyAlgorithm.self, forKey: .keyAlgorithm)
        validityDays = try container.decode(Int.self, forKey: .validityDays)
        renewBeforeDays = try container.decode(Int.self, forKey: .renewBeforeDays)
        autoRenew = try container.decode(Bool.self, forKey: .autoRenew)
        certificatePEM = try container.decode(String.self, forKey: .certificatePEM)
        serialHex = try container.decode(String.self, forKey: .serialHex)
        subjectKeyIdentifierHex = try container.decode(String.self, forKey: .subjectKeyIdentifierHex)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        notBefore = try container.decode(Date.self, forKey: .notBefore)
        notAfter = try container.decode(Date.self, forKey: .notAfter)
        isImported = try container.decodeIfPresent(Bool.self, forKey: .isImported) ?? false
        renewalCount = try container.decodeIfPresent(Int.self, forKey: .renewalCount) ?? 0
        lastRenewedAt = try container.decodeIfPresent(Date.self, forKey: .lastRenewedAt)
        lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
        trustUserDomain = try container.decodeIfPresent(Bool.self, forKey: .trustUserDomain) ?? false
        trustAdminDomain = try container.decodeIfPresent(Bool.self, forKey: .trustAdminDomain) ?? false
    }

    public var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? subject.displayName : name
    }

    public func isExpired(now: Date) -> Bool { notAfter <= now }

    public func isExpiring(now: Date) -> Bool {
        !isExpired(now: now)
            && notAfter.timeIntervalSince(now) <= Double(renewBeforeDays) * 86_400
    }

    public func daysRemaining(now: Date) -> Int {
        Int(floor(notAfter.timeIntervalSince(now) / 86_400))
    }

    /// 用同一把私钥续期 CA 时使用：主体、算法不变，有效天数照旧重算。
    public func renewed(certificatePEM: String,
                        serialHex: String,
                        subjectKeyIdentifierHex: String,
                        notBefore: Date,
                        notAfter: Date,
                        at date: Date) -> CertificateAuthority {
        var copy = self
        copy.certificatePEM = certificatePEM
        copy.serialHex = serialHex
        copy.subjectKeyIdentifierHex = subjectKeyIdentifierHex
        copy.notBefore = notBefore
        copy.notAfter = notAfter
        copy.renewalCount += 1
        copy.lastRenewedAt = date
        copy.lastError = nil
        return copy
    }
}

// MARK: - 签发的证书

public struct ManagedCertificate: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var caID: UUID
    public var name: String
    public var purpose: CertificatePurpose
    public var subject: CertificateSubject
    public var sanDNS: [String]
    public var sanIP: [String]
    public var sanEmails: [String]
    public var validityDays: Int
    public var renewBeforeDays: Int
    public var autoRenew: Bool
    public var certificatePEM: String
    public var serialHex: String
    public var subjectKeyIdentifierHex: String
    public var createdAt: Date
    public var notBefore: Date
    public var notAfter: Date
    public var renewalCount: Int
    public var lastRenewedAt: Date?
    public var lastError: String?

    public init(id: UUID = UUID(),
                caID: UUID,
                name: String,
                purpose: CertificatePurpose,
                subject: CertificateSubject,
                sanDNS: [String] = [],
                sanIP: [String] = [],
                sanEmails: [String] = [],
                validityDays: Int,
                renewBeforeDays: Int = 30,
                autoRenew: Bool = true,
                certificatePEM: String,
                serialHex: String,
                subjectKeyIdentifierHex: String,
                createdAt: Date,
                notBefore: Date,
                notAfter: Date,
                renewalCount: Int = 0,
                lastRenewedAt: Date? = nil,
                lastError: String? = nil) {
        self.id = id
        self.caID = caID
        self.name = name
        self.purpose = purpose
        self.subject = subject
        self.sanDNS = sanDNS
        self.sanIP = sanIP
        self.sanEmails = sanEmails
        self.validityDays = validityDays
        self.renewBeforeDays = renewBeforeDays
        self.autoRenew = autoRenew
        self.certificatePEM = certificatePEM
        self.serialHex = serialHex
        self.subjectKeyIdentifierHex = subjectKeyIdentifierHex
        self.createdAt = createdAt
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.renewalCount = renewalCount
        self.lastRenewedAt = lastRenewedAt
        self.lastError = lastError
    }

    public var displayName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? subject.displayName : name
    }

    public var allSANs: [String] {
        sanDNS + sanIP + sanEmails
    }

    public func isExpired(now: Date) -> Bool { notAfter <= now }

    public func isExpiring(now: Date) -> Bool {
        !isExpired(now: now)
            && notAfter.timeIntervalSince(now) <= Double(renewBeforeDays) * 86_400
    }

    public func daysRemaining(now: Date) -> Int {
        Int(floor(notAfter.timeIntervalSince(now) / 86_400))
    }

    public func renewed(certificatePEM: String,
                        serialHex: String,
                        subjectKeyIdentifierHex: String,
                        notBefore: Date,
                        notAfter: Date,
                        at date: Date) -> ManagedCertificate {
        var copy = self
        copy.certificatePEM = certificatePEM
        copy.serialHex = serialHex
        copy.subjectKeyIdentifierHex = subjectKeyIdentifierHex
        copy.notBefore = notBefore
        copy.notAfter = notAfter
        copy.renewalCount += 1
        copy.lastRenewedAt = date
        copy.lastError = nil
        return copy
    }
}

// MARK: - 存档与备份

public struct CertificateArchive: Codable, Equatable, Sendable {
    public var version: Int
    public var savedAt: Date
    public var authorities: [CertificateAuthority]
    public var certificates: [ManagedCertificate]

    public init(version: Int = CertificateArchive.currentVersion,
                savedAt: Date = Date(),
                authorities: [CertificateAuthority] = [],
                certificates: [ManagedCertificate] = []) {
        self.version = version
        self.savedAt = savedAt
        self.authorities = authorities
        self.certificates = certificates
    }

    public static let currentVersion = 1

    private enum CodingKeys: String, CodingKey {
        case version, savedAt, authorities, certificates
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        savedAt = try container.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
        authorities = try container.decodeIfPresent([CertificateAuthority].self, forKey: .authorities) ?? []
        certificates = try container.decodeIfPresent([ManagedCertificate].self, forKey: .certificates) ?? []
    }
}

public struct CertificateAuthorityBackup: Codable, Equatable, Sendable {
    public var authority: CertificateAuthority
    public var privateKeyPEM: String

    public init(authority: CertificateAuthority, privateKeyPEM: String) {
        self.authority = authority
        self.privateKeyPEM = privateKeyPEM
    }
}

public struct ManagedCertificateBackup: Codable, Equatable, Sendable {
    public var certificate: ManagedCertificate
    public var privateKeyPEM: String

    public init(certificate: ManagedCertificate, privateKeyPEM: String) {
        self.certificate = certificate
        self.privateKeyPEM = privateKeyPEM
    }
}

public struct CertificateBackup: Codable, Equatable, Sendable {
    public var format: String
    public var version: Int
    public var exportedAt: Date
    public var authorities: [CertificateAuthorityBackup]
    public var certificates: [ManagedCertificateBackup]

    public init(exportedAt: Date = Date(),
                authorities: [CertificateAuthorityBackup] = [],
                certificates: [ManagedCertificateBackup] = []) {
        self.format = CertificateBackup.formatIdentifier
        self.version = 1
        self.exportedAt = exportedAt
        self.authorities = authorities
        self.certificates = certificates
    }

    public static let formatIdentifier = "deepsleep-certificate-backup"
}

// MARK: - 错误

public enum CertificateError: LocalizedError, Equatable {
    case validation([String])
    case notFound(String)
    case missingPrivateKey(String)
    case authorityExpired
    case authorityExpiresTooSoon(remainingDays: Int)
    case invalidCertificate(String)
    case invalidPrivateKey(String)
    case keyMismatch
    case trustFailed(String)
    case persistenceFailed
    case keyStoreFailed(String)
    case cryptoFailed(String)
    case importFailed(String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .validation(let issues):
            return issues.joined(separator: " ")
        case .notFound(let what):
            return L10n.f("找不到{0}", what)
        case .missingPrivateKey(let what):
            return L10n.f("找不到{0}的私钥，请检查钥匙串或重新导入", what)
        case .authorityExpired:
            return L10n.t("签发证书的 CA 已过期，请先续期 CA")
        case .authorityExpiresTooSoon(let remainingDays):
            return L10n.f("CA 只剩 {0} 天有效期，不能签发超过 CA 到期时间的证书", remainingDays)
        case .invalidCertificate(let reason):
            return L10n.f("证书无效：{0}", reason)
        case .invalidPrivateKey(let reason):
            return L10n.f("私钥无效：{0}", reason)
        case .keyMismatch:
            return L10n.t("私钥与证书公钥不匹配")
        case .trustFailed(let reason):
            return L10n.f("更新信任设置失败：{0}", reason)
        case .persistenceFailed:
            return L10n.t("证书配置保存失败")
        case .keyStoreFailed(let reason):
            return L10n.f("写入钥匙串失败：{0}", reason)
        case .cryptoFailed(let reason):
            return L10n.f("密码学操作失败：{0}", reason)
        case .importFailed(let reason):
            return L10n.f("导入失败：{0}", reason)
        case .exportFailed(let reason):
            return L10n.f("导出失败：{0}", reason)
        }
    }
}

// MARK: - 校验

public enum CertificateValidator {

    public static let maxValidityDays = 36_500

    public static func issues(subject rawSubject: CertificateSubject,
                              displayName: String,
                              validityDays: Int,
                              renewBeforeDays: Int,
                              autoRenew: Bool,
                              requireEmail: Bool = false) -> [String] {
        let subject = rawSubject.sanitized
        var issues: [String] = []
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count > 80 { issues.append(L10n.t("名称最多 80 个字符")) }
        if subject.commonName.isEmpty { issues.append(L10n.t("请填写通用名称（CN）")) }
        if subject.commonName.count > 64 { issues.append(L10n.t("通用名称最多 64 个字符")) }
        if subject.organization.count > 64 { issues.append(L10n.t("组织名称最多 64 个字符")) }
        if subject.organizationalUnit.count > 64 { issues.append(L10n.t("部门名称最多 64 个字符")) }
        if !subject.country.isEmpty {
            if subject.country.count != 2 || !subject.country.allSatisfy({ $0.isASCII && $0.isLetter }) {
                issues.append(L10n.t("国家代码必须是两个字母，例如 CN"))
            }
        }
        if !subject.emailAddress.isEmpty && !isValidEmail(subject.emailAddress) {
            issues.append(L10n.t("邮箱地址格式不正确"))
        }
        if requireEmail && subject.emailAddress.isEmpty {
            issues.append(L10n.t("请填写邮箱地址"))
        }
        if validityDays < 1 || validityDays > maxValidityDays {
            issues.append(L10n.f("有效期必须在 1 到 {0} 天之间", maxValidityDays))
        }
        if renewBeforeDays < 0 || renewBeforeDays > 3650 {
            issues.append(L10n.t("提前续期天数必须在 0 到 3650 天之间"))
        }
        if autoRenew && renewBeforeDays >= validityDays {
            issues.append(L10n.t("提前续期天数必须小于有效期"))
        }
        return issues
    }

    public static func issues(forCertificatePurpose purpose: CertificatePurpose,
                              subject rawSubject: CertificateSubject,
                              displayName: String,
                              sanDNS rawDNS: [String],
                              sanIP rawIP: [String],
                              sanEmails rawEmails: [String],
                              validityDays: Int,
                              renewBeforeDays: Int,
                              autoRenew: Bool,
                              issuer: CertificateAuthority?,
                              now: Date) -> [String] {
        let subject = rawSubject.sanitized
        var issues = issues(subject: subject,
                            displayName: displayName,
                            validityDays: validityDays,
                            renewBeforeDays: renewBeforeDays,
                            autoRenew: autoRenew,
                            requireEmail: purpose == .email && rawEmails.isEmpty)
        let dns = normalizedList(rawDNS).map { $0.lowercased() }
        let ips = normalizedList(rawIP)
        let emails = normalizedList(rawEmails).map { $0.lowercased() }

        switch purpose {
        case .email:
            if emails.isEmpty && subject.emailAddress.isEmpty {
                issues.append(L10n.t("电邮证书至少需要一个邮箱地址"))
            }
            for email in emails where !isValidEmail(email) {
                issues.append(L10n.f("邮箱地址格式不正确：{0}", email))
            }
        case .tlsServer:
            if dns.isEmpty && ips.isEmpty {
                issues.append(L10n.t("SSL 证书至少需要一个 DNS 或 IP 备用名称"))
            }
            for name in dns where !isValidDNSName(name) {
                issues.append(L10n.f("DNS 名称格式不正确：{0}", name))
            }
            for ip in ips where normalizedIP(ip) == nil {
                issues.append(L10n.f("IP 地址格式不正确：{0}", ip))
            }
        case .document, .codeSigning:
            break
        }
        if !dns.isEmpty && purpose != .tlsServer {
            // 允许保留已填内容，但不把 DNS SAN 塞进非 TLS 证书。
        }
        if let issuer {
            if issuer.notBefore > now {
                issues.append(L10n.t("签发证书的 CA 尚未生效"))
            } else if issuer.notAfter <= now {
                issues.append(L10n.t("签发证书的 CA 已过期，请先续期 CA"))
            } else {
                let remaining = Int(floor(issuer.notAfter.timeIntervalSince(now) / 86_400))
                if validityDays > remaining {
                    issues.append(L10n.f("有效期不能超过 CA 剩余有效期（{0} 天）", remaining))
                }
            }
        }
        return issues
    }

    public static func normalizedList(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in values {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let key = value.lowercased()
            if seen.insert(key).inserted { result.append(value) }
        }
        return result
    }

    public static func isValidEmail(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 254,
              !trimmed.contains(" "),
              let at = trimmed.firstIndex(of: "@"),
              at != trimmed.startIndex else { return false }
        let local = trimmed[..<at]
        let domain = trimmed[trimmed.index(after: at)...]
        guard !local.isEmpty, !domain.isEmpty, !domain.contains("@") else { return false }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty, label.count <= 63,
                  let first = label.first, let last = label.last,
                  first != "-", last != "-" else { return false }
            return label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
        }
    }

    public static func isValidDNSName(_ value: String) -> Bool {
        var name = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.count <= 253 else { return false }
        if name.hasPrefix("*.") { name.removeFirst(2) }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        return labels.allSatisfy { label in
            guard !label.isEmpty, label.count <= 63,
                  let first = label.first, let last = label.last,
                  first != "-", last != "-" else { return false }
            return label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    /// 把 IPv4 / IPv6 文本归一化成 inet_pton 的字节；非法返回 nil。
    public static func normalizedIP(_ value: String) -> Data? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, trimmed, &v4) == 1 {
            return Data(bytes: &v4, count: MemoryLayout<in_addr>.size)
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &v6) == 1 {
            return Data(bytes: &v6, count: MemoryLayout<in6_addr>.size)
        }
        return nil
    }

    /// 把 UI 里用逗号 / 换行分隔的多条 SAN 文本拆成数组。
    public static func splitInputList(_ text: String) -> [String] {
        text.split(whereSeparator: { character in
            character == "," || character == "，" || character == "\n" || character == ";" || character == "；"
        })
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
    }

    public static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func randomSerial() -> Data {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        bytes[0] &= 0x7F
        if bytes[0] == 0 { bytes[0] = UInt8.random(in: 1...0x7F) }
        return Data(bytes)
    }
}

// MARK: - 展示辅助

public enum CertificateDateFormatter {
    private static let dateTime: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    public static func string(_ date: Date) -> String { dateTime.string(from: date) }
    public static func dayString(_ date: Date) -> String { day.string(from: date) }
}
