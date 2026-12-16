//
//  DDNSPersistence.swift
//  Deep Sleep
//
//  DDNS 的非敏感配置存档：账户元数据（不含凭据）、规则、规则最近状态。
//  凭据在 Keychain（`DDNSCredentials.swift`），**这个文件里不会出现 API Key**。
//
//  与 Mini Uptime 存档同样的两条硬要求：
//   1. 原子写（`.atomic`），进程中途退出不会留下半个 JSON；
//   2. 解码失败先复制一份 `*.broken-<时间戳>` 再返回 nil，不把原文件直接覆盖掉。
//

import Foundation

public struct DDNSArchive: Codable, Equatable, Sendable {
    public var version: Int
    public var savedAt: Date
    public var accounts: [DDNSAccount]
    public var rules: [DDNSRule]
    /// key 是规则 UUID 的 uuidString（JSON 的字典键必须是字符串）。
    public var ruleStates: [String: DDNSRuleState]

    public init(version: Int = DDNSArchive.currentVersion,
                savedAt: Date = Date(),
                accounts: [DDNSAccount] = [],
                rules: [DDNSRule] = [],
                ruleStates: [String: DDNSRuleState] = [:]) {
        self.version = version
        self.savedAt = savedAt
        self.accounts = accounts
        self.rules = rules
        self.ruleStates = ruleStates
    }

    public static let currentVersion = 1

    private enum CodingKeys: String, CodingKey {
        case version, savedAt, accounts, rules, ruleStates
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        savedAt = try container.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
        accounts = try container.decodeIfPresent([DDNSAccount].self, forKey: .accounts) ?? []
        rules = try container.decodeIfPresent([DDNSRule].self, forKey: .rules) ?? []
        ruleStates = try container.decodeIfPresent([String: DDNSRuleState].self,
                                                    forKey: .ruleStates) ?? [:]
    }
}

public protocol DDNSStoring: AnyObject {
    func load() -> DDNSArchive?
    @discardableResult
    func save(_ archive: DDNSArchive) -> Bool
}

public final class DDNSMemoryStore: DDNSStoring {

    public private(set) var archive: DDNSArchive?
    public private(set) var saveCount = 0
    public var failNextSave = false

    public init(archive: DDNSArchive? = nil) {
        self.archive = archive
    }

    public func load() -> DDNSArchive? { archive }

    @discardableResult
    public func save(_ archive: DDNSArchive) -> Bool {
        if failNextSave {
            failNextSave = false
            return false
        }
        self.archive = archive
        saveCount += 1
        return true
    }
}

public final class DDNSPersistence: DDNSStoring {

    public static let directoryEnvironmentKey = "DEEPSLEEP_DDNS_DIR"

    public static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment[directoryEnvironmentKey],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("DeepSleep", isDirectory: true)
    }

    public let directory: URL
    public let fileName: String
    public private(set) var lastError: String?

    public init(directory: URL = DDNSPersistence.defaultDirectory,
                fileName: String = "ddns.json") {
        self.directory = directory
        self.fileName = fileName
    }

    public var fileURL: URL {
        directory.appendingPathComponent(fileName)
    }

    private static let maximumFileSize = 8 * 1024 * 1024

    public func load() -> DDNSArchive? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return nil }
        if let attributes = try? manager.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue > Self.maximumFileSize {
            lastError = L10n.t("DDNS 存档异常大，已跳过读取")
            quarantine(reason: "oversized")
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let archive = try decoder.decode(DDNSArchive.self, from: data)
            return archive
        } catch {
            lastError = L10n.f("DDNS 存档读取失败：{0}",
                               shortDDNSText(error.localizedDescription))
            quarantine(reason: "decode")
            return nil
        }
    }

    private func quarantine(reason: String) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = directory.appendingPathComponent("\(fileName).broken-\(reason)-\(stamp)")
        try? manager.copyItem(at: fileURL, to: backup)
    }

    @discardableResult
    public func save(_ archive: DDNSArchive) -> Bool {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(archive)
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
            return true
        } catch {
            lastError = L10n.f("DDNS 存档写入失败：{0}",
                               shortDDNSText(error.localizedDescription))
            return false
        }
    }
}
