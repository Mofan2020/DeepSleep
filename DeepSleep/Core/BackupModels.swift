//
//  BackupModels.swift
//  Deep Sleep
//
//  备份中心的数据模型：可备份内容分类、备份设置、定时计划、存档清单与本地备份库。
//

import Foundation

// MARK: - 分类

public enum BackupCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case appSettings
    case appData
    case certificates
    case devToolsConfig
    case websites
    case databases
    case packages

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .appSettings:   return L10n.t("应用设置")
        case .appData:       return L10n.t("应用数据")
        case .certificates:  return L10n.t("证书中心")
        case .devToolsConfig: return L10n.t("开发者工具配置")
        case .websites:      return L10n.t("网站文件")
        case .databases:     return L10n.t("数据库数据")
        case .packages:      return L10n.t("已安装软件包")
        }
    }

    public var detail: String {
        switch self {
        case .appSettings:
            return L10n.t("Deep Sleep 的偏好设置、自动化规则、监控配置、AI 保活、定时任务与快捷键。")
        case .appData:
            return L10n.t("证书配置以外的应用数据：Mini Uptime 监控、LLM Gateway 数据库与更新状态等。")
        case .certificates:
            return L10n.t("证书中心的 CA 与证书（含未加密私钥备份，用于在另一台 Mac 恢复；备份文件请妥善保管）。")
        case .devToolsConfig:
            return L10n.t("开发者工具的站点配置、各服务的配置文件（含本地网站 TLS 私钥）与工具设置。")
        case .websites:
            return L10n.t("开发者工具里的本地网站目录与站点文件。")
        case .databases:
            return L10n.t("PostgreSQL、MySQL、Redis 等数据库的数据目录；备份与恢复前会自动暂停运行中的数据库服务。")
        case .packages:
            return L10n.t("已下载安装的开发者工具运行包（体积较大，可重新下载安装）。")
        }
    }

    public var symbol: String {
        switch self {
        case .appSettings:    return "gearshape"
        case .appData:        return "filingcabinet"
        case .certificates:   return "checkmark.seal"
        case .devToolsConfig: return "wrench.and.screwdriver"
        case .websites:       return "globe"
        case .databases:      return "cylinder.split.1x2"
        case .packages:       return "shippingbox"
        }
    }

    /// 默认勾选的项：除了体积较大的运行包，其余全部备份。
    public static var defaultSelection: Set<BackupCategory> {
        Set(allCases).subtracting([.packages])
    }

    public var isLarge: Bool { self == .packages || self == .databases }
}

// MARK: - 设置

public enum BackupFrequency: String, Codable, CaseIterable, Identifiable, Sendable {
    case daily
    case weekly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .daily:  return L10n.t("每天")
        case .weekly: return L10n.t("每周")
        }
    }
}

public struct BackupSettings: Codable, Equatable, Sendable {
    public var selectedCategories: Set<BackupCategory>
    public var scheduleEnabled: Bool
    public var frequency: BackupFrequency
    /// Calendar 的 weekday：1 = 周日，2 = 周一……7 = 周六。
    public var weekday: Int
    public var hour: Int
    public var minute: Int
    public var autoCleanup: Bool
    public var retentionCount: Int

    public init(selectedCategories: Set<BackupCategory> = BackupCategory.defaultSelection,
                scheduleEnabled: Bool = false,
                frequency: BackupFrequency = .daily,
                weekday: Int = 2,
                hour: Int = 3,
                minute: Int = 30,
                autoCleanup: Bool = true,
                retentionCount: Int = 7) {
        self.selectedCategories = selectedCategories
        self.scheduleEnabled = scheduleEnabled
        self.frequency = frequency
        self.weekday = weekday
        self.hour = hour
        self.minute = minute
        self.autoCleanup = autoCleanup
        self.retentionCount = retentionCount
    }

