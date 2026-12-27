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
        do {
            try KeychainVault.shared.setData(data, forKey: VaultKey.certificate(id))
        } catch {
            throw CertificateError.keyStoreFailed(Self.message(error))
        }
    }

    public func loadKey(id: UUID) -> Data? {
        KeychainVault.shared.data(forKey: VaultKey.certificate(id))
    }

    public func deleteKey(id: UUID) throws {
        do {
            try KeychainVault.shared.setData(nil, forKey: VaultKey.certificate(id))
        } catch {
            throw CertificateError.keyStoreFailed(Self.message(error))
        }
    }

    private static func message(_ error: Error) -> String {
        if case let KeychainVaultError.keychain(status) = error {
            return message(status)
        }
        return error.localizedDescription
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
