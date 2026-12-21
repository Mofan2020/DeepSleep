//
//  BackupService.swift
//  Deep Sleep
//
//  备份中心：手动 / 定时备份、自动清理旧备份、导出、导入与恢复。
//

import Foundation
import Combine

@MainActor
public final class BackupService: ObservableObject {

    @Published public private(set) var records: [BackupRecord] = []
    @Published public private(set) var settings: BackupSettings
    @Published public private(set) var isWorking = false
    @Published public private(set) var statusMessage: String?

    /// 运行日志出口，由应用层接到 SleepController；测试里不设置。
    public var onLog: ((String, Bool) -> Void)?
    @Published public var lastError: String?
    @Published public private(set) var lastRestoreSummary: BackupRestoreSummary?
    @Published public private(set) var nextScheduledDate: Date?

    private let paths: BackupPaths
    private let pauseDatabases: (() async -> [UUID])?
    private let resumeDatabases: (([UUID]) async -> Void)?
    private let stopDevToolsForRestore: (() async -> Void)?
    private let certificateExporter: (() throws -> Data)?
    private let certificateImporter: ((Data) throws -> Int)?
    private let preferencesApplier: ((URL) throws -> Void)?
    private var timer: Timer?

    public init(paths: BackupPaths = .default(),
                pauseDatabases: (() async -> [UUID])? = nil,
                resumeDatabases: (([UUID]) async -> Void)? = nil,
                stopDevToolsForRestore: (() async -> Void)? = nil,
                certificateExporter: (() throws -> Data)? = nil,
                certificateImporter: ((Data) throws -> Int)? = nil,
                preferencesApplier: ((URL) throws -> Void)? = nil) {
        self.paths = paths
        self.pauseDatabases = pauseDatabases
        self.resumeDatabases = resumeDatabases
        self.stopDevToolsForRestore = stopDevToolsForRestore
        self.certificateExporter = certificateExporter
        self.certificateImporter = certificateImporter
        self.preferencesApplier = preferencesApplier
        self.settings = Self.loadSettings(paths: paths)
        try? FileManager.default.createDirectory(at: paths.backupDirectory, withIntermediateDirectories: true)
        self.records = BackupLibrary.records(in: paths.backupDirectory)
        recomputeNextScheduledDate()
        startTimer()
    }

    deinit {
        timer?.invalidate()
    }

    // MARK: - 设置

    private static func loadSettings(paths: BackupPaths) -> BackupSettings {
        guard let data = try? Data(contentsOf: paths.settingsFile),
              let decoded = try? JSONDecoder().decode(BackupSettings.self, from: data) else {
            return BackupSettings()
        }
        return decoded
    }

