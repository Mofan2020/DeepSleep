//
//  MiniUptimePersistence.swift
//  Deep Sleep
//
//  Mini Uptime 的落盘层：监控配置 + 最近历史，一个 JSON 文件。
//
//  ## 为什么单独一层
//
//  测试不能碰用户的真实配置文件。`MiniUptimePersistence` 接受目录参数，
//  测试传临时目录；`MiniUptimeMemoryStore` 连盘都不碰，给服务测试用。
//  环境变量 `DEEPSLEEP_MINIUPTIME_DIR` 可以把默认目录整体挪走 ——
//  这是给「不想污染真实数据」的场景留的后门，不是正式配置项。
//
//  ## 写文件的两条要求
//
//  1. **原子替换**：`Data.write(options: .atomic)` 先写临时文件再换名。
//     直接覆盖时进程被杀会留下半个文件，下次启动读不出来，用户的监控列表就没了。
//  2. **读不出来不能当空表**：解码失败时把原文件复制一份 `*.broken-<时间戳>`
//     再返回 nil，让用户可以手工找回来；否则第一次保存就把原文件覆盖掉了。
//
//  历史是有上限的（见 `MiniUptimeHistoryLimit`），所以这个文件不会无限长大。
//

import Foundation

// MARK: - 存档

/// 一个存档：所有监控（含各自的有限历史）+ 维护事件。
public struct MiniUptimeArchive: Codable, Equatable, Sendable {

    /// 存档格式版本。将来改结构时用它判断要不要迁移。
    public var version: Int
    public var savedAt: Date
    public var monitors: [MiniUptimeMonitor]
    public var maintenanceEvents: [MiniUptimeMaintenanceEvent]
    /// 退出前监控循环是否开着；应用启动时按它恢复，避免不打开页面就停掉。
    public var monitoringWasRunning: Bool
    /// 退出前用户是否按了「暂停监控」；恢复时保持暂停，不会自己重新开始探测。
    public var monitoringPaused: Bool

    public init(version: Int = MiniUptimeArchive.currentVersion,
                savedAt: Date = Date(),
                monitors: [MiniUptimeMonitor] = [],
                maintenanceEvents: [MiniUptimeMaintenanceEvent] = [],
                monitoringWasRunning: Bool = false,
                monitoringPaused: Bool = false) {
        self.version = version
        self.savedAt = savedAt
        self.monitors = monitors
        self.maintenanceEvents = maintenanceEvents
        self.monitoringWasRunning = monitoringWasRunning
        self.monitoringPaused = monitoringPaused
    }

    public static let currentVersion = 3

    private enum CodingKeys: String, CodingKey {
        case version, savedAt, monitors, maintenanceEvents, monitoringWasRunning, monitoringPaused
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        savedAt = try container.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
        monitors = try container.decodeIfPresent([MiniUptimeMonitor].self, forKey: .monitors) ?? []
        maintenanceEvents = try container.decodeIfPresent(
            [MiniUptimeMaintenanceEvent].self, forKey: .maintenanceEvents) ?? []
        monitoringWasRunning = try container.decodeIfPresent(Bool.self, forKey: .monitoringWasRunning) ?? false
        monitoringPaused = try container.decodeIfPresent(Bool.self, forKey: .monitoringPaused) ?? false
    }
}

// MARK: - 存储协议

/// 落盘接口。服务只依赖这个协议，测试才能换成内存实现。
public protocol MiniUptimeStoring: AnyObject {
    func load() -> MiniUptimeArchive?
    @discardableResult
    func save(_ archive: MiniUptimeArchive) -> Bool
}

/// 内存实现。测试与预览用，绝不写盘。
public final class MiniUptimeMemoryStore: MiniUptimeStoring {

    public private(set) var archive: MiniUptimeArchive?
    public private(set) var saveCount = 0
    /// 让测试模拟写盘失败。
    public var failNextSave = false

    public init(archive: MiniUptimeArchive? = nil) {
        self.archive = archive
    }

    public func load() -> MiniUptimeArchive? { archive }

    @discardableResult
    public func save(_ archive: MiniUptimeArchive) -> Bool {
        if failNextSave {
            failNextSave = false
            return false
        }
        self.archive = archive
        saveCount += 1
        return true
    }
}

// MARK: - 文件存储

/// 一个 JSON 文件。
public final class MiniUptimePersistence: MiniUptimeStoring {

    /// 把默认目录整体挪走的环境变量。测试与调试用。
    public static let directoryEnvironmentKey = "DEEPSLEEP_MINIUPTIME_DIR"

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

    /// 最近一次读写的错误。界面可以拿它说明「为什么配置没保存」。
    public private(set) var lastError: String?

    public init(directory: URL = MiniUptimePersistence.defaultDirectory,
                fileName: String = "uptime-monitors.json") {
        self.directory = directory
        self.fileName = fileName
    }

    public var fileURL: URL {
        directory.appendingPathComponent(fileName)
    }

    /// 存档文件大小上限。正常是几十 KB；超过 8 MB 只可能是坏文件，
    /// 读它没意义，还可能把内存吃满。
    private static let maximumFileSize = 8 * 1024 * 1024

    // MARK: 读

    public func load() -> MiniUptimeArchive? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return nil }

        if let attributes = try? manager.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue > Self.maximumFileSize {
            lastError = L10n.t("监控存档异常大，已跳过读取")
            quarantine(reason: "oversized")
            return nil
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let archive = try decoder.decode(MiniUptimeArchive.self, from: data)
            return archive
        } catch {
            lastError = L10n.f("监控存档读取失败：{0}", shortText(error.localizedDescription))
            // 留一份现场再返回空：下一次保存会覆盖原文件。
            quarantine(reason: "decode")
            return nil
        }
    }

    /// 把读不出来的文件复制一份带时间戳的副本。复制失败也不影响主流程。
    private func quarantine(reason: String) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = directory.appendingPathComponent("\(fileName).broken-\(reason)-\(stamp)")
        try? manager.copyItem(at: fileURL, to: backup)
    }

    // MARK: 写

    @discardableResult
    public func save(_ archive: MiniUptimeArchive) -> Bool {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(archive)
            // `.atomic` 先写同目录临时文件再 rename，进程被杀不会留下半个文件。
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
            return true
        } catch {
            lastError = L10n.f("监控存档写入失败：{0}", shortText(error.localizedDescription))
            return false
        }
    }

    @discardableResult
    public func removeArchive() -> Bool {
        do {
            try FileManager.default.removeItem(at: fileURL)
            lastError = nil
            return true
        } catch {
            lastError = L10n.f("监控存档删除失败：{0}", shortText(error.localizedDescription))
            return false
        }
    }
}
