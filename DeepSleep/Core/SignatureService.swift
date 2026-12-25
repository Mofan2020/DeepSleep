//
//  SignatureService.swift
//  Deep Sleep
//
//  签名管理（与证书中心分开）：管理钥匙串里的签名身份，为文档生成 CMS 签名（.p7s / .p7m），
//  为邮件生成 S/MIME multipart/signed，以及对现有签名做验签。
//
//  实现全部走 Security.framework（CMSEncoder / CMSDecoder / SecPKCS12Import），
//  不解析 openssl 输出，也不把私钥导出到磁盘。
//

import Foundation
import Security
import CryptoKit

public struct SignatureIdentity: Identifiable, Hashable, Sendable {
    public let id: String
    public let commonName: String
    public let email: String
    public let organization: String
    public let notAfter: Date?
    public let certificateData: Data
}

public struct SignatureVerifyResult: Sendable, Equatable {
    public let signerName: String
    public let email: String?
    public let isValid: Bool
    public let isTrusted: Bool
    public let detail: String
}

public enum SignatureError: LocalizedError, Equatable, Sendable {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

@MainActor
public final class SignatureService: ObservableObject {

    public static let shared = SignatureService()

    @Published public private(set) var identities: [SignatureIdentity] = []
    @Published public var lastError: String?
    @Published public var statusMessage: String?
    @Published public var lastVerify: SignatureVerifyResult?

    private var refs: [String: SecIdentity] = [:]

    public init() {
        refreshIdentities()
    }

    // MARK: - 身份列表

    public func refreshIdentities() {
        refs = [:]
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        var identities: [SignatureIdentity] = []
        if status == errSecSuccess, let items = result as? [SecIdentity] {
            for identity in items {
                if let info = Self.describe(identity) {
                    refs[info.id] = identity
                    identities.append(info)
                }
            }
        } else if status != errSecItemNotFound {
            lastError = Self.describeStatus(status, prefix: L10n.t("读取签名身份失败"))
        }
        self.identities = identities.sorted {
            $0.commonName.localizedCaseInsensitiveCompare($1.commonName) == .orderedAscending
        }
    }

    public func identityRef(for id: String) -> SecIdentity? {
        refs[id]
    }

