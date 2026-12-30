//
//  CertificateTrust.swift
//  Deep Sleep
//
//  证书信任设置：读取 / 写入 macOS Trust Settings。
//  - 当前用户域（kSecTrustSettingsDomainUser）：直接通过 Security API 写入，
//    不需要管理员授权，当前用户的 Mail / Safari / 命令行都会信任。
//  - 系统级管理员域（kSecTrustSettingsDomainAdmin）：也必须由带图形界面的
//    应用进程调用 Security API，由系统弹出管理员授权对话框后写入
//    （authorization right com.apple.trust-settings.admin）。特权助手是后台进程，
//    没有可交互的 UI 会话，在助手里调用只会得到 -60007。
//  - 授权被取消或失败时由服务层退回用户域并在界面说明原因。
//

import Foundation
import Security

public protocol CertificateTrustManaging: AnyObject {
    func status(for certificatePEM: String) -> CertificateTrustStatus
    func add(certificatePEM: String, domain: CertificateTrustDomain) async throws
    func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws
}

public final class CertificateTrustManager: CertificateTrustManaging {

    public init() {}

    public func status(for certificatePEM: String) -> CertificateTrustStatus {
        guard let certificate = Self.certificate(from: certificatePEM) else {
            return .untrusted
        }
        return CertificateTrustStatus(
            userTrusted: hasTrustSettings(certificate, domain: .user),
            adminTrusted: hasTrustSettings(certificate, domain: .admin)
        )
    }

    public func add(certificatePEM: String, domain: CertificateTrustDomain) async throws {
        guard let certificate = Self.certificate(from: certificatePEM) else {
            throw CertificateError.invalidCertificate(L10n.t("找不到 PEM 证书内容"))
        }
        let secDomain: SecTrustSettingsDomain = domain == .user ? .user : .admin
        let status = SecTrustSettingsSetTrustSettings(certificate, secDomain,
                                                      Self.trustSettings(for: certificate))
        guard status == errSecSuccess else {
            throw CertificateError.trustFailed(Self.message(status))
        }
    }

    public func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws {
        guard let certificate = Self.certificate(from: certificatePEM) else {
            throw CertificateError.invalidCertificate(L10n.t("找不到 PEM 证书内容"))
        }
        let secDomain: SecTrustSettingsDomain = domain == .user ? .user : .admin
        let status = SecTrustSettingsRemoveTrustSettings(certificate, secDomain)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CertificateError.trustFailed(Self.message(status))
        }
    }

    // MARK: - 信任设置字典

    /// 写入信任时附带的设置字典。
    ///
    /// 自签根证书传 `nil` 时系统按「信任根」写入；CA 签发的叶证书传 `nil` 同样
    /// 被当成「信任根」，对非根证书不成立，直接返回 errSecParam (-50)。
    /// 这类证书必须显式写 `kSecTrustSettingsResult = kSecTrustSettingsResultTrustAsRoot`，
    /// 系统才会接受并用它取代证书链判断。
    static func trustSettings(for certificate: SecCertificate) -> CFDictionary? {
        guard !isSelfSigned(certificate) else { return nil }
        return [
            kSecTrustSettingsResult as String:
                NSNumber(value: SecTrustSettingsResult.trustAsRoot.rawValue)
        ] as CFDictionary
    }

    /// 主体与签发者是否相同（自签）。
    static func isSelfSigned(_ certificate: SecCertificate) -> Bool {
        guard let subject = SecCertificateCopyNormalizedSubjectSequence(certificate) as Data?,
              let issuer = SecCertificateCopyNormalizedIssuerSequence(certificate) as Data? else {
            // 读不出发证信息时退回旧路径（nil），让系统自己判断。
            return true
        }
        return subject == issuer
    }

    // MARK: - 私有

    private func hasTrustSettings(_ certificate: SecCertificate, domain: CertificateTrustDomain) -> Bool {
        var settings: CFArray?
        let secDomain: SecTrustSettingsDomain = domain == .user ? .user : .admin
        let status = SecTrustSettingsCopyTrustSettings(certificate, secDomain, &settings)
        return status == errSecSuccess
    }

    private static func certificate(from pem: String) -> SecCertificate? {
        guard let block = PEM.decode(pem).first(where: { $0.label == "CERTIFICATE" }) else {
            return nil
        }
        return SecCertificateCreateWithData(nil, block.der as CFData)
    }

    private static func message(_ status: OSStatus) -> String {
        if let text = SecCopyErrorMessageString(status, nil) as String? {
            return "\(text) (status \(status))"
        }
        return "status \(status)"
    }
}

/// 测试用内存信任管理器。记录 add / remove 调用与当前状态，不碰系统设置。
public final class CertificateMemoryTrustManager: CertificateTrustManaging {

    public private(set) var statuses: [String: CertificateTrustStatus] = [:]
    public private(set) var addedDomains: [(String, CertificateTrustDomain)] = []
    public private(set) var removedDomains: [(String, CertificateTrustDomain)] = []
    public var failDomain: CertificateTrustDomain?
    public var failMessage = "模拟信任失败"
    /// 指向证书 PEM 的 key 用的是去掉空白后的前缀做标识；测试里通常只关心 domain。
    public var alwaysFailAdminMessage: String?

    public init() {}

    public func status(for certificatePEM: String) -> CertificateTrustStatus {
        statuses[key(for: certificatePEM)] ?? .untrusted
    }

    public func add(certificatePEM: String, domain: CertificateTrustDomain) async throws {
        if let failDomain, failDomain == domain {
            throw CertificateError.trustFailed(failMessage)
        }
        if domain == .admin, let message = alwaysFailAdminMessage {
            throw CertificateError.trustFailed(message)
        }
        addedDomains.append((certificatePEM, domain))
        let key = self.key(for: certificatePEM)
        var status = statuses[key] ?? .untrusted
        if domain == .user { status.userTrusted = true } else { status.adminTrusted = true }
        statuses[key] = status
    }

    public func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws {
        if let failDomain, failDomain == domain {
            throw CertificateError.trustFailed(failMessage)
        }
        removedDomains.append((certificatePEM, domain))
        let key = self.key(for: certificatePEM)
        var status = statuses[key] ?? .untrusted
        if domain == .user { status.userTrusted = false } else { status.adminTrusted = false }
        statuses[key] = status
    }

    public func seed(_ certificatePEM: String, status: CertificateTrustStatus) {
        statuses[key(for: certificatePEM)] = status
    }

    public func resetCalls() {
        addedDomains.removeAll()
        removedDomains.removeAll()
    }

    private func key(for pem: String) -> String {
        pem.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
