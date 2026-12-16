//
//  X509Certificate.swift
//  Deep Sleep
//
//  原生 X.509 证书签发：用 Security 生成 RSA 密钥并签名，证书本身用最小 DER
//  构造器拼装（TBS + SHA-256 with RSA）。不依赖 openssl 命令；签名与验证都走
//  SecKey，测试直接覆盖 DER、扩展、签名与自签名导入校验。
//

import Foundation
import Security
import CryptoKit

// MARK: - 生成结果与导入检查

public struct IssuedCertificateMaterial: Equatable, Sendable {
    public var certificatePEM: String
    public var serialHex: String
    public var subjectKeyIdentifierHex: String
    public var notBefore: Date
    public var notAfter: Date
    /// 新建证书时是新生成的私钥（PKCS#1 DER）；续期 CA 时是原私钥。
    public var privateKeyPKCS1: Data

    public init(certificatePEM: String,
                serialHex: String,
                subjectKeyIdentifierHex: String,
                notBefore: Date,
                notAfter: Date,
                privateKeyPKCS1: Data) {
        self.certificatePEM = certificatePEM
        self.serialHex = serialHex
        self.subjectKeyIdentifierHex = subjectKeyIdentifierHex
        self.notBefore = notBefore
        self.notAfter = notAfter
        self.privateKeyPKCS1 = privateKeyPKCS1
    }
}

public struct ImportedAuthorityMaterial: Equatable, Sendable {
    public var subject: CertificateSubject
    public var keyAlgorithm: CertificateKeyAlgorithm
    public var certificatePEM: String
    public var serialHex: String
    public var subjectKeyIdentifierHex: String
    public var notBefore: Date
    public var notAfter: Date
    public var privateKeyPKCS1: Data
}

public protocol CertificateEngineProtocol {
    func generateAuthority(subject: CertificateSubject,
                           algorithm: CertificateKeyAlgorithm,
                           validityDays: Int,
                           now: Date) throws -> IssuedCertificateMaterial

    func renewAuthority(authority: CertificateAuthority,
                        privateKeyPKCS1: Data,
                        validityDays: Int,
                        now: Date) throws -> IssuedCertificateMaterial

    func issueCertificate(authority: CertificateAuthority,
                          authorityPrivateKeyPKCS1: Data,
                          subject: CertificateSubject,
                          purpose: CertificatePurpose,
                          sanDNS: [String],
                          sanIP: [String],
                          sanEmails: [String],
                          validityDays: Int,
                          now: Date) throws -> IssuedCertificateMaterial

    func inspectAuthority(certificateData: Data,
                          privateKeyData: Data) throws -> ImportedAuthorityMaterial

    /// 从 PEM / DER 文本中取出 PKCS#1 私钥并返回位数。
    func normalizePrivateKey(_ data: Data) throws -> (pkcs1: Data, bits: Int)
}

// MARK: - 证书字段解析

public struct ParsedCertificate: Equatable, Sendable {
    public var der: Data
    public var tbsRaw: Data
    public var serialBytes: Data
    public var signatureAlgorithmOID: String
    public var signatureBytes: Data
    public var issuerRaw: Data
    public var subjectRaw: Data
    public var subject: CertificateSubject
    public var notBefore: Date
    public var notAfter: Date
    public var spkiRaw: Data
    public var publicKeyOID: String
    public var publicKeyBits: Data
    public var subjectKeyIdentifier: Data?
    public var authorityKeyIdentifier: Data?
    public var isCA: Bool
    public var pathLenConstraint: Int?
    public var keyUsageBits: Set<Int>
    public var extendedKeyUsageOIDs: [String]
    public var sanDNS: [String]
    public var sanIP: [String]
    public var sanEmails: [String]
}

public enum X509CertificateParser {

    public static func parsePEM(_ pem: String) throws -> ParsedCertificate {
        guard let block = PEM.decode(pem).first(where: { $0.label == "CERTIFICATE" }) else {
            throw CertificateError.invalidCertificate(L10n.t("找不到 PEM 证书内容"))
        }
        return try parseDER(block.der)
    }

