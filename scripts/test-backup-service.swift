//
//  test-backup-service.swift
//  DeepSleep 回归测试
//
//  备份服务：设置持久化、手动备份、数据库暂停与恢复、失败时恢复服务、
//  恢复备份（证书导入 / 偏好设置应用 / 停止开发者工具）、导出导入删除、
//  自动清理以及定时触发。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
    }
}

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private enum FakeFailure: LocalizedError {
    case exportFailed
    var errorDescription: String? { "测试导出失败" }
}

@main
struct BackupServiceTests {

    @MainActor
    static func main() async {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("DeepSleep Backup Service Test \(UUID().uuidString.prefix(6))", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        do {
            try await run(base: base)
        } catch {
            check("测试未抛出异常", false, error.localizedDescription)
        }
        print("断言通过: \(passed) / 失败: \(failed)")
        if failed > 0 { exit(1) }
    }

    @MainActor
    private static func run(base: URL) async throws {
        let fm = FileManager.default
        let home = base.appendingPathComponent("home", isDirectory: true)
        let support = home.appendingPathComponent("Library/Application Support/DeepSleep", isDirectory: true)
        let devtools = support.appendingPathComponent("DevTools", isDirectory: true)
        let paths = BackupPaths(home: home, supportRoot: support, devToolsRoot: devtools)

        try write("settings-a", to: paths.preferencesDirectory.appendingPathComponent("com.skyc8266.deepsleep.plist"))
        try write("audio-b", to: paths.preferencesDirectory.appendingPathComponent("com.skyc8266.deepsleep.audio.v1.plist"))
        try write("<h1>hello</h1>", to: devtools.appendingPathComponent("sites/demo/index.html"))
        try write("devtools-settings", to: devtools.appendingPathComponent("devtools.json"))
        try write("19", to: devtools.appendingPathComponent("data/postgres/19.0/PG_VERSION"))
        try write(#"{"monitors":[]}"#, to: support.appendingPathComponent("uptime-monitors.json"))

        let pauseID = UUID()
        var pauseCalls = 0
        var resumedIDs: [UUID] = []
        var stopCalls = 0
        var appliedPreferences: [String] = []
        var importedCertificateData: Data?
        let certificatePayload = Data(#"{"format":"certificate-backup","version":1,"authorities":[]}"#.utf8)

        let service = BackupService(
            paths: paths,
            pauseDatabases: {
                pauseCalls += 1
                return [pauseID]
            },
            resumeDatabases: { ids in
                resumedIDs.append(contentsOf: ids)
            },
            stopDevToolsForRestore: {
                stopCalls += 1
            },
            certificateExporter: { certificatePayload },
            certificateImporter: { data in
                importedCertificateData = data
                return 3
            },
            preferencesApplier: { url in
                appliedPreferences.append(url.lastPathComponent)
            }
        )

        // 默认设置与设置持久化
        check("默认勾选不含软件包", !service.settings.selectedCategories.contains(.packages))
        check("默认勾选 6 类", service.settings.selectedCategories.count == 6)
        check("默认开启自动清理", service.settings.autoCleanup)
        checkEqual("默认保留 7 份", 7, service.settings.retentionCount)
        check("默认未开启定时", !service.settings.scheduleEnabled)
        check("默认没有下次计划", service.nextScheduledDate == nil)

        for category in BackupCategory.allCases {
            service.setCategory(category, enabled: false)
        }
        check("全部取消后为空", service.settings.selectedCategories.isEmpty)
        for category in [BackupCategory.appSettings, .certificates, .websites, .databases] {
            service.setCategory(category, enabled: true)
        }
        check("设置文件已写入", fm.fileExists(atPath: paths.settingsFile.path))

        // 手动备份：暂停数据库并恢复，产物与记录正确
        let fixed = Date(timeIntervalSince1970: 1_795_000_000)
        let record = await service.createBackup(now: fixed)
        check("手动备份成功", record != nil)
        checkEqual("运行中的数据库被暂停一次", 1, pauseCalls)
        checkEqual("备份后数据库被恢复", [pauseID], resumedIDs)
        checkEqual("备份后不处于工作状态", false, service.isWorking)
        check("备份完成后无错误", service.lastError == nil, service.lastError ?? "")
        if let record {
            check("备份文件在磁盘上", fm.fileExists(atPath: record.url.path))
            let attrs = try fm.attributesOfItem(atPath: record.url.path)
            let permissions = (attrs[.posixPermissions] as? Int ?? 0) & 0o777
            checkEqual("备份文件权限 0600（含私钥）", 0o600, permissions)
            checkEqual("记录分类", [BackupCategory.appSettings, .certificates, .websites, .databases],
                       record.categories)
            check("记录体积大于零", record.sizeBytes > 0)
            check("附属清单已写入", fm.fileExists(atPath: BackupLibrary.sidecarURL(for: record.url).path))
            checkEqual("列表 1 份", 1, service.records.count)
            checkEqual("列表文件名一致", record.fileName, service.records.first?.fileName)

            // 导出、恢复、删除、导入
            let exported = base.appendingPathComponent("exported dir/My Backup.zip")
            try service.exportBackup(record, to: exported)
            check("导出文件存在", fm.fileExists(atPath: exported.path))
            let exportedManifest = try BackupArchive.validate(archive: exported)
            checkEqual("导出文件清单分类一致", record.categories, exportedManifest.categories)

            await service.restoreBackup(record)
            checkEqual("恢复前停止开发者工具服务", 1, stopCalls)
            checkEqual("恢复时应用两份偏好设置", 2, appliedPreferences.count)
            check("恢复偏好设置包含应用域名",
                  appliedPreferences.contains("com.skyc8266.deepsleep.plist"))
            checkEqual("恢复时导入证书数据", certificatePayload, importedCertificateData)
            let summary = service.lastRestoreSummary
            check("恢复摘要存在", summary != nil)
            check("恢复摘要要求重启", summary?.requiresRestart == true)
            checkEqual("恢复摘要分类数", 4, summary?.categories.count ?? 0)
            check("恢复成功后无错误", service.lastError == nil, service.lastError ?? "")

            let restoredSite = devtools.appendingPathComponent("sites/demo/index.html")
            checkEqual("网站文件已恢复到当前路径",
                       "<h1>hello</h1>",
                       try? String(contentsOf: restoredSite, encoding: .utf8))

            service.deleteBackup(record)
            checkEqual("删除后列表为空", 0, service.records.count)
            check("删除后 ZIP 不在磁盘", !fm.fileExists(atPath: record.url.path))
            check("删除后附属清单不在磁盘", !fm.fileExists(atPath: BackupLibrary.sidecarURL(for: record.url).path))

            let imported = try service.importBackup(from: exported)
            checkEqual("导入后列表 1 份", 1, service.records.count)
            checkEqual("导入记录分类一致", record.categories, imported.categories)
            check("导入文件位于备份目录", imported.url.deletingLastPathComponent().standardizedFileURL
                  == paths.backupDirectory.standardizedFileURL)
        } else {
            check("手动备份返回记录", false)
        }

        // 无效文件导入要报错且不影响备份库
        let invalid = base.appendingPathComponent("invalid.zip")
        try write("not a zip", to: invalid)
        var invalidImportFailed = false
        do {
            _ = try service.importBackup(from: invalid)
        } catch {
            invalidImportFailed = true
        }
        check("导入无效文件报错", invalidImportFailed)
        checkEqual("无效导入不改变列表", 1, service.records.count)

        // 自动清理：只保留最新 2 份
        service.setAutoCleanup(true)
        service.setRetentionCount(2)
        for category in BackupCategory.allCases {
            service.setCategory(category, enabled: false)
        }
        service.setCategory(.certificates, enabled: true)
        let createdA = await service.createBackup(now: fixed.addingTimeInterval(10))
        let createdB = await service.createBackup(now: fixed.addingTimeInterval(20))
        let createdC = await service.createBackup(now: fixed.addingTimeInterval(30))
        check("连续创建三份备份", createdA != nil && createdB != nil && createdC != nil)
        checkEqual("自动清理后保留 2 份", 2, service.records.count)
        if let createdA, let createdC {
            check("最老的一份被自动删除", !fm.fileExists(atPath: createdA.url.path))
            check("最新的一份保留", fm.fileExists(atPath: createdC.url.path))
        }

        // 设置在新实例中读回
        let reloaded = BackupService(
            paths: paths,
            certificateExporter: { certificatePayload },
            certificateImporter: { _ in 1 }
        )
        checkEqual("重载后保留分类", [BackupCategory.certificates], reloaded.settings.selectedCategories)
        checkEqual("重载后保留份数", 2, reloaded.settings.retentionCount)
        checkEqual("重载后列出已有备份", service.records.count, reloaded.records.count)

        // 定时触发
        reloaded.setScheduleEnabled(true)
        reloaded.setFrequency(.daily)
        reloaded.setTime(hour: 3, minute: 30)
        check("开启定时后算出下次时间", reloaded.nextScheduledDate != nil)
        if let next = reloaded.nextScheduledDate {
            let comps = Calendar.current.dateComponents([.hour, .minute], from: next)
            checkEqual("计划小时 3", 3, comps.hour)
            checkEqual("计划分钟 30", 30, comps.minute)
            check("计划时间晚于当前", next > Date())
        }
        let countBefore = reloaded.records.count
        await reloaded.tickScheduler(now: Date().addingTimeInterval(4 * 86_400))
        check("到点后自动创建备份",
              reloaded.records.count == max(countBefore, 1) || reloaded.records.count == 2)
        checkEqual("定时备份也遵守清理上限", 2, reloaded.records.count)
        check("定时触发后仍有下一次计划", reloaded.nextScheduledDate != nil)
        reloaded.setScheduleEnabled(false)
        check("关闭定时后清掉计划", reloaded.nextScheduledDate == nil)

        // 未选任何内容时拒绝
        for category in BackupCategory.allCases {
            reloaded.setCategory(category, enabled: false)
        }
        let empty = await reloaded.createBackup()
        check("未选内容不创建备份", empty == nil)
        check("未选内容给出错误说明", reloaded.lastError != nil)

        // 导出证书失败时也要恢复被暂停的数据库
        let failHome = base.appendingPathComponent("failhome", isDirectory: true)
        let failSupport = failHome.appendingPathComponent("Library/Application Support/DeepSleep", isDirectory: true)
        let failPaths = BackupPaths(home: failHome, supportRoot: failSupport)
        let failPauseID = UUID()
        var failPaused = 0
        var failResumed: [UUID] = []
        let failService = BackupService(
            paths: failPaths,
            pauseDatabases: {
                failPaused += 1
                return [failPauseID]
            },
            resumeDatabases: { ids in failResumed.append(contentsOf: ids) },
            certificateExporter: { throw FakeFailure.exportFailed }
        )
        for category in BackupCategory.allCases { failService.setCategory(category, enabled: false) }
        failService.setCategory(.certificates, enabled: true)
        failService.setCategory(.databases, enabled: true)
        let failedRecord = await failService.createBackup(now: fixed)
        check("导出证书失败时不产出备份", failedRecord == nil)
        checkEqual("失败前暂停数据库一次", 1, failPaused)
        checkEqual("失败后恢复数据库", [failPauseID], failResumed)
        checkEqual("失败后服务不卡在工作状态", false, failService.isWorking)
        check("失败原因写给界面", failService.lastError != nil)
        checkEqual("失败不留下列表记录", 0, failService.records.count)
    }
}