    private func saveSettings() {
        do {
            try FileManager.default.createDirectory(at: paths.backupDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(settings)
            try data.write(to: paths.settingsFile, options: .atomic)
        } catch {
            lastError = L10n.f("保存备份设置失败：{0}", error.localizedDescription)
        }
    }

    private func updateSettings(_ mutate: (inout BackupSettings) -> Void) {
        var updated = settings
        mutate(&updated)
        updated.retentionCount = min(365, max(1, updated.retentionCount))
        updated.hour = min(23, max(0, updated.hour))
        updated.minute = min(59, max(0, updated.minute))
        updated.weekday = min(7, max(1, updated.weekday))
        settings = updated
        saveSettings()
        recomputeNextScheduledDate()
    }

    public func setCategory(_ category: BackupCategory, enabled: Bool) {
        updateSettings { settings in
            if enabled { settings.selectedCategories.insert(category) }
            else { settings.selectedCategories.remove(category) }
        }
    }

    public func setScheduleEnabled(_ enabled: Bool) {
        updateSettings { $0.scheduleEnabled = enabled }
    }

    public func setFrequency(_ frequency: BackupFrequency) {
        updateSettings { $0.frequency = frequency }
    }

    public func setWeekday(_ weekday: Int) {
        updateSettings { $0.weekday = weekday }
    }

    public func setTime(hour: Int, minute: Int) {
        updateSettings { $0.hour = hour; $0.minute = minute }
    }

    public func setAutoCleanup(_ enabled: Bool) {
        updateSettings { $0.autoCleanup = enabled }
        if enabled { applyRetention() }
    }

    public func setRetentionCount(_ count: Int) {
        updateSettings { $0.retentionCount = count }
        if settings.autoCleanup { applyRetention() }
    }

    // MARK: - 定时

    private func startTimer() {
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                await self?.tickScheduler()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func recomputeNextScheduledDate(now: Date = Date()) {
        nextScheduledDate = BackupSchedule.nextDate(after: now, settings: settings)
    }

    /// 定时器 / 测试调用的检查点：到时间就创建一份计划备份，并排定下一次。
    public func tickScheduler(now: Date = Date()) async {
        guard settings.scheduleEnabled, !isWorking,
              let next = nextScheduledDate, now >= next else { return }
        _ = await createBackup(categories: settings.selectedCategories, now: now)
        recomputeNextScheduledDate(now: Date())
    }

    // MARK: - 列表

    public func note(_ message: String) {
        statusMessage = message
    }

    public func reload() {
        try? FileManager.default.createDirectory(at: paths.backupDirectory, withIntermediateDirectories: true)
        records = BackupLibrary.records(in: paths.backupDirectory)
        recomputeNextScheduledDate()
    }

    // MARK: - 手动 / 定时备份

    /// 创建一份备份；categories 为 nil 时使用设置里勾选的内容。
    @discardableResult
    public func createBackup(categories: Set<BackupCategory>? = nil,
                             now: Date = Date()) async -> BackupRecord? {
        guard !isWorking else {
            lastError = L10n.t("已有备份任务在进行，请等待完成")
            return nil
        }
        let selected = categories ?? settings.selectedCategories
        guard !selected.isEmpty else {
            lastError = BackupError.emptySelection.localizedDescription
            return nil
        }
        isWorking = true
        lastError = nil
        statusMessage = L10n.t("正在准备备份…")
        defer {
            // 成功时保留「备份完成：…」让用户看得到结果；失败时 catch 里已经清掉。
            isWorking = false
        }

        var pausedDatabases: [UUID] = []
        if selected.contains(.databases), let pauseDatabases {
            pausedDatabases = await pauseDatabases()
        }

        var created: BackupRecord?
        var failure: Error?
        do {
            statusMessage = L10n.f("正在备份 {0} 类内容…", selected.count)
            let certificateData: Data?
            if selected.contains(.certificates) {
                guard let certificateExporter else { throw BackupError.missingCertificateData }
                certificateData = try certificateExporter()
            } else {
                certificateData = nil
            }
            let prepared = try BackupArchive.prepareSnapshot(paths: paths,
                                                             categories: selected,
                                                             certificateBackup: certificateData,
                                                             now: now)
            defer { try? FileManager.default.removeItem(at: prepared.stageURL) }
            let archiveURL = uniqueArchiveURL(now: now)
            try BackupArchive.zip(directory: prepared.stageURL, to: archiveURL)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: archiveURL.path)
            BackupLibrary.writeSidecar(manifest: prepared.manifest, for: archiveURL)
            applyRetention()
            let archiveResolved = archiveURL.resolvingSymlinksInPath()
            if let record = records.first(where: { $0.url.resolvingSymlinksInPath() == archiveResolved }) {
                created = record
                statusMessage = L10n.f("备份完成：{0}", record.fileName)
            } else if let record = BackupLibrary.record(at: archiveURL, manifest: prepared.manifest) {
                created = record
                records.insert(record, at: 0)
                statusMessage = L10n.f("备份完成：{0}", record.fileName)
            }
        } catch {
            failure = error
        }

        if !pausedDatabases.isEmpty {
            await resumeDatabases?(pausedDatabases)
        }
        if let failure {
            lastError = failure.localizedDescription
            statusMessage = nil
            onLog?("备份中心：备份失败：\(failure.localizedDescription)", true)
            return nil
        }
        if let created {
            onLog?("备份中心：备份完成 \(created.fileName)", false)
        }
        return created
    }

    private func uniqueArchiveURL(now: Date) -> URL {
        let fm = FileManager.default
        let base = BackupLibrary.archiveFileName(now: now)
        var candidate = paths.backupDirectory.appendingPathComponent(base)
        var index = 2
        while fm.fileExists(atPath: candidate.path) {
            let stem = (base as NSString).deletingPathExtension
            candidate = paths.backupDirectory.appendingPathComponent("\(stem)-\(index).zip")
            index += 1
        }
        return candidate
    }

    private func applyRetention() {
        if settings.autoCleanup {
            _ = BackupRetention.trim(in: paths.backupDirectory, keep: settings.retentionCount)
        }
        records = BackupLibrary.records(in: paths.backupDirectory)
    }

    // MARK: - 导出 / 导入 / 恢复 / 删除

    public func exportBackup(_ record: BackupRecord, to destination: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: record.url.path) else {
            throw BackupError.io(L10n.t("备份文件已经不在磁盘上"))
        }
        if destination.resolvingSymlinksInPath() == record.url.resolvingSymlinksInPath() {
            return
        }
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: record.url, to: destination)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
    }

    @discardableResult
    public func importBackup(from source: URL) throws -> BackupRecord {
        let manifest = try BackupArchive.validate(archive: source)
        let fm = FileManager.default
        try fm.createDirectory(at: paths.backupDirectory, withIntermediateDirectories: true)
        let sourceResolved = source.resolvingSymlinksInPath()
        let backupDirResolved = paths.backupDirectory.resolvingSymlinksInPath()
        if sourceResolved.deletingLastPathComponent() == backupDirResolved,
           fm.fileExists(atPath: sourceResolved.path) {
            if let existing = BackupLibrary.records(in: paths.backupDirectory).first(where: {
                $0.url.resolvingSymlinksInPath() == sourceResolved
            }) {
                return existing
            }
        }
        let name = source.lastPathComponent.isEmpty ? BackupLibrary.archiveFileName() : source.lastPathComponent
        var destination = paths.backupDirectory.appendingPathComponent(name)
        var index = 2
        while fm.fileExists(atPath: destination.path) {
            let stem = (name as NSString).deletingPathExtension
            let ext = (name as NSString).pathExtension
            destination = paths.backupDirectory.appendingPathComponent("\(stem)-\(index).\(ext)")
            index += 1
        }
        try fm.copyItem(at: source, to: destination)
        BackupLibrary.writeSidecar(manifest: manifest, for: destination)
        reload()
        let destinationResolved = destination.resolvingSymlinksInPath()
        if let record = records.first(where: { $0.url.resolvingSymlinksInPath() == destinationResolved }) {
            return record
        }
        throw BackupError.io(L10n.t("导入后找不到备份文件"))
    }

    public func deleteBackup(_ record: BackupRecord) {
        let fm = FileManager.default
        try? fm.removeItem(at: record.url)
        try? fm.removeItem(at: BackupLibrary.sidecarURL(for: record.url))
        reload()
    }

    /// 从备份存档恢复（直接对备份文件操作，导入与本地备份都可恢复）。
    public func restoreBackup(_ record: BackupRecord) async {
        guard !isWorking else {
            lastError = L10n.t("已有备份任务在进行，请等待完成")
            return
        }
        isWorking = true
        lastError = nil
        lastRestoreSummary = nil
        statusMessage = L10n.t("正在恢复备份…")
        defer {
            isWorking = false
        }
        let fm = FileManager.default
        let temp = fm.temporaryDirectory
            .appendingPathComponent("DeepSleepRestore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: temp) }
        do {
            let manifest = try BackupArchive.validate(archive: record.url)
            try BackupArchive.unzip(archive: record.url, to: temp)
            let devToolsCategories: Set<BackupCategory> = [.devToolsConfig, .websites, .databases, .packages]
            var stoppedDevTools = false
            if !devToolsCategories.isDisjoint(with: Set(manifest.categories)) {
                await stopDevToolsForRestore?()
                stoppedDevTools = true
            }
            var summary = try BackupRestore.apply(
                extracted: temp,
                manifest: manifest,
                paths: paths,
                certificateImport: certificateImporter,
                preferencesApplier: preferencesApplier
            )
            if stoppedDevTools {
                summary.notes.append(L10n.t("恢复前已停止正在运行的开发者工具服务，请按需重新启动"))
            }
            lastRestoreSummary = summary
            let done = L10n.f("恢复完成：{0} 类内容，{1} 个文件", summary.categories.count, summary.fileCount)
            statusMessage = done
            onLog?("备份中心：\(done)", false)
        } catch {
            lastError = error.localizedDescription
            statusMessage = nil
            onLog?("备份中心：恢复失败：\(error.localizedDescription)", true)
        }
    }
}