    public static func parseDER(_ der: Data) throws -> ParsedCertificate {
        do {
            let root = try DERParser.parse(der)
            guard root.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
            let top = try root.children()
            guard top.count == 3 else { throw ASN1Error.unexpectedStructure }
            let tbs = top[0]
            let sigAlg = top[1]
            let sigValue = top[2]
            guard tbs.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
            let sigAlgChildren = try sigAlg.children()
            guard let sigOID = try sigAlgChildren.first?.oidString() else { throw ASN1Error.unexpectedStructure }
            let signatureBytes = try sigValue.bitStringBytes().bytes

            let tbsChildren = try tbs.children()
            var index = 0
            if let first = tbsChildren.first, first.tag == 0xA0 { index += 1 }
            guard index + 6 <= tbsChildren.count else { throw ASN1Error.unexpectedStructure }
            let serialNode = tbsChildren[index]; index += 1
            _ = tbsChildren[index]; index += 1 // tbs signature algorithm
            let issuerNode = tbsChildren[index]; index += 1
            let validityNode = tbsChildren[index]; index += 1
            let subjectNode = tbsChildren[index]; index += 1
            let spkiNode = tbsChildren[index]; index += 1

            var extensionsNode: DERNode?
            while index < tbsChildren.count {
                let node = tbsChildren[index]
                if node.tag == 0xA3 { extensionsNode = node }
                index += 1
            }

            let serialBytes = try serialNode.positiveIntegerBytes()
            let validityChildren = try validityNode.children()
            guard validityChildren.count == 2 else { throw ASN1Error.unexpectedStructure }
            let notBefore = try validityChildren[0].timeValue()
            let notAfter = try validityChildren[1].timeValue()

            let subject = try parseName(subjectNode)
            let (spkiRaw, pubOID, pubBits) = try parseSPKI(spkiNode)

            var subjectKeyIdentifier: Data?
            var authorityKeyIdentifier: Data?
            var isCA = false
            var pathLen: Int?
            var keyUsage: Set<Int> = []
            var eku: [String] = []
            var dns: [String] = []
            var ips: [String] = []
            var emails: [String] = []

            if let extensionsNode {
                let wrapper = try DERParser.parse(extensionsNode.content)
                guard wrapper.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
                for ext in try wrapper.children() {
                    let items = try ext.children()
                    guard items.count >= 2 else { continue }
                    let oid = try items[0].oidString()
                    var valueNode = items[items.count - 1]
                    if items.count == 3 { valueNode = items[2] }
                    let critical = items.count == 3 ? (try? items[1].boolValue()) ?? false : false
                    _ = critical
                    guard valueNode.tag == ASN1.tagOctetString else { continue }
                    let value = try DERParser.parse(valueNode.content)
                    switch oid {
                    case "2.5.29.14":
                        if value.tag == ASN1.tagOctetString { subjectKeyIdentifier = value.content }
                    case "2.5.29.35":
                        if let children = try? value.children(),
                           let kid = children.first(where: { $0.tag == 0x80 }) {
                            authorityKeyIdentifier = kid.content
                        }
                    case "2.5.29.19":
                        if value.tag == ASN1.tagSequence {
                            var sawCA = false
                            for child in try value.children() {
                                if child.tag == ASN1.tagBoolean, let flag = try? child.boolValue() {
                                    sawCA = flag
                                } else if child.tag == ASN1.tagInteger, let number = try? child.integerValue() {
                                    pathLen = number
                                }
                            }
                            isCA = sawCA
                        }
                    case "2.5.29.15":
                        if let bit = try? value.bitStringBytes() {
                            keyUsage = usageBits(bit.bytes, unusedBits: bit.unusedBits)
                        }
                    case "2.5.29.37":
                        if value.tag == ASN1.tagSequence {
                            for child in try value.children() {
                                if let oidValue = try? child.oidString() { eku.append(oidValue) }
                            }
                        }
                    case "2.5.29.17":
                        if value.tag == ASN1.tagSequence {
                            for child in try value.children() {
                                switch child.tag {
                                case 0x81:
                                    if let text = String(data: child.content, encoding: .utf8) { emails.append(text) }
                                case 0x82:
                                    if let text = String(data: child.content, encoding: .utf8) { dns.append(text) }
                                case 0x87:
                                    if let text = ipString(child.content) { ips.append(text) }
                                default:
                                    break
                                }
                            }
                        }
                    default:
                        break
                    }
                }
            }

            return ParsedCertificate(
                der: der,
                tbsRaw: tbs.raw,
                serialBytes: serialBytes,
                signatureAlgorithmOID: sigOID,
                signatureBytes: signatureBytes,
                issuerRaw: issuerNode.raw,
                subjectRaw: subjectNode.raw,
                subject: subject,
                notBefore: notBefore,
                notAfter: notAfter,
                spkiRaw: spkiRaw,
                publicKeyOID: pubOID,
                publicKeyBits: pubBits,
                subjectKeyIdentifier: subjectKeyIdentifier,
                authorityKeyIdentifier: authorityKeyIdentifier,
                isCA: isCA,
                pathLenConstraint: pathLen,
                keyUsageBits: keyUsage,
                extendedKeyUsageOIDs: eku,
                sanDNS: dns,
                sanIP: ips,
                sanEmails: emails
            )
        } catch let error as CertificateError {
            throw error
        } catch {
            throw CertificateError.invalidCertificate(error.localizedDescription)
        }
    }

