//
//  CertificateKeychain.swift
//  Deep Sleep
//
//  证书私钥只存 macOS 钥匙串（generic password，service 固定
//  `com.skyc8266.deepsleep.certificate`，account = 证书 / CA 的 UUID）。
//  这里保存 PKCS#1 DER 原始字节，不写进 certificates.json、不进日志。
//

import Foundation
import Security

public protocol CertificateKeyStoring: AnyObject {
    func saveKey(_ data: Data, id: UUID) throws
    func loadKey(id: UUID) -> Data?
    func deleteKey(id: UUID) throws
}

public final class CertificateKeychainStore: CertificateKeyStoring {

    public static let service = "com.skyc8266.deepsleep.certificate"

    public init() {}

    public func saveKey(_ data: Data, id: UUID) throws {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString
        ]
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw CertificateError.keyStoreFailed(Self.message(updateStatus))
        }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        // 刻意不设 kSecAttrSynchronizable，不同步到 iCloud。
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw CertificateError.keyStoreFailed(Self.message(addStatus))
        }
    }

    public func loadKey(id: UUID) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else { return nil }
        return item as? Data
    }

    public func deleteKey(id: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CertificateError.keyStoreFailed(Self.message(status))
        }
    }

    private static func message(_ status: OSStatus) -> String {
        if let text = SecCopyErrorMessageString(status, nil) as String? {
            return "\(text) (status \(status))"
        }
        return "status \(status)"
    }
}

/// 测试 / 预览用的内存实现，不碰真实钥匙串。
public final class CertificateMemoryKeyStore: CertificateKeyStoring {

    public private(set) var keys: [UUID: Data] = [:]
    public private(set) var saveCount = 0
    public private(set) var loadCount = 0
    public private(set) var deleteCount = 0
    public var failNextSave = false
    public private(set) var deletedIDs: [UUID] = []

    public init(keys: [UUID: Data] = [:]) {
        self.keys = keys
    }

    public func saveKey(_ data: Data, id: UUID) throws {
        if failNextSave {
            failNextSave = false
            throw CertificateError.keyStoreFailed("simulated failure")
        }
        keys[id] = data
        saveCount += 1
    }

    public func loadKey(id: UUID) -> Data? {
        loadCount += 1
        return keys[id]
    }

    public func deleteKey(id: UUID) throws {
        keys.removeValue(forKey: id)
        deletedIDs.append(id)
        deleteCount += 1
    }
}
