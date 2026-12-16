//
//  DDNSCredentials.swift
//  Deep Sleep
//
//  DDNS 的 API Key 存储。**凭据只进 Keychain，不进 JSON 存档、不进 UserDefaults、
//  不进日志。**
//
//  - Keychain service 固定 `com.skyc8266.deepsleep.ddns`；account = 账户 UUID。
//    独立 service 是为了不跟网关 / 保活 / 邮箱渠道的凭据混在一起。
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

    /// 固定 service 名。改了会让已有账户找不到凭据。
    public static let service = "com.skyc8266.deepsleep.ddns"

    public init() {}

    public func save(_ credential: DDNSCredential, for accountID: UUID) throws {
        let data: Data
        do {
            data = try JSONEncoder().encode(credential)
        } catch {
            throw DDNSCredentialStoreError.encodingFailed
        }
        let account = accountID.uuidString
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
        ]
        // 先尝试更新已有条目；不存在再新增，避免先删后增出现空窗。
        let attributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(baseQuery as CFDictionary,
                                         attributes as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw DDNSCredentialStoreError.keychain(status: updateStatus)
        }
        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        // 刻意不设 kSecAttrSynchronizable：不同步到 iCloud。
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw DDNSCredentialStoreError.keychain(status: addStatus)
        }
    }

    public func load(for accountID: UUID) throws -> DDNSCredential? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: accountID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let credential = try? JSONDecoder().decode(DDNSCredential.self, from: data) else {
                throw DDNSCredentialStoreError.corruption
            }
            return credential
        case errSecItemNotFound:
            return nil
        default:
            throw DDNSCredentialStoreError.keychain(status: status)
        }
    }

    public func delete(for accountID: UUID) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: accountID.uuidString,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DDNSCredentialStoreError.keychain(status: status)
        }
    }
}