    private static func parseName(_ node: DERNode) throws -> CertificateSubject {
        guard node.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
        var subject = CertificateSubject()
        for rdn in try node.children() {
            guard rdn.tag == ASN1.tagSet else { continue }
            for attribute in try rdn.children() {
                let items = try attribute.children()
                guard items.count == 2, let oid = try? items[0].oidString() else { continue }
                let value = (try? items[1].stringValue()) ?? ""
                switch oid {
                case "2.5.4.3": subject.commonName = value
                case "2.5.4.10": subject.organization = value
                case "2.5.4.11": subject.organizationalUnit = value
                case "2.5.4.6": subject.country = value.uppercased()
                case "1.2.840.113549.1.9.1": subject.emailAddress = value
                default: break
                }
            }
        }
        return subject
    }

    private static func parseSPKI(_ node: DERNode) throws -> (raw: Data, oid: String, bits: Data) {
        guard node.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
        let children = try node.children()
        guard children.count == 2 else { throw ASN1Error.unexpectedStructure }
        let algorithmChildren = try children[0].children()
        guard let oid = try algorithmChildren.first?.oidString() else { throw ASN1Error.unexpectedStructure }
        let bits = try children[1].bitStringBytes().bytes
        return (node.raw, oid, bits)
    }

    private static func usageBits(_ bytes: Data, unusedBits: UInt8) -> Set<Int> {
        var result = Set<Int>()
        let totalBits = bytes.count * 8 - Int(unusedBits)
        let array = [UInt8](bytes)
        for index in 0..<max(0, totalBits) {
            let byte = array[index / 8]
            let mask: UInt8 = 0x80 >> (index % 8)
            if byte & mask != 0 { result.insert(index) }
        }
        return result
    }

    private static func ipString(_ data: Data) -> String? {
        if data.count == 4 {
            var address = in_addr()
            withUnsafeMutableBytes(of: &address) { buffer in
                _ = data.copyBytes(to: buffer)
            }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                return String(cString: buffer)
            }
        } else if data.count == 16 {
            var address = in6_addr()
            withUnsafeMutableBytes(of: &address) { buffer in
                _ = data.copyBytes(to: buffer)
            }
            var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            if inet_ntop(AF_INET6, &address, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                return String(cString: buffer)
            }
        }
        return nil
    }
}

// MARK: - RSA 密钥与签名

public enum CertificateKeyTools {

