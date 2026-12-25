//
//  test-trustme-service.swift
//  Deep Sleep 回归测试
//
//  TrustMeService 的真实钥匙串扫描：只读属性、条目引用与 ACL 元数据，不请求密文，
//  不会触发任何系统授权弹窗。用桩替代证书中心依赖，避免写真实信任设置。
//

import Foundation
import Security

// MARK: - 最小桩（只给 TrustMeService 编译用）

public enum CertificateTrustDomain: Sendable {
    case user
    case admin
    public var title: String { self == .user ? "user" : "admin" }
}

public struct CertificateTrustStatus: Sendable {
    public var userTrusted: Bool
    public var adminTrusted: Bool
}

public protocol CertificateTrustManaging {
    func status(for certificatePEM: String) -> CertificateTrustStatus
    func add(certificatePEM: String, domain: CertificateTrustDomain) async throws
    func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws
}

public struct CertificateTrustManager: CertificateTrustManaging {
    public init() {}
    public func status(for certificatePEM: String) -> CertificateTrustStatus {
        CertificateTrustStatus(userTrusted: false, adminTrusted: false)
    }
    public func add(certificatePEM: String, domain: CertificateTrustDomain) async throws {}
    public func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws {}
}

public struct StubSubject {
    public var commonName: String
}

public struct StubAuthority {
    public var name: String
    public var subject: StubSubject
    public var certificatePEM: String
    public var trustUserDomain: Bool = false
    public var trustAdminDomain: Bool = false
    public init(name: String, subject: StubSubject, certificatePEM: String,
                trustUserDomain: Bool = false, trustAdminDomain: Bool = false) {
        self.name = name
        self.subject = subject
        self.certificatePEM = certificatePEM
        self.trustUserDomain = trustUserDomain
        self.trustAdminDomain = trustAdminDomain
    }
}

public final class CertificateService {
    public static let shared = CertificateService()
    public var authorities: [StubAuthority] = []
    public init() {}
}

// MARK: - 测试

@MainActor
@main
struct TrustMeServiceTests {

    static func main() async {
        var passed = 0
        var failed = 0
        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                passed += 1
                print("[通过] \(name)")
            } else {
                failed += 1
                print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
            }
        }

        let service = TrustMeService(trustManager: CertificateTrustManager())
        service.refreshAll()

        check("扫描后不在扫描态", !service.scanning)
        check("更新后不在授权态", !service.authorizing)
        let allPrefixed = service.keychainItems.allSatisfy {
            TrustMePolicy.isDeepSleepService($0.service)
        }
        check("只列出 Deep Sleep 命名空间条目", allPrefixed,
              service.keychainItems.map(\.service).joined(separator: ","))
        check("条目 id 唯一", Set(service.keychainItems.map(\.id)).count == service.keychainItems.count)
        check("ACL 数据自洽", service.keychainItems.allSatisfy { item in
            item.acl.aclCount >= 0
                && item.acl.matchedACLCount <= item.acl.aclCount
                && item.acl.openACLCount <= item.acl.aclCount
                && (item.acl.matchedACLCount > 0) == item.acl.authorized
        })

        // 证书列表：允许为空（没有签名身份的机器），但一旦有内容必须结构完整。
        check("证书 PEM 完整", service.certificates.allSatisfy {
            $0.certificatePEM.hasPrefix("-----BEGIN CERTIFICATE-----")
                && $0.certificatePEM.contains("-----END CERTIFICATE-----")
        })
        check("证书 id 唯一", Set(service.certificates.map(\.id)).count == service.certificates.count)

        // 扫描两次结果稳定（不依赖顺序以外的状态）。
        let servicesBefore = service.keychainItems.map(\.id).sorted()
        service.refreshKeychain()
        let servicesAfter = service.keychainItems.map(\.id).sorted()
        check("重复扫描条目集合一致", servicesBefore == servicesAfter)

        // 本机有 CN=Skyc8266 的代码签名身份时，必须列入「代码签名身份私钥」条目。
        var hasIdentity = false
        let idQuery: [String: Any] = [kSecClass as String: kSecClassIdentity,
                                       kSecReturnRef as String: true,
                                       kSecMatchLimit as String: kSecMatchLimitAll]
        var idResult: CFTypeRef?
        if SecItemCopyMatching(idQuery as CFDictionary, &idResult) == errSecSuccess,
           let identities = idResult as? [SecIdentity] {
            for identity in identities {
                var cert: SecCertificate?
                if SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert {
                    var cn: CFString?
                    SecCertificateCopyCommonName(cert, &cn)
                    if (cn as String? ?? "").lowercased() == "skyc8266" { hasIdentity = true }
                }
            }
        }
        if hasIdentity {
            let identityItems = service.keychainItems.filter { $0.service == TrustMePolicy.signingIdentityService }
            check("代码签名身份私钥进入扫描列表", !identityItems.isEmpty)
            check("身份私钥条目带 ACL 摘要", identityItems.allSatisfy { $0.acl.aclCount > 0 })
        } else {
            print("[跳过] 本机没有 CN=Skyc8266 的身份")
        }

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
