//
//  CertificateTrust.swift
//  Deep Sleep
//
//  证书信任设置：读取 / 写入 macOS Trust Settings。
//  - 当前用户域（kSecTrustSettingsDomainUser）：直接通过 Security API 写入，
//    不需要管理员授权，当前用户的 Mail / Safari / 命令行都会信任。
//  - 系统级管理员域（kSecTrustSettingsDomainAdmin）：需要 root，经特权助手
//    的 addTrustedCertificate / removeTrustedCertificate 命令写入，所有用户生效。
//    助手不可用时由服务层自动退回用户域并在界面说明原因。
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
        switch domain {
        case .user:
            let status = SecTrustSettingsSetTrustSettings(certificate, .user, nil)
            guard status == errSecSuccess else {
                throw CertificateError.trustFailed(Self.message(status))
            }
        case .admin:
            let der = SecCertificateCopyData(certificate) as Data
            let response = try await sendHelper(command: .addTrustedCertificate, der: der)
            guard response.success else {
                throw CertificateError.trustFailed(response.message)
            }
        }
    }

    public func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws {
        guard let certificate = Self.certificate(from: certificatePEM) else {
            throw CertificateError.invalidCertificate(L10n.t("找不到 PEM 证书内容"))
        }
        switch domain {
        case .user:
            let status = SecTrustSettingsRemoveTrustSettings(certificate, .user)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw CertificateError.trustFailed(Self.message(status))
            }
        case .admin:
            let der = SecCertificateCopyData(certificate) as Data
            let response = try await sendHelper(command: .removeTrustedCertificate, der: der)
            guard response.success else {
                throw CertificateError.trustFailed(response.message)
            }
        }
    }

    // MARK: - 私有

    private func hasTrustSettings(_ certificate: SecCertificate, domain: CertificateTrustDomain) -> Bool {
        var settings: CFArray?
        let secDomain: SecTrustSettingsDomain = domain == .user ? .user : .admin
        let status = SecTrustSettingsCopyTrustSettings(certificate, secDomain, &settings)
        return status == errSecSuccess
    }

    private func sendHelper(command: HelperCommand, der: Data) async throws -> HelperResponse {
        do {
            return try await HelperClient.shared.send(
                HelperRequest(command: command, arguments: [
                    "certificate": der.base64EncodedString()
                ]),
                timeout: 12
            )
        } catch {
            throw CertificateError.trustFailed(error.localizedDescription)
        }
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