    public static func generateRSAKeyMaterial(bits: Int) throws -> Data {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: bits,
            kSecAttrIsPermanent as String: false,
            kSecAttrIsExtractable as String: true
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw CertificateError.cryptoFailed(errorMessage(error))
        }
        var exportError: Unmanaged<CFError>?
        guard let data = SecKeyCopyExternalRepresentation(key, &exportError) as Data? else {
            throw CertificateError.cryptoFailed(errorMessage(exportError))
        }
        return data
    }

    public static func privateKey(fromPKCS1 data: Data, bits: Int) throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: bits
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, &error) else {
            throw CertificateError.invalidPrivateKey(errorMessage(error))
        }
        return key
    }

    public static func publicKeyPKCS1(fromPrivateKeyPKCS1 data: Data, bits: Int) throws -> Data {
        let privateKey = try privateKey(fromPKCS1: data, bits: bits)
        guard let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw CertificateError.cryptoFailed(L10n.t("无法导出公钥"))
        }
        var error: Unmanaged<CFError>?
        guard let publicData = SecKeyCopyExternalRepresentation(publicKey, &error) as Data? else {
            throw CertificateError.cryptoFailed(errorMessage(error))
        }
        return publicData
    }

    public static func publicKeySecKey(fromPKCS1 data: Data, bits: Int) throws -> SecKey {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: bits
        ]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(data as CFData, attributes as CFDictionary, &error) else {
            throw CertificateError.cryptoFailed(errorMessage(error))
        }
        return key
    }

    public static func sign(data: Data, privateKeyPKCS1: Data, bits: Int) throws -> Data {
        let key = try privateKey(fromPKCS1: privateKeyPKCS1, bits: bits)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            key,
            .rsaSignatureMessagePKCS1v15SHA256,
            data as CFData,
            &error
        ) as Data? else {
            throw CertificateError.cryptoFailed(errorMessage(error))
        }
        return signature
    }

    public static func verify(data: Data,
                              signature: Data,
                              publicKeyPKCS1: Data,
                              bits: Int,
                              signatureOID: String) throws -> Bool {
        let algorithm = try signatureAlgorithm(oid: signatureOID)
        let key = try publicKeySecKey(fromPKCS1: publicKeyPKCS1, bits: bits)
        var error: Unmanaged<CFError>?
        return SecKeyVerifySignature(key, algorithm, data as CFData, signature as CFData, &error)
    }

    public static func signatureAlgorithm(oid: String) throws -> SecKeyAlgorithm {
        switch oid {
        case "1.2.840.113549.1.1.11": return .rsaSignatureMessagePKCS1v15SHA256
        case "1.2.840.113549.1.1.12": return .rsaSignatureMessagePKCS1v15SHA384
        case "1.2.840.113549.1.1.13": return .rsaSignatureMessagePKCS1v15SHA512
        default:
            throw CertificateError.invalidCertificate(L10n.f("不支持的签名算法：{0}", oid))
        }
    }

    public static func bits(fromPKCS1PrivateKey data: Data) throws -> Int {
        let node = try DERParser.parse(data)
        guard node.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
        let children = try node.children()
        guard children.count >= 3, children[0].tag == ASN1.tagInteger else { throw ASN1Error.unexpectedStructure }
        let modulus = try children[1].positiveIntegerBytes()
        guard let first = modulus.first else { throw ASN1Error.invalidInteger }
        let leadingZeroBits = first.leadingZeroBitCount
        return modulus.count * 8 - leadingZeroBits
    }

    public static func pkcs8PEM(fromPKCS1 pkcs1: Data) -> String {
        let algorithm = ASN1.sequence([
            ASN1.oid([1, 2, 840, 113549, 1, 1, 1]),
            ASN1.null()
        ])
        let info = ASN1.sequence([
            ASN1.integer(0),
            algorithm,
            ASN1.octetString(pkcs1)
        ])
        return PEM.encode(info, label: "PRIVATE KEY")
    }

    public static func extractPKCS1(from data: Data) throws -> Data {
        if let text = String(data: data, encoding: .utf8), text.contains("-----BEGIN ") {
            let blocks = PEM.decode(text)
            if let encrypted = blocks.first(where: { $0.label == "ENCRYPTED PRIVATE KEY" }) {
                _ = encrypted
                throw CertificateError.invalidPrivateKey(L10n.t("暂不支持带密码的私钥，请先解密再导入"))
            }
            if let block = blocks.first(where: { $0.label == "RSA PRIVATE KEY" }) {
                return block.der
            }
            if let block = blocks.first(where: { $0.label == "PRIVATE KEY" }) {
                return try extractPKCS1(fromPKCS8DER: block.der)
            }
            throw CertificateError.invalidPrivateKey(L10n.t("找不到 PEM 私钥内容"))
        }
        // 裸 DER：先尝试 PKCS#8，再按 PKCS#1 使用。
        if let pkcs8 = try? extractPKCS1(fromPKCS8DER: data) {
            return pkcs8
        }
        return data
    }

    public static func extractPKCS1(fromPKCS8DER der: Data) throws -> Data {
        let node = try DERParser.parse(der)
        guard node.tag == ASN1.tagSequence else { throw ASN1Error.unexpectedStructure }
        let children = try node.children()
        guard children.count >= 3,
              children[0].tag == ASN1.tagInteger,
              children[1].tag == ASN1.tagSequence,
              children[2].tag == ASN1.tagOctetString else {
            throw ASN1Error.unexpectedStructure
        }
        let algorithmChildren = try children[1].children()
        guard let oid = try algorithmChildren.first?.oidString(), oid == "1.2.840.113549.1.1.1" else {
            throw CertificateError.invalidPrivateKey(L10n.t("只支持 RSA 私钥"))
        }
        return children[2].content
    }

    public static func isPKCS8(_ data: Data) -> Bool {
        guard let node = try? DERParser.parse(data), node.tag == ASN1.tagSequence,
              let children = try? node.children(), children.count >= 3 else { return false }
        return children[0].tag == ASN1.tagInteger
            && children[1].tag == ASN1.tagSequence
            && children[2].tag == ASN1.tagOctetString
    }

    private static func errorMessage(_ error: Unmanaged<CFError>?) -> String {
        if let error {
            let value = error.takeRetainedValue()
            return (value as Error).localizedDescription
        }
        return L10n.t("未知错误")
    }
}

