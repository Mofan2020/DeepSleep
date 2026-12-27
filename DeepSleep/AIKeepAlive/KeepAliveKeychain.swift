//
//  KeepAliveKeychain.swift
//  Deep Sleep
//
//  AI 保活自己的 Keychain 访问层。
//
//  **为什么不复用 LLMGateway 的 KeychainStore**：
//  网关这块功能随时可能被关停或移除，保活不该被它的去留绑架。
//  独立的 service 让两边的凭据彻底分开：网关被移除时，保活已存的
//  API Key 还在，也不会被「清理网关凭据」的动作误删。
//
//  service 名保持固定 —— 改了用户已有的条目全部失效。
//  account 规则：`keepalive.<taskUUID>`（见 KeepAliveStore.keychainAccount）。
//

import Foundation
import Security

/// 保活的 Keychain 包装。
enum KeepAliveKeychain {

    /// Keychain service。固定字符串，不要改 —— 改了用户已有的 key 全部失效。
    static let service = "com.skyc8266.deepsleep.keepalive"

    /// 写入 / 覆盖一条 key。存进集中条目（KeychainVault）。
    static func save(key: String, account: String) throws {
        guard let data = key.data(using: .utf8) else {
            throw KeepAliveKeychainError.dataCorrupted(account)
        }
        do {
            try KeychainVault.shared.setData(data, forKey: VaultKey.keepAlive(account: account))
        } catch let error as KeychainVaultError {
            if case .keychain(let status) = error {
                throw KeepAliveKeychainError.classify(status, account: account)
            }
            throw KeepAliveKeychainError.unhandled(errSecInternalError, account)
        }
    }

    /// 读一条 key；不存在返回 nil。
    static func load(account: String) throws -> String? {
        guard let data = KeychainVault.shared.data(forKey: VaultKey.keepAlive(account: account)) else {
            return nil
        }
        guard let key = String(data: data, encoding: .utf8) else {
            throw KeepAliveKeychainError.dataCorrupted(account)
        }
        return key
    }

    /// 删一条 key；不存在不报错。
    static func delete(account: String) throws {
        do {
            try KeychainVault.shared.setData(nil, forKey: VaultKey.keepAlive(account: account))
        } catch let error as KeychainVaultError {
            if case .keychain(let status) = error {
                throw KeepAliveKeychainError.unhandled(status, account)
            }
        }
    }

}
