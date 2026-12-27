//
//  CertificateInspector.swift
//  Deep Sleep
//
//  证书详情解析：把 X.509 证书里用户选证书时真正需要核对的信息读出来
//  （主体、签发者、序列号、有效期、密钥类型、用途、指纹等），
//  供证书中心与签名管理的「详细信息」面板使用。
//  只读证书本身，不访问私钥、不弹授权框。
//

import Foundation
import Security
import CryptoKit

public struct CertificateDetailedInfo: Equatable, Sendable {
    public let subject: String
    public let issuer: String
    public let serial: String
    public let version: String
    public let notBefore: Date?
    public let notAfter: Date?
    public let signatureAlgorithm: String
    public let publicKey: String
    public let keyUsage: String
    public let extendedKeyUsage: String
    public let subjectAltName: String
    public let basicConstraints: String
    public let subjectKeyIdentifier: String
    public let authorityKeyIdentifier: String
    public let sha256: String
    public let sha1: String
    public let isCA: Bool?
}

public enum CertificateInspector {

    public static func inspect(pem: String) -> CertificateDetailedInfo? {
        guard let data = der(fromPEM: pem) else { return nil }
        return inspect(certificateData: data)
    }

    public static func inspect(certificateData: Data) -> CertificateDetailedInfo? {
        guard let cert = SecCertificateCreateWithData(kCFAllocatorDefault, certificateData as CFData) else {
            return nil
        }
        let values = SecCertificateCopyValues(cert, allOIDs as CFArray, nil) as? [String: Any] ?? [:]

        let subject = nameString(values[kSecOIDX509V1SubjectName as String])
        let issuer = nameString(values[kSecOIDX509V1IssuerName as String])
        let serial = propertyValue(values[kSecOIDX509V1SerialNumber as String])
        let versionNumber = propertyValue(values[kSecOIDX509V1Version as String])
        let notBefore = dateValue(values[kSecOIDX509V1ValidityNotBefore as String])
        let notAfter = dateValue(values[kSecOIDX509V1ValidityNotAfter as String])
        let signatureAlgorithm = propertyValue(values[kSecOIDX509V1SignatureAlgorithm as String])
        let basic = propertyValue(values[kSecOIDBasicConstraints as String])
        let isCA = parseIsCA(values[kSecOIDBasicConstraints as String])

        var publicKey = L10n.t("无法读取公钥")
        if let key = SecCertificateCopyKey(cert),
           let attrs = SecKeyCopyAttributes(key) as? [String: Any] {
            let typeRaw = attrs[kSecAttrKeyType as String] as? String ?? ""
            let bits = (attrs[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue
            let typeName: String
            if typeRaw == (kSecAttrKeyTypeRSA as String) {
                typeName = "RSA"
            } else if typeRaw == (kSecAttrKeyTypeEC as String)
                        || typeRaw == (kSecAttrKeyTypeECSECPrimeRandom as String) {
                typeName = "ECDSA"
            } else {
                typeName = typeRaw.isEmpty ? L10n.t("未知类型") : typeRaw
            }
            if let bits {
                let curve: String
                switch bits {
                case 256: curve = typeName == "ECDSA" ? "P-256" : ""
                case 384: curve = typeName == "ECDSA" ? "P-384" : ""
                case 521: curve = typeName == "ECDSA" ? "P-521" : ""
                default:  curve = ""
                }
                publicKey = curve.isEmpty ? "\(typeName) \(bits)" : "\(typeName) \(bits)（\(curve)）"
            } else {
                publicKey = typeName
            }
        }

        let sha256 = SHA256.hash(data: certificateData).map { String(format: "%02x", $0) }.joined()
        let sha1Insecure = Insecure.SHA1.hash(data: certificateData).map { String(format: "%02x", $0) }.joined()

        return CertificateDetailedInfo(
            subject: subject,
            issuer: issuer,
            serial: serial,
            version: versionNumber.isEmpty ? "3" : "V\(versionNumber)",
            notBefore: notBefore,
            notAfter: notAfter,
            signatureAlgorithm: signatureAlgorithm,
            publicKey: publicKey,
            keyUsage: propertyValue(values[kSecOIDKeyUsage as String]),
            extendedKeyUsage: propertyValue(values[kSecOIDExtendedKeyUsage as String]),
            subjectAltName: propertyValue(values[kSecOIDSubjectAltName as String]),
            basicConstraints: basic,
            subjectKeyIdentifier: propertyValue(values[kSecOIDSubjectKeyIdentifier as String]),
            authorityKeyIdentifier: propertyValue(values[kSecOIDAuthorityKeyIdentifier as String]),
            sha256: sha256,
            sha1: sha1Insecure,
            isCA: isCA)
    }

    public static func fingerprintSHA256(pem: String) -> String? {
        guard let data = der(fromPEM: pem) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func der(fromPEM pem: String) -> Data? {
        let lines = pem.split(whereSeparator: { $0.isNewline })
        let base64Lines = lines.filter { !$0.hasPrefix("-----") }
        let base64 = base64Lines.joined()
        return Data(base64Encoded: base64, options: [.ignoreUnknownCharacters])
    }

    private static let allOIDs: [CFString] = [
        kSecOIDX509V1SubjectName,
        kSecOIDX509V1IssuerName,
        kSecOIDX509V1SerialNumber,
        kSecOIDX509V1Version,
        kSecOIDX509V1ValidityNotBefore,
        kSecOIDX509V1ValidityNotAfter,
        kSecOIDX509V1SignatureAlgorithm,
        kSecOIDKeyUsage,
        kSecOIDExtendedKeyUsage,
        kSecOIDSubjectAltName,
        kSecOIDBasicConstraints,
        kSecOIDSubjectKeyIdentifier,
        kSecOIDAuthorityKeyIdentifier,
    ]

    private static func rawValue(_ entry: Any?) -> Any? {
        guard let dict = entry as? [String: Any] else { return entry }
        return dict[kSecPropertyKeyValue as String]
    }

    private static func propertyValue(_ entry: Any?) -> String {
        guard let raw = rawValue(entry) else { return "" }
        return format(raw)
    }

    private static func format(_ value: Any) -> String {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if let date = value as? Date {
            return CertificateDateFormatter.string(date)
        }
        if let data = value as? Data {
            return data.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        if let list = value as? [Any] {
            var parts: [String] = []
            for item in list {
                if let dict = item as? [String: Any] {
                    if let valueDict = dict as? [String: Any],
                       let nested = valueDict[kSecPropertyKeyValue as String] {
                        let label = valueDict[kSecPropertyKeyLabel as String] as? String
                        let text = format(nested)
                        parts.append(label.map { "\($0): \(text)" } ?? text)
                    } else {
                        parts.append(String(describing: dict))
                    }
                } else {
                    parts.append(format(item))
                }
            }
            return parts.joined(separator: "；")
        }
        if let dict = value as? [String: Any] {
            if let nested = dict[kSecPropertyKeyValue as String] {
                let label = dict[kSecPropertyKeyLabel as String] as? String
                let text = format(nested)
                return label.map { "\($0): \(text)" } ?? text
            }
            return dict.map { "\($0.key)=\(format($0.value))" }.sorted().joined(separator: "；")
        }
        return String(describing: value)
    }

    /// 主体/签发者字段按 X.509 顺序拼成一行 CN=…, O=…。
    private static func nameString(_ entry: Any?) -> String {
        guard let raw = rawValue(entry) else { return "" }
        guard let list = raw as? [Any] else { return format(raw) }
        var parts: [String] = []
        for item in list {
            if let dict = item as? [String: Any] {
                let label = dict[kSecPropertyKeyLabel as String] as? String ?? ""
                let value = format(dict[kSecPropertyKeyValue as String] ?? "")
                if label.isEmpty {
                    parts.append(value)
                } else {
                    parts.append("\(label)=\(value)")
                }
            } else {
                parts.append(format(item))
            }
        }
        return parts.joined(separator: ", ")
    }

    private static func dateValue(_ entry: Any?) -> Date? {
        guard let dict = entry as? [String: Any],
              let raw = dict[kSecPropertyKeyValue as String] else { return nil }
        if let interval = raw as? TimeInterval {
            return Date(timeIntervalSinceReferenceDate: interval)
        }
        if let number = raw as? NSNumber {
            return Date(timeIntervalSinceReferenceDate: number.doubleValue)
        }
        return nil
    }

    private static func parseIsCA(_ entry: Any?) -> Bool? {
        guard let dict = entry as? [String: Any],
              let raw = dict[kSecPropertyKeyValue as String] else { return nil }
        if let list = raw as? [Any] {
            for item in list {
                if let item = item as? [String: Any],
                   let label = item[kSecPropertyKeyLabel as String] as? String,
                   label.lowercased().contains("certificate authority"),
                   let value = item[kSecPropertyKeyValue as String] as? NSNumber {
                    return value.boolValue
                }
            }
        }
        if let text = raw as? String {
            return text.lowercased().contains("ca:true") || text.lowercased().contains("certificate authority")
        }
        return nil
    }
}
