//
//  test-certificate-trust.swift
//  DeepSleep 回归测试
//
//  证书信任设置字典：
//  - 自签 CA 走 nil（系统按「信任根」写入）；
//  - CA 签发的叶证书不能传 nil（系统会按「信任根」解释，返回 errSecParam -50），
//    必须显式写 kSecTrustSettingsResult = kSecTrustSettingsResultTrustAsRoot。
//  只检查生成的字典形状与自签判定，不写系统信任设置。
//

import Foundation
import Security

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
    }
}

private func secCertificate(fromPEM pem: String) -> SecCertificate? {
    let base64 = pem.split(whereSeparator: { $0.isNewline })
        .filter { !$0.hasPrefix("-----") }
        .joined()
    guard let der = Data(base64Encoded: base64, options: [.ignoreUnknownCharacters]) else { return nil }
    return SecCertificateCreateWithData(nil, der as CFData)
}

@main
struct CertificateTrustTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_797_422_400)
        let engine = X509CertificateEngine()

        let caSubject = CertificateSubject(commonName: "Deep Sleep Trust Test CA",
                                           organization: "Skyc8266",
                                           organizationalUnit: "Tools",
                                           country: "CN")
        let caMaterial = try engine.generateAuthority(subject: caSubject,
                                                      algorithm: .rsa2048,
                                                      validityDays: 3650,
                                                      now: now)
        let ca = CertificateAuthority(
            name: "DS Trust Test CA",
            subject: caSubject,
            keyAlgorithm: .rsa2048,
            validityDays: 3650,
            renewBeforeDays: 30,
            autoRenew: true,
            certificatePEM: caMaterial.certificatePEM,
            serialHex: caMaterial.serialHex,
            subjectKeyIdentifierHex: caMaterial.subjectKeyIdentifierHex,
            createdAt: now,
            notBefore: caMaterial.notBefore,
            notAfter: caMaterial.notAfter)

        let leafSubject = CertificateSubject(commonName: "Skyc8266",
                                             organization: "Skyc8266",
                                             organizationalUnit: "Code Signing",
                                             country: "CN")
        let leaf = try engine.issueCertificate(
            authority: ca,
            authorityPrivateKeyPKCS1: caMaterial.privateKeyPKCS1,
            subject: leafSubject,
            purpose: .codeSigning,
            sanDNS: [],
            sanIP: [],
            sanEmails: [],
            validityDays: 365,
            now: now)

        guard let caCertificate = secCertificate(fromPEM: caMaterial.certificatePEM),
              let leafCertificate = secCertificate(fromPEM: leaf.certificatePEM) else {
            print("[失败] 生成的证书无法转成 SecCertificate")
            exit(1)
        }

        check("CA 判定为自签", CertificateTrustManager.isSelfSigned(caCertificate))
        check("CA 签发的叶证书判定为非自签", !CertificateTrustManager.isSelfSigned(leafCertificate))

        check("自签 CA 的信任设置是 nil（沿用旧路径）",
              CertificateTrustManager.trustSettings(for: caCertificate) == nil)

        let leafSettings = CertificateTrustManager.trustSettings(for: leafCertificate) as? [String: Any]
        check("叶证书带信任设置字典", leafSettings != nil)
        let result = leafSettings?[kSecTrustSettingsResult as String] as? NSNumber
        check("叶证书显式写 TrustAsRoot",
              result?.uint32Value == SecTrustSettingsResult.trustAsRoot.rawValue,
              "实际 \(String(describing: result))")
        check("TrustAsRoot 的原始值不是 TrustRoot",
              result?.uint32Value != SecTrustSettingsResult.trustRoot.rawValue)

        print("测试结论: \(failed == 0 ? "全部通过" : "有失败项")")
        exit(failed == 0 ? 0 : 1)
    }
}