// MARK: - X.509 构造

public final class X509CertificateEngine: CertificateEngineProtocol {

    public init() {}

    private static let sha256WithRSAOID: [Int] = [1, 2, 840, 113549, 1, 1, 11]
    private static let rsaEncryptionOID: [Int] = [1, 2, 840, 113549, 1, 1, 1]

    public func generateAuthority(subject: CertificateSubject,
                                  algorithm: CertificateKeyAlgorithm,
                                  validityDays: Int,
                                  now: Date) throws -> IssuedCertificateMaterial {
        let pkcs1 = try CertificateKeyTools.generateRSAKeyMaterial(bits: algorithm.bits)
        let publicKey = try CertificateKeyTools.publicKeyPKCS1(fromPrivateKeyPKCS1: pkcs1, bits: algorithm.bits)
        let serial = CertificateValidator.randomSerial()
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(Double(validityDays) * 86_400)
        let ski = subjectKeyIdentifier(forPublicKeyPKCS1: publicKey)
        let subjectDER = nameDER(subject: subject.sanitized)
        let certDER = try buildCertificate(
            subjectNameDER: subjectDER,
            issuerNameDER: subjectDER,
            serial: serial,
            notBefore: notBefore,
            notAfter: notAfter,
            subjectPublicKeyPKCS1: publicKey,
            issuerPrivateKeyPKCS1: pkcs1,
            issuerBits: algorithm.bits,
            isCA: true,
            pathLenConstraint: 0,
            purpose: nil,
            issuerSKI: ski,
            sanDNS: [],
            sanIP: [],
            sanEmails: []
        )
        return IssuedCertificateMaterial(
            certificatePEM: PEM.encode(certDER, label: "CERTIFICATE"),
            serialHex: CertificateValidator.hexString(serial),
            subjectKeyIdentifierHex: CertificateValidator.hexString(ski),
            notBefore: notBefore,
            notAfter: notAfter,
            privateKeyPKCS1: pkcs1
        )
    }

    public func renewAuthority(authority: CertificateAuthority,
                               privateKeyPKCS1: Data,
                               validityDays: Int,
                               now: Date) throws -> IssuedCertificateMaterial {
        let publicKey = try CertificateKeyTools.publicKeyPKCS1(fromPrivateKeyPKCS1: privateKeyPKCS1,
                                                               bits: authority.keyAlgorithm.bits)
        let serial = CertificateValidator.randomSerial()
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(Double(validityDays) * 86_400)
        let ski = subjectKeyIdentifier(forPublicKeyPKCS1: publicKey)
        let subjectDER = nameDER(subject: authority.subject.sanitized)
        let certDER = try buildCertificate(
            subjectNameDER: subjectDER,
            issuerNameDER: subjectDER,
            serial: serial,
            notBefore: notBefore,
            notAfter: notAfter,
            subjectPublicKeyPKCS1: publicKey,
            issuerPrivateKeyPKCS1: privateKeyPKCS1,
            issuerBits: authority.keyAlgorithm.bits,
            isCA: true,
            pathLenConstraint: 0,
            purpose: nil,
            issuerSKI: ski,
            sanDNS: [],
            sanIP: [],
            sanEmails: []
        )
        return IssuedCertificateMaterial(
            certificatePEM: PEM.encode(certDER, label: "CERTIFICATE"),
            serialHex: CertificateValidator.hexString(serial),
            subjectKeyIdentifierHex: CertificateValidator.hexString(ski),
            notBefore: notBefore,
            notAfter: notAfter,
            privateKeyPKCS1: privateKeyPKCS1
        )
    }