    private enum CodingKeys: String, CodingKey {
        case selectedCategories, scheduleEnabled, frequency, weekday, hour, minute
        case autoCleanup, retentionCount
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = BackupSettings()
        selectedCategories = try c.decodeIfPresent(Set<BackupCategory>.self, forKey: .selectedCategories) ?? fallback.selectedCategories
        scheduleEnabled = try c.decodeIfPresent(Bool.self, forKey: .scheduleEnabled) ?? fallback.scheduleEnabled
        frequency = try c.decodeIfPresent(BackupFrequency.self, forKey: .frequency) ?? fallback.frequency
        weekday = try c.decodeIfPresent(Int.self, forKey: .weekday) ?? fallback.weekday
        hour = try c.decodeIfPresent(Int.self, forKey: .hour) ?? fallback.hour
        minute = try c.decodeIfPresent(Int.self, forKey: .minute) ?? fallback.minute
        autoCleanup = try c.decodeIfPresent(Bool.self, forKey: .autoCleanup) ?? fallback.autoCleanup
        retentionCount = try c.decodeIfPresent(Int.self, forKey: .retentionCount) ?? fallback.retentionCount
        weekday = min(7, max(1, weekday))
        hour = min(23, max(0, hour))
        minute = min(59, max(0, minute))
        retentionCount = min(365, max(1, retentionCount))
    }
}

// MARK: - 存档清单与记录

public struct BackupManifest: Codable, Equatable, Sendable {
    public static let formatIdentifier = "deepsleep-backup"
    public static let currentVersion = 1

    public var format: String
    public var version: Int
    public var createdAt: Date
    public var appVersion: String
    public var categories: [BackupCategory]
    public var fileCount: Int
    public var totalBytes: Int64

    public init(format: String = BackupManifest.formatIdentifier,
                version: Int = BackupManifest.currentVersion,
                createdAt: Date = Date(),
                appVersion: String = "",
                categories: [BackupCategory] = [],
                fileCount: Int = 0,
                totalBytes: Int64 = 0) {
        self.format = format
        self.version = version
        self.createdAt = createdAt
        self.appVersion = appVersion
        self.categories = categories
        self.fileCount = fileCount
        self.totalBytes = totalBytes
    }

    private enum CodingKeys: String, CodingKey {
        case format, version, createdAt, appVersion, categories, fileCount, totalBytes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(String.self, forKey: .format) ?? ""
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
        categories = try c.decodeIfPresent([BackupCategory].self, forKey: .categories) ?? []
        fileCount = try c.decodeIfPresent(Int.self, forKey: .fileCount) ?? 0
        totalBytes = try c.decodeIfPresent(Int64.self, forKey: .totalBytes) ?? 0
    }

    public var isValid: Bool {
        format == Self.formatIdentifier && version >= 1 && version <= Self.currentVersion && !categories.isEmpty
    }
}

public struct BackupRecord: Identifiable, Equatable, Sendable {
    public var fileName: String
    public var url: URL
    public var sizeBytes: Int64
    public var createdAt: Date
    public var categories: [BackupCategory]

    public var id: String { fileName }

    public init(fileName: String, url: URL, sizeBytes: Int64, createdAt: Date, categories: [BackupCategory]) {
        self.fileName = fileName
        self.url = url
        self.sizeBytes = sizeBytes
        self.createdAt = createdAt
        self.categories = categories
    }
}

public struct BackupRestoreSummary: Equatable, Sendable {
    public var categories: [BackupCategory]
    public var fileCount: Int
    public var requiresRestart: Bool
    public var notes: [String]

    public init(categories: [BackupCategory] = [], fileCount: Int = 0,
                requiresRestart: Bool = false, notes: [String] = []) {
        self.categories = categories
        self.fileCount = fileCount
        self.requiresRestart = requiresRestart
        self.notes = notes
    }
}

public enum BackupError: LocalizedError {
    case emptySelection
    case io(String)
    case zip(String)
    case invalidArchive(String)
    case missingCertificateData
    case missingCertificateImporter
    case restoreFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptySelection: return L10n.t("请至少选择一个要备份的内容")
        case .io(let message): return L10n.f("读写备份文件失败：{0}", message)
        case .zip(let message): return L10n.f("压缩备份文件失败：{0}", message)
        case .invalidArchive(let message): return L10n.f("不是有效的 Deep Sleep 备份文件：{0}", message)
        case .missingCertificateData: return L10n.t("没有导出证书中心的备份数据")
        case .missingCertificateImporter: return L10n.t("当前环境不能恢复证书中心的数据")
        case .restoreFailed(let message): return L10n.f("恢复备份失败：{0}", message)
        }
    }
}

// MARK: - 路径