    private static func describe(_ identity: SecIdentity) -> SignatureIdentity? {
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { return nil }
        var commonName: CFString?
        SecCertificateCopyCommonName(cert, &commonName)
        var email: CFString?
        var addresses: CFArray?
        if SecCertificateCopyEmailAddresses(cert, &addresses) == errSecSuccess,
           let list = addresses as? [String] {
            email = list.first as CFString?
        }
        let data = SecCertificateCopyData(cert) as Data
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let summary = SecCertificateCopyValues(cert, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [String: Any]
        var organization = ""
        if let subject = summary?[kSecOIDX509V1SubjectName as String] as? [[String: Any]] {
            for part in subject {
                if let label = part[kSecPropertyKeyLabel as String] as? String, label == "O",
                   let value = part[kSecPropertyKeyValue as String] as? String {
                    organization = value
                }
            }
        }
        var notAfter: Date?
        if let dates = SecCertificateCopyValues(cert, [kSecOIDX509V1ValidityNotAfter] as CFArray, nil) as? [String: Any],
           let entry = dates[kSecOIDX509V1ValidityNotAfter as String] as? [String: Any],
           let timestamp = entry[kSecPropertyKeyValue as String] as? Double {
            notAfter = Date(timeIntervalSinceReferenceDate: timestamp)
        }
        return SignatureIdentity(
            id: digest,
            commonName: (commonName as String?) ?? L10n.t("未命名身份"),
            email: (email as String?) ?? "",
            organization: organization,
            notAfter: notAfter,
            certificateData: data)
    }

    // MARK: - 导入 .p12

    /// 把 .p12 导入默认钥匙串并返回新身份。
    @discardableResult
    public func importPKCS12(url: URL, password: String) throws -> SignatureIdentity {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw SignatureError.message(L10n.f("读取文件失败：{0}", error.localizedDescription))
        }
        var items: CFArray?
        let options: [String: Any] = [kSecImportExportPassphrase as String: password]
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(status, prefix: L10n.t("导入 .p12 失败")))
        }
        guard let array = items as? [[String: Any]], !array.isEmpty else {
            throw SignatureError.message(L10n.t("这个 .p12 文件里没有可用的身份"))
        }
        var importedIDs: [String] = []
        for item in array {
            if let identityValue = item[kSecImportItemIdentity as String] {
                let identity = identityValue as! SecIdentity
                if let info = Self.describe(identity) {
                    importedIDs.append(info.id)
                }
            }
        }
        refreshIdentities()
        guard let firstID = importedIDs.first,
              let matched = identities.first(where: { $0.id == firstID }) else {
            throw SignatureError.message(L10n.t("导入成功但没在钥匙串里找到这个身份"))
        }
        lastError = nil
        return matched
    }

    // MARK: - 文档签名

    /// 生成 CMS 签名。detached = true 生成 .p7s（签名与原文分开），false 生成 .p7m（封装原文）。
    public func sign(data: Data, identityID: String, detached: Bool) throws -> Data {
        guard let identity = refs[identityID] else {
            throw SignatureError.message(L10n.t("找不到选中的签名身份，请刷新身份列表"))
        }
        var encoder: CMSEncoder?
        guard CMSEncoderCreate(&encoder) == errSecSuccess, let encoder else {
            throw SignatureError.message(L10n.t("无法创建签名器"))
        }
        let addStatus = CMSEncoderAddSigners(encoder, identity)
        guard addStatus == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(addStatus, prefix: L10n.t("无法使用该身份签名")))
        }
        let algorithmStatus = CMSEncoderSetSignerAlgorithm(encoder, kCMSEncoderDigestAlgorithmSHA256)
        guard algorithmStatus == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(algorithmStatus, prefix: L10n.t("设置签名算法失败")))
        }
        _ = CMSEncoderSetHasDetachedContent(encoder, detached)
        _ = CMSEncoderAddSignedAttributes(encoder, CMSSignedAttributes.attrSmimeCapabilities)
        if !detached {
            _ = CMSEncoderSetEncapsulatedContentTypeOID(encoder, "1.2.840.113549.1.7.1" as CFString)
        }
        let updateStatus: OSStatus = data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, data.count > 0 else { return errSecSuccess }
            return CMSEncoderUpdateContent(encoder, base, data.count)
        }
        guard updateStatus == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(updateStatus, prefix: L10n.t("写入待签名内容失败")))
        }
        var encoded: CFData?
        let finishStatus = CMSEncoderCopyEncodedContent(encoder, &encoded)
        guard finishStatus == errSecSuccess, let encoded else {
            throw SignatureError.message(Self.describeStatus(finishStatus, prefix: L10n.t("生成签名失败")))
        }
        return encoded as Data
    }

    /// 签名一个文件，在文件旁边写出 .p7s（detached）或 .p7m（封装）。
    @discardableResult
    public func signFile(url: URL, identityID: String, detached: Bool) throws -> URL {
        let data: Data
        do { data = try Data(contentsOf: url) } catch {
            throw SignatureError.message(L10n.f("读取文件失败：{0}", error.localizedDescription))
        }
        let signature = try sign(data: data, identityID: identityID, detached: detached)
        let ext = detached ? "p7s" : "p7m"
        var destination = url.deletingPathExtension().appendingPathExtension(ext)
        if destination == url || FileManager.default.fileExists(atPath: destination.path) {
            destination = url.appendingPathExtension(ext)
        }
        var suffix = 2
        while FileManager.default.fileExists(atPath: destination.path) {
            destination = url.appendingPathExtension("\(ext).\(suffix)")
            suffix += 1
        }
        do {
            try signature.write(to: destination, options: .atomic)
        } catch {
            throw SignatureError.message(L10n.f("写入签名文件失败：{0}", error.localizedDescription))
        }
        lastError = nil
        statusMessage = L10n.f("已写出签名：{0}", destination.path)
        return destination
    }

    // MARK: - 邮件签名

    /// 生成一封 multipart/signed 的 S/MIME 邮件（正文支持中文，内部统一用 CRLF）。
    public func signMail(body: String, subject: String, from: String, to: String,
                         identityID: String) throws -> Data {
        let normalizedBody = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")
        let bodyData = Data(normalizedBody.utf8)
        let signature = try sign(data: bodyData, identityID: identityID, detached: true)

        let boundary = "deepsleep-signed-\(UUID().uuidString.lowercased())"
        let encodedSubject = Self.mimeEncodedHeader(subject)
        var message = Data()
        func append(_ string: String) { message.append(Data(string.utf8)) }
        append("From: \(Self.sanitizeHeader(from))\r\n")
        append("To: \(Self.sanitizeHeader(to))\r\n")
        append("Subject: \(encodedSubject)\r\n")
        append("MIME-Version: 1.0\r\n")
        append("Content-Type: multipart/signed; protocol=\"application/pkcs7-signature\"; micalg=\"sha-256\"; boundary=\"\(boundary)\"\r\n\r\n")
        append("--\(boundary)\r\n")
        append("Content-Type: text/plain; charset=utf-8\r\n")
        append("Content-Transfer-Encoding: 8bit\r\n\r\n")
        message.append(bodyData)
        append("\r\n--\(boundary)\r\n")
        append("Content-Type: application/pkcs7-signature; name=\"smime.p7s\"\r\n")
        append("Content-Transfer-Encoding: base64\r\n")
        append("Content-Disposition: attachment; filename=\"smime.p7s\"\r\n\r\n")
        append(Self.base64Wrapped(signature))
        append("\r\n--\(boundary)--\r\n")
        return message
    }

    private static func sanitizeHeader(_ value: String) -> String {
        value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
    }

    private static func mimeEncodedHeader(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { !$0.isASCII }) else { return sanitizeHeader(text) }
        let data = Data(text.utf8)
        return "=?UTF-8?B?\(data.base64EncodedString())?="
    }

    private static func base64Wrapped(_ data: Data, lineLength: Int = 76) -> String {
        let encoded = data.base64EncodedString()
        var lines: [String] = []
        var index = encoded.startIndex
        while index < encoded.endIndex {
            let end = encoded.index(index, offsetBy: lineLength, limitedBy: encoded.endIndex) ?? encoded.endIndex
            lines.append(String(encoded[index..<end]))
            index = end
        }
        return lines.joined(separator: "\r\n")
    }

    // MARK: - 验签

    /// 验证 CMS 签名。签名是 detached 时必须提供原文件内容。
    public func verify(signatureData: Data, detachedContent: Data?) throws -> SignatureVerifyResult {
        var decoder: CMSDecoder?
        guard CMSDecoderCreate(&decoder) == errSecSuccess, let decoder else {
            throw SignatureError.message(L10n.t("无法创建验签器"))
        }
        let updateStatus: OSStatus = signatureData.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress, signatureData.count > 0 else { return errSecSuccess }
            return CMSDecoderUpdateMessage(decoder, base, signatureData.count)
        }
        guard updateStatus == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(updateStatus, prefix: L10n.t("读取签名失败")))
        }
        if let detachedContent {
            _ = CMSDecoderSetDetachedContent(decoder, detachedContent as CFData)
        }
        let finalizeStatus = CMSDecoderFinalizeMessage(decoder)
        guard finalizeStatus == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(finalizeStatus, prefix: L10n.t("解析签名失败")))
        }
        var signerCount = 0
        CMSDecoderGetNumSigners(decoder, &signerCount)
        guard signerCount > 0 else {
            throw SignatureError.message(L10n.t("签名里没有签名者"))
        }
        var status = CMSSignerStatus.needsDetachedContent
        var trust: SecTrust?
        var certStatus: OSStatus = errSecSuccess
        let policy = SecPolicyCreateBasicX509() as CFTypeRef
        let copyStatus = CMSDecoderCopySignerStatus(decoder, 0, policy, true, &status, &trust, &certStatus)
        guard copyStatus == errSecSuccess else {
            throw SignatureError.message(Self.describeStatus(copyStatus, prefix: L10n.t("读取签名状态失败")))
        }
        var signerCert: SecCertificate?
        CMSDecoderCopySignerCert(decoder, 0, &signerCert)
        var name = L10n.t("未知签名者")
        if let signerCert {
            var commonName: CFString?
            SecCertificateCopyCommonName(signerCert, &commonName)
            if let commonName { name = commonName as String }
        }
        var email: String?
        var emailRef: CFString?
        if CMSDecoderCopySignerEmailAddress(decoder, 0, &emailRef) == errSecSuccess {
            email = emailRef as String?
        }

        let isValid = status == .valid
        var trusted = false
        var detail: String
        switch status {
        case .valid:
            detail = L10n.t("签名有效")
        case .needsDetachedContent:
            detail = L10n.t("这是分离式签名（.p7s），需要提供原文件才能验证")
        case .invalidSignature:
            detail = L10n.t("签名不匹配（内容被改过或签名损坏）")
        case .invalidCert:
            detail = L10n.t("签名者证书校验失败")
        case .invalidIndex:
            detail = L10n.t("签名者序号无效")
        @unknown default:
            detail = L10n.f("未知签名状态（{0}）", Int(status.rawValue))
        }
        if let trust {
            trusted = SecTrustEvaluateWithError(trust, nil)
            if isValid && !trusted {
                detail += L10n.t("；证书不受当前信任设置信任")
            }
        }
        let result = SignatureVerifyResult(signerName: name, email: email,
                                           isValid: isValid, isTrusted: trusted, detail: detail)
        lastVerify = result
        return result
    }

    public func verify(signatureURL: URL, contentURL: URL?) throws -> SignatureVerifyResult {
        let signatureData: Data
        do { signatureData = try Data(contentsOf: signatureURL) } catch {
            throw SignatureError.message(L10n.f("读取签名文件失败：{0}", error.localizedDescription))
        }
        var content: Data?
        if let contentURL {
            content = try? Data(contentsOf: contentURL)
        }
        let result = try verify(signatureData: signatureData, detachedContent: content)
        lastError = nil
        return result
    }

    // MARK: - 错误文案

    private static func describeStatus(_ status: OSStatus, prefix: String) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return "\(prefix)：\(message)"
    }
}