    public func issueCertificate(authority: CertificateAuthority,
                                 authorityPrivateKeyPKCS1: Data,
                                 subject: CertificateSubject,
                                 purpose: CertificatePurpose,
                                 sanDNS: [String],
                                 sanIP: [String],
                                 sanEmails: [String],
                                 validityDays: Int,
                                 now: Date) throws -> IssuedCertificateMaterial {
        let parsedCA = try X509CertificateParser.parsePEM(authority.certificatePEM)
        let caBits = authority.keyAlgorithm.bits
        let caPublicFromPrivate = try CertificateKeyTools.publicKeyPKCS1(
            fromPrivateKeyPKCS1: authorityPrivateKeyPKCS1,
            bits: caBits
        )
        guard caPublicFromPrivate == parsedCA.publicKeyBits else {
            throw CertificateError.keyMismatch
        }
        let leafPrivate = try CertificateKeyTools.generateRSAKeyMaterial(bits: caBits)
        let leafPublic = try CertificateKeyTools.publicKeyPKCS1(fromPrivateKeyPKCS1: leafPrivate, bits: caBits)
        let ski = subjectKeyIdentifier(forPublicKeyPKCS1: leafPublic)
        let issuerSKI = parsedCA.subjectKeyIdentifier ?? subjectKeyIdentifier(forPublicKeyPKCS1: parsedCA.publicKeyBits)
        let serial = CertificateValidator.randomSerial()
        let notBefore = now.addingTimeInterval(-300)
        let notAfter = now.addingTimeInterval(Double(validityDays) * 86_400)

        var emails = sanEmails
        if purpose == .email, !subject.sanitized.emailAddress.isEmpty,
           !emails.contains(where: { $0.lowercased() == subject.sanitized.emailAddress.lowercased() }) {
            emails.append(subject.sanitized.emailAddress)
        }
        let certDER = try buildCertificate(
            subjectNameDER: nameDER(subject: subject.sanitized),
            issuerNameDER: parsedCA.subjectRaw,
            serial: serial,
            notBefore: notBefore,
            notAfter: notAfter,
            subjectPublicKeyPKCS1: leafPublic,
            issuerPrivateKeyPKCS1: authorityPrivateKeyPKCS1,
            issuerBits: caBits,
            isCA: false,
            pathLenConstraint: nil,
            purpose: purpose,
            issuerSKI: issuerSKI,
            sanDNS: purpose == .tlsServer ? sanDNS : [],
            sanIP: purpose == .tlsServer ? sanIP : [],
            sanEmails: purpose == .email ? emails : []
        )
        return IssuedCertificateMaterial(
            certificatePEM: PEM.encode(certDER, label: "CERTIFICATE"),
            serialHex: CertificateValidator.hexString(serial),
            subjectKeyIdentifierHex: CertificateValidator.hexString(ski),
            notBefore: notBefore,
            notAfter: notAfter,
            privateKeyPKCS1: leafPrivate
        )
    }

    public func inspectAuthority(certificateData: Data,
                                 privateKeyData: Data) throws -> ImportedAuthorityMaterial {
        let (der, pem) = try Self.normalizeCertificateInput(certificateData)
        let parsed = try X509CertificateParser.parseDER(der)

        guard parsed.issuerRaw == parsed.subjectRaw else {
            throw CertificateError.invalidCertificate(L10n.t("证书不是自签名证书（颁发者与主题不一致）"))
        }
        guard parsed.publicKeyOID == "1.2.840.113549.1.1.1" else {
            throw CertificateError.invalidCertificate(L10n.t("目前只支持 RSA 证书"))
        }
        guard parsed.isCA else {
            throw CertificateError.invalidCertificate(L10n.t("证书不是 CA 证书（缺少 CA:TRUE）"))
        }
        if !parsed.keyUsageBits.isEmpty && !parsed.keyUsageBits.contains(5) {
            throw CertificateError.invalidCertificate(L10n.t("证书的 KeyUsage 未包含证书签名用途（keyCertSign）"))
        }

        let pkcs1 = try CertificateKeyTools.extractPKCS1(from: privateKeyData)
        let bits = try CertificateKeyTools.bits(fromPKCS1PrivateKey: pkcs1)
        guard let algorithm = CertificateKeyAlgorithm(bits: bits) else {
            throw CertificateError.invalidPrivateKey(L10n.t("只支持 RSA 2048 / 3072 / 4096 位私钥"))
        }
        let publicFromKey = try CertificateKeyTools.publicKeyPKCS1(fromPrivateKeyPKCS1: pkcs1, bits: bits)
        guard publicFromKey == parsed.publicKeyBits else {
            throw CertificateError.keyMismatch
        }
        let verified = try CertificateKeyTools.verify(
            data: parsed.tbsRaw,
            signature: parsed.signatureBytes,
            publicKeyPKCS1: parsed.publicKeyBits,
            bits: bits,
            signatureOID: parsed.signatureAlgorithmOID
        )
        guard verified else {
            throw CertificateError.invalidCertificate(L10n.t("自签名校验失败"))
        }
        guard SecCertificateCreateWithData(nil, der as CFData) != nil else {
            throw CertificateError.invalidCertificate(L10n.t("系统无法解析该证书"))
        }
        let ski = parsed.subjectKeyIdentifier ?? subjectKeyIdentifier(forPublicKeyPKCS1: parsed.publicKeyBits)
        return ImportedAuthorityMaterial(
            subject: parsed.subject,
            keyAlgorithm: algorithm,
            certificatePEM: pem,
            serialHex: CertificateValidator.hexString(parsed.serialBytes),
            subjectKeyIdentifierHex: CertificateValidator.hexString(ski),
            notBefore: parsed.notBefore,
            notAfter: parsed.notAfter,
            privateKeyPKCS1: pkcs1
        )
    }

