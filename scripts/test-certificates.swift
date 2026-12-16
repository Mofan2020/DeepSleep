//
//  test-certificates.swift
//  DeepSleep 回归测试
//
//  X.509 证书引擎：ASN.1 / PEM、RSA 密钥生成、自签 CA、四种用途的叶子证书、
//  扩展字段、签名校验、导入自签名 CA（PKCS#1 / PKCS#8）、续期与校验规则。
//  使用真实 Security 密钥（不联网、不写钥匙串、不写用户文件）。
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

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

private func issueDays(_ material: IssuedCertificateMaterial) -> Int {
    Int((material.notAfter.timeIntervalSince(material.notBefore) / 86_400).rounded())
}

@main
struct CertificateTests {
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_797_422_400)
        let engine = X509CertificateEngine()

        // MARK: 基础校验规则
        checkEqual("邮箱合法", true, CertificateValidator.isValidEmail("alice@example.com"))
        checkEqual("邮箱缺少域名", false, CertificateValidator.isValidEmail("alice@"))
        checkEqual("邮箱含空格", false, CertificateValidator.isValidEmail("a lice@example.com"))
        checkEqual("DNS 通配符合法", true, CertificateValidator.isValidDNSName("*.example.com"))
        checkEqual("DNS 单标签拒绝", false, CertificateValidator.isValidDNSName("localhost"))
        checkEqual("DNS 非法字符", false, CertificateValidator.isValidDNSName("bad_name.example.com"))
        checkEqual("IPv4 归一化", Data([192, 168, 1, 10]), CertificateValidator.normalizedIP("192.168.1.10"))
        checkEqual("IPv6 归一化长度", 16, CertificateValidator.normalizedIP("2001:db8::1")?.count)
        checkEqual("非法 IP 拒绝", nil, CertificateValidator.normalizedIP("999.1.1.1"))
        checkEqual("列表拆分去重", ["a.com", "b.com"],
                   CertificateValidator.normalizedList(CertificateValidator.splitInputList("a.com, b.com；a.com\n")))
        check("默认续期天数小于有效期", CertificatePurpose.tlsServer.defaultValidityDays > 30)
        check("无 CA 时有效期合法", CertificateValidator.issues(
            forCertificatePurpose: .tlsServer,
            subject: CertificateSubject(commonName: "example.com"),
            displayName: "TLS",
            sanDNS: ["example.com"], sanIP: [], sanEmails: [],
            validityDays: 365, renewBeforeDays: 30, autoRenew: true,
            issuer: nil, now: now).isEmpty)
        check("TLS 缺 SAN 报错", !CertificateValidator.issues(
            forCertificatePurpose: .tlsServer,
            subject: CertificateSubject(commonName: "example.com"),
            displayName: "TLS",
            sanDNS: [], sanIP: [], sanEmails: [],
            validityDays: 365, renewBeforeDays: 30, autoRenew: true,
            issuer: nil, now: now).isEmpty)
        check("续期天数大于有效期报错", !CertificateValidator.issues(
            subject: CertificateSubject(commonName: "x"),
            displayName: "x", validityDays: 10, renewBeforeDays: 30, autoRenew: true).isEmpty)

        // MARK: ASN.1 / PEM 基础
        checkEqual("短长度编码", Data([0x05]), ASN1.length(5))
        checkEqual("长长度编码", Data([0x81, 128]), ASN1.length(128))
        checkEqual("OID 编码并还原", "2.5.29.17", try DERParser.parse(ASN1.oid([2, 5, 29, 17])).oidString())
        checkEqual("OID 2.999.3 编码并还原", "2.999.3", try DERParser.parse(ASN1.oid([2, 999, 3])).oidString())
        let pemText = PEM.encode(Data([0x30, 0x00]), label: "CERTIFICATE")
        checkEqual("PEM 编解码往返", Data([0x30, 0x00]), PEM.decode(pemText).first?.der)
        checkEqual("UTCTime 解析", Int(now.timeIntervalSince1970),
                   Int(try DERParser.parse(ASN1.utcTime(now)).timeValue().timeIntervalSince1970))
        let future = Date(timeIntervalSince1970: 2_700_000_000)
        checkEqual("Year 2050 后用 GeneralizedTime", ASN1.tagGeneralizedTime,
                   try DERParser.parse(ASN1.time(future)).tag)
        checkEqual("整数补前导零", Data([0x02, 0x02, 0x00, 0x80]),
                   ASN1.integer(Data([0x80])))

        // MARK: 生成 CA
        let caSubject = CertificateSubject(commonName: "Deep Sleep Test Root CA",
                                           organization: "Skyc8266",
                                           organizationalUnit: "Tools",
                                           country: "cn",
                                           emailAddress: "ca@example.com")
        let caMaterial = try engine.generateAuthority(subject: caSubject,
                                                      algorithm: .rsa2048,
                                                      validityDays: 3650,
                                                      now: now)
        let parsedCA = try X509CertificateParser.parsePEM(caMaterial.certificatePEM)
        check("CA 解析成功", parsedCA.isCA)
        checkEqual("CA 主题 CN", "Deep Sleep Test Root CA", parsedCA.subject.commonName)
        checkEqual("CA 国家大写归一", "CN", parsedCA.subject.country)
        checkEqual("CA KeyUsage 含 keyCertSign / cRLSign", Set([5, 6]), parsedCA.keyUsageBits)
        checkEqual("CA pathlen 0", 0, parsedCA.pathLenConstraint)
        check("CA 自签名验证", try CertificateKeyTools.verify(
            data: parsedCA.tbsRaw, signature: parsedCA.signatureBytes,
            publicKeyPKCS1: parsedCA.publicKeyBits, bits: 2048,
            signatureOID: parsedCA.signatureAlgorithmOID))
        checkEqual("CA SKI 与计算一致", caMaterial.subjectKeyIdentifierHex,
                   CertificateValidator.hexString(parsedCA.subjectKeyIdentifier ?? Data()))
        checkEqual("CA 有效期", 3650, issueDays(caMaterial))
        check("CA 序列号非零", caMaterial.serialHex != String(repeating: "0", count: 32))
        check("CA 密钥为 PKCS#1", (try? CertificateKeyTools.bits(fromPKCS1PrivateKey: caMaterial.privateKeyPKCS1)) == 2048)
        let caCertificate = try X509CertificateParser.parsePEM(caMaterial.certificatePEM)
        check("SecCertificate 能解析生成的 DER", SecCertificateCreateWithData(nil, caCertificate.der as CFData) != nil)
        checkEqual("CA 的 issuer 与 subject 相同", caCertificate.issuerRaw, caCertificate.subjectRaw)
        checkEqual("CA AKI 等于 SKI", caCertificate.subjectKeyIdentifier, caCertificate.authorityKeyIdentifier)

        let ca = CertificateAuthority(
            name: "DS Test CA",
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
            notAfter: caMaterial.notAfter
        )

        // MARK: TLS 叶子
        let tlsSubject = CertificateSubject(commonName: "example.com",
                                            organization: "Skyc8266",
                                            organizationalUnit: "Home",
                                            country: "CN")
        let tls = try engine.issueCertificate(
            authority: ca,
            authorityPrivateKeyPKCS1: caMaterial.privateKeyPKCS1,
            subject: tlsSubject,
            purpose: .tlsServer,
            sanDNS: ["example.com", "*.example.com"],
            sanIP: ["192.168.1.10", "2001:db8::1"],
            sanEmails: ["ignored@example.com"],
            validityDays: 365,
            now: now
        )
        let parsedTLS = try X509CertificateParser.parsePEM(tls.certificatePEM)
        check("TLS 叶子不是 CA", !parsedTLS.isCA)
        checkEqual("TLS 有效期", 365, issueDays(tls))
        checkEqual("TLS SAN DNS", ["example.com", "*.example.com"], parsedTLS.sanDNS)
        checkEqual("TLS SAN IP 归一化", ["192.168.1.10", "2001:db8::1"], parsedTLS.sanIP)
        checkEqual("TLS 不写邮箱 SAN", [], parsedTLS.sanEmails)
        checkEqual("TLS EKU", ["1.3.6.1.5.5.7.3.1"], parsedTLS.extendedKeyUsageOIDs)
        checkEqual("TLS KeyUsage", Set([0, 2]), parsedTLS.keyUsageBits)
        checkEqual("TLS issuer 等于 CA subject", parsedCA.subjectRaw, parsedTLS.issuerRaw)
        checkEqual("TLS AKI 等于 CA SKI", parsedCA.subjectKeyIdentifier, parsedTLS.authorityKeyIdentifier)
        check("TLS 叶子签名验证", try CertificateKeyTools.verify(
            data: parsedTLS.tbsRaw, signature: parsedTLS.signatureBytes,
            publicKeyPKCS1: parsedCA.publicKeyBits, bits: 2048,
            signatureOID: parsedTLS.signatureAlgorithmOID))
        let tlsKeybits = try CertificateKeyTools.bits(fromPKCS1PrivateKey: tls.privateKeyPKCS1)
        checkEqual("叶子密钥 2048", 2048, tlsKeybits)
        let tlsPubFromKey = try CertificateKeyTools.publicKeyPKCS1(fromPrivateKeyPKCS1: tls.privateKeyPKCS1, bits: 2048)
        check("叶子私钥与公钥匹配", tlsPubFromKey == parsedTLS.publicKeyBits)

        // MARK: 电邮 / 文档 / 代码
        let emailMaterial = try engine.issueCertificate(
            authority: ca,
            authorityPrivateKeyPKCS1: caMaterial.privateKeyPKCS1,
            subject: CertificateSubject(commonName: "Alice", emailAddress: "alice@example.com"),
            purpose: .email,
            sanDNS: ["ignored.example.com"],
            sanIP: ["10.0.0.1"],
            sanEmails: ["alice@example.com", "alice.work@example.com"],
            validityDays: 365,
            now: now
        )
        let parsedEmail = try X509CertificateParser.parsePEM(emailMaterial.certificatePEM)
        checkEqual("电邮 EKU", ["1.3.6.1.5.5.7.3.4"], parsedEmail.extendedKeyUsageOIDs)
        checkEqual("电邮 KeyUsage", Set([0, 1, 2]), parsedEmail.keyUsageBits)
        checkEqual("电邮 SAN 邮箱", ["alice@example.com", "alice.work@example.com"], parsedEmail.sanEmails)
        checkEqual("电邮不写 DNS/IP SAN", [], parsedEmail.sanDNS + parsedEmail.sanIP)
        check("电邮签名验证", try CertificateKeyTools.verify(
            data: parsedEmail.tbsRaw, signature: parsedEmail.signatureBytes,
            publicKeyPKCS1: parsedCA.publicKeyBits, bits: 2048,
            signatureOID: parsedEmail.signatureAlgorithmOID))

        let documentMaterial = try engine.issueCertificate(
            authority: ca,
            authorityPrivateKeyPKCS1: caMaterial.privateKeyPKCS1,
            subject: CertificateSubject(commonName: "Document Signer", organization: "Skyc8266"),
            purpose: .document,
            sanDNS: [], sanIP: [], sanEmails: [],
            validityDays: 365,
            now: now
        )
        let parsedDocument = try X509CertificateParser.parsePEM(documentMaterial.certificatePEM)
        checkEqual("文档 EKU", ["1.3.6.1.5.5.7.3.36"], parsedDocument.extendedKeyUsageOIDs)
        checkEqual("文档 KeyUsage", Set([0, 1]), parsedDocument.keyUsageBits)
        checkEqual("文档无 SAN", [], parsedDocument.sanDNS + parsedDocument.sanIP + parsedDocument.sanEmails)

        let codeMaterial = try engine.issueCertificate(
            authority: ca,
            authorityPrivateKeyPKCS1: caMaterial.privateKeyPKCS1,
            subject: CertificateSubject(commonName: "Code Signer"),
            purpose: .codeSigning,
            sanDNS: [], sanIP: [], sanEmails: [],
            validityDays: 90,
            now: now
        )
        let parsedCode = try X509CertificateParser.parsePEM(codeMaterial.certificatePEM)
        checkEqual("代码 EKU", ["1.3.6.1.5.5.7.3.3"], parsedCode.extendedKeyUsageOIDs)
        checkEqual("代码 KeyUsage", Set([0]), parsedCode.keyUsageBits)
        checkEqual("代码有效期", 90, issueDays(codeMaterial))

        // MARK: CA 续期（同一把私钥）
        let renewedCA = try engine.renewAuthority(authority: ca,
                                                  privateKeyPKCS1: caMaterial.privateKeyPKCS1,
                                                  validityDays: 3650,
                                                  now: now.addingTimeInterval(86_400))
        let parsedRenewed = try X509CertificateParser.parsePEM(renewedCA.certificatePEM)
        check("CA 续期保留公钥", parsedRenewed.publicKeyBits == parsedCA.publicKeyBits)
        check("CA 续期换序列号", renewedCA.serialHex != caMaterial.serialHex)
        check("CA 续期重算有效期", renewedCA.notAfter > caMaterial.notAfter)
        let renewedVerified = try CertificateKeyTools.verify(
            data: parsedRenewed.tbsRaw, signature: parsedRenewed.signatureBytes,
            publicKeyPKCS1: parsedRenewed.publicKeyBits, bits: 2048,
            signatureOID: parsedRenewed.signatureAlgorithmOID)
        check("CA 续期仍自签名有效", parsedRenewed.issuerRaw == parsedRenewed.subjectRaw && renewedVerified)

        // MARK: PKCS#8 与导入校验
        let pkcs8 = CertificateKeyTools.pkcs8PEM(fromPKCS1: caMaterial.privateKeyPKCS1)
        let extracted = try CertificateKeyTools.extractPKCS1(from: Data(pkcs8.utf8))
        checkEqual("PKCS#8 解回原 PKCS#1", caMaterial.privateKeyPKCS1, extracted)
        let pkcs1PEM = PEM.encode(caMaterial.privateKeyPKCS1, label: "RSA PRIVATE KEY")
        checkEqual("PKCS#1 PEM 可识别", caMaterial.privateKeyPKCS1,
                   try CertificateKeyTools.extractPKCS1(from: Data(pkcs1PEM.utf8)))
        let pkcs8DER = PEM.decode(pkcs8).first?.der ?? Data()
        check("识别 PKCS#8 DER", CertificateKeyTools.isPKCS8(pkcs8DER))
        check("PKCS#1 不误判为 PKCS#8", !CertificateKeyTools.isPKCS8(caMaterial.privateKeyPKCS1))
        let inspected = try engine.inspectAuthority(certificateData: Data(caMaterial.certificatePEM.utf8),
                                                    privateKeyData: Data(pkcs8.utf8))
        checkEqual("导入 CA 主题", "Deep Sleep Test Root CA", inspected.subject.commonName)
        checkEqual("导入 CA 算法", CertificateKeyAlgorithm.rsa2048, inspected.keyAlgorithm)
        checkEqual("导入 CA 私钥", caMaterial.privateKeyPKCS1, inspected.privateKeyPKCS1)
        checkEqual("导入 CA 序列号", caMaterial.serialHex, inspected.serialHex)

        let otherKey = try CertificateKeyTools.generateRSAKeyMaterial(bits: 2048)
        let otherPEM = CertificateKeyTools.pkcs8PEM(fromPKCS1: otherKey)
        do {
            _ = try engine.inspectAuthority(certificateData: Data(caMaterial.certificatePEM.utf8),
                                            privateKeyData: Data(otherPEM.utf8))
            check("导入私钥不匹配被拒", false)
        } catch CertificateError.keyMismatch {
            check("导入私钥不匹配被拒", true)
        } catch {
            check("导入私钥不匹配被拒", false, "错误类型不对：\(error)")
        }

        let leafPEM = tls.certificatePEM
        do {
            _ = try engine.inspectAuthority(certificateData: Data(leafPEM.utf8),
                                            privateKeyData: Data(CertificateKeyTools.pkcs8PEM(fromPKCS1: tls.privateKeyPKCS1).utf8))
            check("导入非 CA 证书被拒", false)
        } catch CertificateError.invalidCertificate {
            check("导入非 CA 证书被拒", true)
        } catch {
            check("导入非 CA 证书被拒", false, "错误类型不对：\(error)")
        }

        // 用不匹配的私钥签发必须被拒（密钥一致性检查）。
        do {
            _ = try engine.issueCertificate(
                authority: ca,
                authorityPrivateKeyPKCS1: otherKey,
                subject: tlsSubject,
                purpose: .tlsServer,
                sanDNS: ["example.com"], sanIP: [], sanEmails: [],
                validityDays: 10, now: now
            )
            check("错误 CA 私钥不能签发", false)
        } catch CertificateError.keyMismatch {
            check("错误 CA 私钥不能签发", true)
        } catch {
            check("错误 CA 私钥不能签发", false, "错误类型不对：\(error)")
        }

        // 带密码私钥与不支持的密钥长度给出明确错误。
        do {
            _ = try CertificateKeyTools.extractPKCS1(from: Data("-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----\n".utf8))
            check("加密私钥被拒", false)
        } catch CertificateError.invalidPrivateKey {
            check("加密私钥被拒", true)
        } catch {
            check("加密私钥被拒", false, "\(error)")
        }

        print("")
        print(failed == 0 ? "测试结论: 全部通过" : "测试结论: \(failed) 项失败")
        exit(failed == 0 ? 0 : 1)
    }
}