public struct BackupPaths: Sendable {
    public var home: URL
    public var supportRoot: URL
    public var devToolsRoot: URL

    public init(home: URL = URL(fileURLWithPath: NSHomeDirectory()),
                supportRoot: URL? = nil,
                devToolsRoot: URL? = nil) {
        self.home = home
        let support = supportRoot ?? home
            .appendingPathComponent("Library/Application Support/DeepSleep", isDirectory: true)
        self.supportRoot = support
        self.devToolsRoot = devToolsRoot ?? support.appendingPathComponent("DevTools", isDirectory: true)
    }

    public static func `default`() -> BackupPaths { BackupPaths() }

    public var backupDirectory: URL { supportRoot.appendingPathComponent("Backups", isDirectory: true) }
    public var preferencesDirectory: URL { home.appendingPathComponent("Library/Preferences", isDirectory: true) }
    public var settingsFile: URL { backupDirectory.appendingPathComponent("settings.json") }
}

// MARK: - 定时计算

public enum BackupSchedule {
    /// 下一次定时备份时间（严格晚于 now）；未开启时返回 nil。
    public static func nextDate(after now: Date,
                                settings: BackupSettings,
                                calendar: Calendar = .current) -> Date? {
        guard settings.scheduleEnabled else { return nil }
        let startOfDay = calendar.startOfDay(for: now)
        for offset in 0...8 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: startOfDay) else { continue }
            if settings.frequency == .weekly,
               calendar.component(.weekday, from: day) != settings.weekday {
                continue
            }
            var comps = calendar.dateComponents([.year, .month, .day], from: day)
            comps.hour = settings.hour
            comps.minute = settings.minute
            comps.second = 0
            guard let candidate = calendar.date(from: comps) else { continue }
            if candidate > now { return candidate }
        }
        return nil
    }
}

// MARK: - 备份库

public enum BackupLibrary {

    public static let manifestFileName = "manifest.json"

    public static func sidecarURL(for archive: URL) -> URL {
        archive.appendingPathExtension("json")
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    public static func encodeManifest(_ manifest: BackupManifest) throws -> Data {
        try encoder.encode(manifest)
    }

    public static func decodeManifest(_ data: Data) throws -> BackupManifest {
        try decoder.decode(BackupManifest.self, from: data)
    }

    public static func writeSidecar(manifest: BackupManifest, for archive: URL) {
        guard let data = try? encodeManifest(manifest) else { return }
        try? data.write(to: sidecarURL(for: archive), options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: sidecarURL(for: archive).path)
    }

    public static func record(at archive: URL, manifest: BackupManifest? = nil) -> BackupRecord? {
        let values = try? archive.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
        let size = Int64(values?.fileSize ?? 0)
        var loaded = manifest
        if loaded == nil,
           let data = try? Data(contentsOf: sidecarURL(for: archive)),
           let decoded = try? decodeManifest(data) {
            loaded = decoded
        }
        if loaded == nil {
            loaded = try? BackupArchive.readManifest(archive: archive)
        }
        let created = loaded?.createdAt ?? values?.creationDate ?? Date()
        return BackupRecord(fileName: archive.lastPathComponent,
                            url: archive,
                            sizeBytes: size,
                            createdAt: created,
                            categories: loaded?.categories ?? [])
    }

    public static func records(in directory: URL) -> [BackupRecord] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(at: directory,
                                                     includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        return urls
            .filter { $0.pathExtension.lowercased() == "zip" }
            .compactMap { record(at: $0) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public static func archiveFileName(now: Date = Date(), calendar: Calendar = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "DeepSleep-Backup-\(formatter.string(from: now)).zip"
    }
}

/// 只保留最近 N 份备份，更早的存档与附属清单一起删除。
public enum BackupRetention {
    @discardableResult
    public static func trim(in directory: URL, keep limit: Int) -> Int {
        let keep = max(1, limit)
        let records = BackupLibrary.records(in: directory)
        guard records.count > keep else { return 0 }
        let fm = FileManager.default
        var removed = 0
        for record in records.dropFirst(keep) {
            if (try? fm.removeItem(at: record.url)) != nil { removed += 1 }
            try? fm.removeItem(at: BackupLibrary.sidecarURL(for: record.url))
        }
        return removed
    }
}