    public func normalizePrivateKey(_ data: Data) throws -> (pkcs1: Data, bits: Int) {
        let pkcs1 = try CertificateKeyTools.extractPKCS1(from: data)
        let bits = try CertificateKeyTools.bits(fromPKCS1PrivateKey: pkcs1)
        guard CertificateKeyAlgorithm(bits: bits) != nil else {
            throw CertificateError.invalidPrivateKey(L10n.t("只支持 RSA 2048 / 3072 / 4096 位私钥"))
        }
        return (pkcs1, bits)
    }

    public static func normalizeCertificateInput(_ data: Data) throws -> (der: Data, pem: String) {
        if let text = String(data: data, encoding: .utf8),
           let block = PEM.decode(text).first(where: { $0.label == "CERTIFICATE" }) {
            return (block.der, PEM.encode(block.der, label: "CERTIFICATE"))
        }
        // 裸 DER：至少能解析成 SEQUENCE 才算证书。
        do {
            _ = try DERParser.parse(data)
        } catch {
            throw CertificateError.invalidCertificate(L10n.t("找不到 PEM 证书内容"))
        }
        guard SecCertificateCreateWithData(nil, data as CFData) != nil else {
            throw CertificateError.invalidCertificate(L10n.t("系统无法解析该证书"))
        }
        return (data, PEM.encode(data, label: "CERTIFICATE"))
    }

    // MARK: 构造辅助

    private func subjectKeyIdentifier(forPublicKeyPKCS1 publicKey: Data) -> Data {
        Data(Insecure.SHA1.hash(data: publicKey))
    }

    private func nameDER(subject: CertificateSubject) -> Data {
        var rdns: [Data] = []
        if !subject.country.isEmpty {
            rdns.append(rdn(oid: [2, 5, 4, 6], value: subject.country, tag: ASN1.tagPrintableString))
        }
        if !subject.organization.isEmpty {
            rdns.append(rdn(oid: [2, 5, 4, 10], value: subject.organization))
        }
        if !subject.organizationalUnit.isEmpty {
            rdns.append(rdn(oid: [2, 5, 4, 11], value: subject.organizationalUnit))
        }
        if !subject.commonName.isEmpty {
            rdns.append(rdn(oid: [2, 5, 4, 3], value: subject.commonName))
        }
        if !subject.emailAddress.isEmpty {
            rdns.append(rdn(oid: [1, 2, 840, 113549, 1, 9, 1], value: subject.emailAddress, tag: ASN1.tagIA5String))
        }
        return ASN1.sequence(rdns)
    }

    private func rdn(oid: [Int], value: String, tag: UInt8 = ASN1.tagUTF8String) -> Data {
        ASN1.set([
            ASN1.sequence([
                ASN1.oid(oid),
                ASN1.tlv(tag, Data(value.utf8))
            ])
        ])
    }

    private func buildCertificate(subjectNameDER: Data,
                                  issuerNameDER: Data,
                                  serial: Data,
                                  notBefore: Date,
                                  notAfter: Date,
                                  subjectPublicKeyPKCS1: Data,
                                  issuerPrivateKeyPKCS1: Data,
                                  issuerBits: Int,
                                  isCA: Bool,
                                  pathLenConstraint: Int?,
                                  purpose: CertificatePurpose?,
                                  issuerSKI: Data,
                                  sanDNS: [String],
                                  sanIP: [String],
                                  sanEmails: [String]) throws -> Data {
        let signatureAlgorithm = ASN1.sequence([
            ASN1.oid(Self.sha256WithRSAOID),
            ASN1.null()
        ])
        let spki = ASN1.sequence([
            ASN1.sequence([
                ASN1.oid(Self.rsaEncryptionOID),
                ASN1.null()
            ]),
            ASN1.bitString(subjectPublicKeyPKCS1)
        ])
        let subjectKeyID = Data(Insecure.SHA1.hash(data: subjectPublicKeyPKCS1))
        let extensions = buildExtensions(isCA: isCA,
                                         pathLenConstraint: pathLenConstraint,
                                         purpose: purpose,
                                         subjectKeyID: subjectKeyID,
                                         issuerSKI: issuerSKI,
                                         sanDNS: sanDNS,
                                         sanIP: sanIP,
                                         sanEmails: sanEmails)
        var tbsItems: [Data] = [
            ASN1.explicit(0, ASN1.integer(2)),
            ASN1.integer(serial),
            signatureAlgorithm,
            issuerNameDER,
            ASN1.sequence([
                ASN1.time(notBefore),
                ASN1.time(notAfter)
            ]),
            subjectNameDER,
            spki,
            ASN1.explicit(3, extensions)
        ]
        _ = tbsItems
        let tbs = ASN1.sequence(tbsItems)
        let signature = try CertificateKeyTools.sign(data: tbs,
                                                     privateKeyPKCS1: issuerPrivateKeyPKCS1,
                                                     bits: issuerBits)
        tbsItems.removeAll()
        return ASN1.sequence([
            tbs,
            signatureAlgorithm,
            ASN1.bitString(signature)
        ])
    }

