//
//  DDNSCredentials.swift
//  Deep Sleep
//
//  DDNS 的 API Key 存储。**凭据只进 Keychain，不进 JSON 存档、不进 UserDefaults、
//  不进日志。**
//
//  - 新写入保存在钥匙串集中条目（KeychainVault）里，按账户 UUID 分键
//    （`VaultKey.ddns`）。`DDNSKeychainStore.service` 留着旧版独立条目的
//    service 名，只在迁移旧条目时用来认领。
//  - `kSecAttrAccessibleAfterFirstUnlock` 且不设 `kSecAttrSynchronizable`，
//    不同步到 iCloud。
//  - 错误只带 OSStatus，不带凭据内容。
//  - 测试注入 `DDNSMemoryCredentialStore`，不碰真实钥匙串。
//

import Foundation
import Security

public protocol DDNSCredentialStoring: AnyObject {
    func save(_ credential: DDNSCredential, for accountID: UUID) throws
    func load(for accountID: UUID) throws -> DDNSCredential?
    func delete(for accountID: UUID) throws
}

public enum DDNSCredentialStoreError: Error, LocalizedError {
    case encodingFailed
    case corruption
    case keychain(status: OSStatus)

    public var errorDescription: String? {
        switch self {
        case .encodingFailed:
            return L10n.t("凭据编码失败")
        case .corruption:
            return L10n.t("钥匙串里的凭据数据已损坏")
        case .keychain(let status):
            return L10n.f("钥匙串操作失败（状态码 {0}）", Int(status))
        }
    }
}

/// 内存实现。测试与服务预览用，不碰钥匙串。
public final class DDNSMemoryCredentialStore: DDNSCredentialStoring {

    public private(set) var credentials: [UUID: DDNSCredential] = [:]
    public private(set) var saveCount = 0
    public private(set) var deleteCount = 0
    public var failNextSave = false

    public init(credentials: [UUID: DDNSCredential] = [:]) {
        self.credentials = credentials
    }

    public func save(_ credential: DDNSCredential, for accountID: UUID) throws {
        if failNextSave {
            failNextSave = false
            throw DDNSCredentialStoreError.keychain(status: -25293)
        }
        credentials[accountID] = credential
        saveCount += 1
    }

    public func load(for accountID: UUID) throws -> DDNSCredential? {
        credentials[accountID]
    }

    public func delete(for accountID: UUID) throws {
        credentials.removeValue(forKey: accountID)
        deleteCount += 1
    }

}

public final class DDNSKeychainStore: DDNSCredentialStoring {

    /// 固定 service 名（旧版独立条目）。改了会让已有账户找不到凭据。
    public static let service = KeychainVault.LegacyService.ddns

    public init() {}

    public func save(_ credential: DDNSCredential, for accountID: UUID) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credential)
        } catch {
            throw DDNSCredentialStoreError.encodingFailed
        }
        do {
            try KeychainVault.shared.setData(data, forKey: VaultKey.ddns(accountID))
        } catch {
            if case let KeychainVaultError.keychain(status) = error {
                throw DDNSCredentialStoreError.keychain(status: status)
            }
            throw DDNSCredentialStoreError.encodingFailed
        }
    }

    public func load(for accountID: UUID) throws -> DDNSCredential? {
        guard let data = KeychainVault.shared.data(forKey: VaultKey.ddns(accountID)) else {
            return nil
        }
        guard let credential = try? JSONDecoder().decode(DDNSCredential.self, from: data) else {
            throw DDNSCredentialStoreError.corruption
        }
        return credential
    }

    public func delete(for accountID: UUID) throws {
        do {
            try KeychainVault.shared.setData(nil, forKey: VaultKey.ddns(accountID))
        } catch {
            if case let KeychainVaultError.keychain(status) = error {
                throw DDNSCredentialStoreError.keychain(status: status)
            }
            throw DDNSCredentialStoreError.encodingFailed
        }
    }
}