    private func buildExtensions(isCA: Bool,
                                 pathLenConstraint: Int?,
                                 purpose: CertificatePurpose?,
                                 subjectKeyID: Data,
                                 issuerSKI: Data,
                                 sanDNS: [String],
                                 sanIP: [String],
                                 sanEmails: [String]) -> Data {
        let keyUsageOID = [2, 5, 29, 15]
        let extendedKeyUsageOID = [2, 5, 29, 37]
        let basicConstraintsOID = [2, 5, 29, 19]
        let subjectKeyIdentifierOID = [2, 5, 29, 14]
        let authorityKeyIdentifierOID = [2, 5, 29, 35]
        let sanOID = [2, 5, 29, 17]

        var extensions: [Data] = []

        // Basic Constraints（critical）
        var basicItems: [Data] = []
        if isCA {
            basicItems.append(ASN1.boolean(true))
            basicItems.append(ASN1.integer(pathLenConstraint ?? 0))
        }
        extensions.append(makeExtension(oid: basicConstraintsOID,
                                    critical: true,
                                    value: ASN1.sequence(basicItems)))

        // Key Usage（critical）
        let usageBits: [Int]
        if isCA {
            usageBits = [5, 6]
        } else {
            usageBits = purpose?.keyUsageBits ?? [0]
        }
        extensions.append(makeExtension(oid: keyUsageOID,
                                    critical: true,
                                    value: keyUsageDER(bits: usageBits)))

        // Extended Key Usage（叶子证书）
        if let purpose, !isCA {
            let oids = purpose.extendedKeyUsageOIDs.map { ASN1.oid($0) }
            if !oids.isEmpty {
                extensions.append(makeExtension(oid: extendedKeyUsageOID,
                                            critical: false,
                                            value: ASN1.sequence(oids)))
            }
        }

        // Subject Key Identifier
        extensions.append(makeExtension(oid: subjectKeyIdentifierOID,
                                    critical: false,
                                    value: ASN1.octetString(subjectKeyID)))

        // Authority Key Identifier
        extensions.append(makeExtension(oid: authorityKeyIdentifierOID,
                                    critical: false,
                                    value: ASN1.sequence([ASN1.implicit(0, issuerSKI)])))

        // Subject Alternative Name
        var generalNames: [Data] = []
        for dns in sanDNS where !dns.isEmpty {
            generalNames.append(ASN1.implicit(2, Data(dns.utf8)))
        }
        for ip in sanIP {
            if let address = CertificateValidator.normalizedIP(ip) {
                generalNames.append(ASN1.implicit(7, address))
            }
        }
        for email in sanEmails where !email.isEmpty {
            generalNames.append(ASN1.implicit(1, Data(email.utf8)))
        }
        if !generalNames.isEmpty {
            extensions.append(makeExtension(oid: sanOID,
                                        critical: false,
                                        value: ASN1.sequence(generalNames)))
        }

        return ASN1.sequence(extensions)
    }

    private func makeExtension(oid: [Int], critical: Bool, value: Data) -> Data {
        var items: [Data] = [ASN1.oid(oid)]
        if critical { items.append(ASN1.boolean(true)) }
        items.append(ASN1.octetString(value))
        return ASN1.sequence(items)
    }

    private func keyUsageDER(bits: [Int]) -> Data {
        let valid = bits.filter { $0 >= 0 && $0 <= 8 }
        guard let maxBit = valid.max() else { return ASN1.bitString(Data(), unusedBits: 0) }
        let byteCount = maxBit / 8 + 1
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for bit in valid {
            bytes[bit / 8] |= 0x80 >> (bit % 8)
        }
        let unused = UInt8(byteCount * 8 - (maxBit + 1))
        return ASN1.bitString(Data(bytes), unusedBits: unused)
    }
}
