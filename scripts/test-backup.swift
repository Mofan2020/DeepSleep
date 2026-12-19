//
//  test-backup.swift
//  DeepSleep 回归测试
//
//  备份中心核心：分类与设置、定时计划、快照收集、ZIP 打包/读取、
//  恢复（含偏好设置与证书导入钩子）、清理旧备份与无效归档拦截。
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

private func read(_ url: URL) -> String? {
    try? String(contentsOf: url, encoding: .utf8)
}

@main
struct BackupTests {

    static func main() {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("DeepSleep Backup Test \(UUID().uuidString.prefix(6))", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)

        do {
            try testSettingsAndDefaults()
            try testSchedule()
            try testSnapshotArchiveAndRestore(base: base)
            try testInvalidArchiveAndRetention(base: base)
        } catch {
            check("测试未抛出异常", false, error.localizedDescription)
        }

        print("断言通过: \(passed) / 失败: \(failed)")
        if failed > 0 { exit(1) }
    }

    // MARK: - 设置

    private static func testSettingsAndDefaults() throws {
        checkEqual("七个备份分类", 7, BackupCategory.allCases.count)
        check("默认包含数据库", BackupCategory.defaultSelection.contains(.databases))
        check("默认包含网站文件", BackupCategory.defaultSelection.contains(.websites))
        check("默认包含应用设置", BackupCategory.defaultSelection.contains(.appSettings))
        check("默认包含证书中心", BackupCategory.defaultSelection.contains(.certificates))
        check("默认备份不含大体积软件包", !BackupCategory.defaultSelection.contains(.packages))
        check("分类标题、说明、图标都不为空", BackupCategory.allCases.allSatisfy {
            !$0.title.isEmpty && !$0.detail.isEmpty && !$0.symbol.isEmpty
        })

        let settings = BackupSettings(selectedCategories: [.appSettings, .websites, .databases],
                                      scheduleEnabled: true,
                                      frequency: .weekly,
                                      weekday: 4,
                                      hour: 22,
                                      minute: 15,
                                      autoCleanup: false,
                                      retentionCount: 12)
        let encoded = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(BackupSettings.self, from: encoded)
        checkEqual("设置往返保留", settings, decoded)

        let legacy = try JSONDecoder().decode(BackupSettings.self, from: Data("{}".utf8))
        checkEqual("缺字段时用默认设置", BackupSettings(), legacy)

        let clamped = try JSONDecoder().decode(
            BackupSettings.self,
            from: Data(#"{"retentionCount":0,"hour":99,"minute":-3,"weekday":12}"#.utf8)
        )
        checkEqual("保留份数下限 1", 1, clamped.retentionCount)
        checkEqual("小时收敛到 23", 23, clamped.hour)
        checkEqual("分钟收敛到 0", 0, clamped.minute)
        checkEqual("星期收敛到 7", 7, clamped.weekday)
    }

    // MARK: - 定时

    private static func testSchedule() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let formatter = ISO8601DateFormatter()
        let now = formatter.date(from: "2026-12-19T02:00:00Z")! // 周六

        var settings = BackupSettings(scheduleEnabled: true, frequency: .daily, hour: 3, minute: 30)
        let sameDay = BackupSchedule.nextDate(after: now, settings: settings, calendar: calendar)
        checkEqual("每天定时：当天稍晚", formatter.string(from: sameDay ?? Date()), "2026-12-19T03:30:00Z")

        let later = formatter.date(from: "2026-12-19T04:00:00Z")!
        let tomorrow = BackupSchedule.nextDate(after: later, settings: settings, calendar: calendar)
        checkEqual("每天定时：已过时刻顺延到次日", formatter.string(from: tomorrow ?? Date()), "2026-12-20T03:30:00Z")

        settings.frequency = .weekly
        settings.weekday = 2 // 周一
        let weekly = BackupSchedule.nextDate(after: now, settings: settings, calendar: calendar)
        checkEqual("每周定时：跳到下一个周一", formatter.string(from: weekly ?? Date()), "2026-12-21T03:30:00Z")

        // 恰好等于计划时刻时不能重复触发，要排下一次。
        let exactly = formatter.date(from: "2026-12-21T03:30:00Z")!
        let afterExact = BackupSchedule.nextDate(after: exactly, settings: settings, calendar: calendar)
        checkEqual("恰好到点后顺延一周", formatter.string(from: afterExact ?? Date()), "2026-12-28T03:30:00Z")

        settings.scheduleEnabled = false
        check("关闭定时后没有下一次计划", BackupSchedule.nextDate(after: now, settings: settings, calendar: calendar) == nil)
    }

    // MARK: - 快照、压缩、恢复

    private static func testSnapshotArchiveAndRestore(base: URL) throws {
        let fm = FileManager.default
        let root = base.appendingPathComponent("source root", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let support = home.appendingPathComponent("Library/Application Support/DeepSleep", isDirectory: true)
        let devtools = support.appendingPathComponent("DevTools", isDirectory: true)
        let paths = BackupPaths(home: home, supportRoot: support, devToolsRoot: devtools)

        let prefs = paths.preferencesDirectory
        try write("settings-a", to: prefs.appendingPathComponent("com.skyc8266.deepsleep.plist"))
        try write("settings-b", to: prefs.appendingPathComponent("com.skyc8266.deepsleep.audio.v1.plist"))
        try write("not-ours", to: prefs.appendingPathComponent("com.other.app.plist"))
        let launchAgents = paths.home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        try write("<plist>agent</plist>", to: launchAgents.appendingPathComponent("com.skyc8266.deepsleep.plist"))
        try write("<plist>other</plist>", to: launchAgents.appendingPathComponent("com.other.service.plist"))

        try write(#"{"monitors":[1]}"#, to: support.appendingPathComponent("uptime-monitors.json"))
        try write("sqlite-data", to: support.appendingPathComponent("llm-gateway.sqlite"))
        try write(#"{"certificates":"keep-out"}"#, to: support.appendingPathComponent("certificates.json"))
        try write("old backup", to: support.appendingPathComponent("Backups/old.zip"))
        try write("devtools-config", to: devtools.appendingPathComponent("devtools.json"))
        try write("server { listen 8080; }", to: devtools.appendingPathComponent("config/nginx/default.conf"))
        try write("<h1>site</h1>", to: devtools.appendingPathComponent("sites/demo/index.html"))
        try write("19", to: devtools.appendingPathComponent("data/postgres/19.0/PG_VERSION"))
        try write("redis-binary", to: devtools.appendingPathComponent("packages/redis/8.12.2/bin/redis-server"))

        let allRequested: Set<BackupCategory> = [
            .appSettings, .appData, .certificates, .devToolsConfig, .websites, .databases
        ]
        let fixedDate = Date(timeIntervalSince1970: 1_795_000_000)
        let certificatePayload = Data(#"{"format":"certificate-backup","version":1,"authorities":[]}"#.utf8)

        let prepared = try BackupArchive.prepareSnapshot(paths: paths,
                                                         categories: allRequested,
                                                         certificateBackup: certificatePayload,
                                                         now: fixedDate)
        defer { try? fm.removeItem(at: prepared.stageURL) }

        let manifest = prepared.manifest
        check("清单有效", manifest.isValid)
        checkEqual("清单分类数量", 6, manifest.categories.count)
        check("清单记录文件数与字节", manifest.fileCount > 0 && manifest.totalBytes > 0)
        check("清单记录应用版本", !manifest.appVersion.isEmpty)
        checkEqual("清单创建时间", fixedDate, manifest.createdAt)

        let catRoot = prepared.stageURL.appendingPathComponent("categories", isDirectory: true)
        checkEqual("偏好设置收集两份",
                   "settings-a",
                   read(catRoot.appendingPathComponent("appSettings/com.skyc8266.deepsleep.plist")))
        check("不收集其它应用的偏好",
              !fm.fileExists(atPath: catRoot.appendingPathComponent("appSettings/com.other.app.plist").path))
        checkEqual("收集本应用的 LaunchAgent",
                   "<plist>agent</plist>",
                   read(catRoot.appendingPathComponent("appSettings/launchAgents/com.skyc8266.deepsleep.plist")))
        check("不收集其它应用的 LaunchAgent",
              !fm.fileExists(atPath: catRoot.appendingPathComponent("appSettings/launchAgents/com.other.service.plist").path))
        checkEqual("应用数据收集监控文件",
                   #"{"monitors":[1]}"#,
                   read(catRoot.appendingPathComponent("appData/uptime-monitors.json")))
        checkEqual("应用数据收集 Gateway 数据库",
                   "sqlite-data",
                   read(catRoot.appendingPathComponent("appData/llm-gateway.sqlite")))
        check("应用数据不重复收证书配置",
              !fm.fileExists(atPath: catRoot.appendingPathComponent("appData/certificates.json").path))
        check("应用数据不收集备份目录",
              !fm.fileExists(atPath: catRoot.appendingPathComponent("appData/Backups").path))
        checkEqual("证书数据写入",
                   String(decoding: certificatePayload, as: UTF8.self),
                   read(catRoot.appendingPathComponent("certificates/certificates-backup.json")))
        checkEqual("开发者工具配置收集",
                   "server { listen 8080; }",
                   read(catRoot.appendingPathComponent("devToolsConfig/config/nginx/default.conf")))
        checkEqual("工具设置收集",
                   "devtools-config",
                   read(catRoot.appendingPathComponent("devToolsConfig/devtools.json")))
        checkEqual("网站文件收集",
                   "<h1>site</h1>",
                   read(catRoot.appendingPathComponent("websites/sites/demo/index.html")))
        checkEqual("数据库数据收集",
                   "19",
                   read(catRoot.appendingPathComponent("databases/data/postgres/19.0/PG_VERSION")))

        // 压缩与读取
        let archive = root.appendingPathComponent("export/DeepSleep Backup Test.zip")
        try BackupArchive.zip(directory: prepared.stageURL, to: archive)
        try? fm.removeItem(at: prepared.stageURL)
        check("ZIP 已生成", fm.fileExists(atPath: archive.path))
        let attributes = try fm.attributesOfItem(atPath: archive.path)
        check("备份文件体积大于零", (attributes[.size] as? Int64 ?? 0) > 0)

        let validated = try BackupArchive.validate(archive: archive)
        checkEqual("从压缩包读回清单分类", manifest.categories, validated.categories)
        checkEqual("从压缩包读回文件数", manifest.fileCount, validated.fileCount)
        BackupLibrary.writeSidecar(manifest: validated, for: archive)
        let records = BackupLibrary.records(in: archive.deletingLastPathComponent())
        checkEqual("备份库列出 1 份", 1, records.count)
        checkEqual("记录分类与清单一致", manifest.categories, records.first?.categories ?? [])
        check("记录时间来自清单", abs((records.first?.createdAt.timeIntervalSince(fixedDate)) ?? 99) < 1)
        check("附属清单存在", fm.fileExists(atPath: BackupLibrary.sidecarURL(for: archive).path))

        // 解压并恢复到另一套目录
        let restoredRoot = base.appendingPathComponent("restore target", isDirectory: true)
        let restoreHome = restoredRoot.appendingPathComponent("home", isDirectory: true)
        let restoreSupport = restoreHome.appendingPathComponent("Library/Application Support/DeepSleep", isDirectory: true)
        let restoreDevtools = restoreSupport.appendingPathComponent("DevTools", isDirectory: true)
        let restorePaths = BackupPaths(home: restoreHome, supportRoot: restoreSupport, devToolsRoot: restoreDevtools)
        try write("stale", to: restoreDevtools.appendingPathComponent("sites/old/stale.txt"))
        try write("old app data", to: restoreSupport.appendingPathComponent("uptime-monitors.json"))

        let extracted = base.appendingPathComponent("extracted", isDirectory: true)
        try BackupArchive.unzip(archive: archive, to: extracted)

        final class Capture {
            var preferences: [String] = []
            var certificateData: Data?
            var importedCount = 0
        }
        let capture = Capture()
        let summary = try BackupRestore.apply(
            extracted: extracted,
            manifest: validated,
            paths: restorePaths,
            certificateImport: { data in
                capture.certificateData = data
                capture.importedCount = 2
                return 2
            },
            preferencesApplier: { url in
                capture.preferences.append(url.lastPathComponent)
            }
        )

        checkEqual("恢复两份偏好设置", 2, capture.preferences.count)
        check("偏好设置应用器收到我们的 plist",
              capture.preferences.contains("com.skyc8266.deepsleep.plist") &&
              capture.preferences.contains("com.skyc8266.deepsleep.audio.v1.plist"))
        checkEqual("证书导入器收到原始证书备份", certificatePayload, capture.certificateData)
        checkEqual("应用数据恢复覆盖旧内容",
                   #"{"monitors":[1]}"#,
                   read(restoreSupport.appendingPathComponent("uptime-monitors.json")))
        checkEqual("Gateway 数据库恢复",
                   "sqlite-data",
                   read(restoreSupport.appendingPathComponent("llm-gateway.sqlite")))
        check("恢复不会写回证书配置文件",
              !fm.fileExists(atPath: restoreSupport.appendingPathComponent("certificates.json").path))
        let restoredAgent = restoreHome.appendingPathComponent("Library/LaunchAgents/com.skyc8266.deepsleep.plist")
        checkEqual("恢复 LaunchAgent", "<plist>agent</plist>", read(restoredAgent))
        checkEqual("网站恢复", "<h1>site</h1>",
                   read(restoreDevtools.appendingPathComponent("sites/demo/index.html")))
        check("网站恢复是整目录替换（旧文件消失）",
              !fm.fileExists(atPath: restoreDevtools.appendingPathComponent("sites/old/stale.txt").path))
        checkEqual("数据库恢复", "19",
                   read(restoreDevtools.appendingPathComponent("data/postgres/19.0/PG_VERSION")))
        checkEqual("开发者工具配置恢复", "devtools-config",
                   read(restoreDevtools.appendingPathComponent("devtools.json")))
        checkEqual("服务配置恢复", "server { listen 8080; }",
                   read(restoreDevtools.appendingPathComponent("config/nginx/default.conf")))
        check("恢复摘要包含六类", summary.categories.count == 6)
        check("恢复摘要要求重启", summary.requiresRestart)
        check("恢复摘要包含证书与重启说明", summary.notes.count >= 2)
        check("恢复摘要文件计数包裹证书导入数", summary.fileCount >= 9)

        // 大体积软件包是可选项，单独验证
        let packageOnly = try BackupArchive.prepareSnapshot(paths: paths,
                                                             categories: [.packages],
                                                             now: fixedDate)
        defer { try? fm.removeItem(at: packageOnly.stageURL) }
        checkEqual("软件包可单独选择",
                   "redis-binary",
                   read(packageOnly.stageURL.appendingPathComponent(
                       "categories/packages/packages/redis/8.12.2/bin/redis-server")))
        check("软件包分类不要求证书数据", packageOnly.manifest.isValid)

        // 没有选择任何内容时必须拒绝
        var emptyRejected = false
        do {
            _ = try BackupArchive.prepareSnapshot(paths: paths, categories: [], now: fixedDate)
        } catch BackupError.emptySelection {
            emptyRejected = true
        } catch {
            emptyRejected = false
        }
        check("空选择被拒绝", emptyRejected)
    }

    // MARK: - 无效归档与清理

    private static func testInvalidArchiveAndRetention(base: URL) throws {
        let fm = FileManager.default
        let badDir = base.appendingPathComponent("bad", isDirectory: true)
        try fm.createDirectory(at: badDir, withIntermediateDirectories: true)
        let bad = badDir.appendingPathComponent("not-a-backup.zip")
        try write("plain text", to: bad)
        var invalidRejected = false
        do {
            _ = try BackupArchive.validate(archive: bad)
        } catch BackupError.invalidArchive {
            invalidRejected = true
        } catch {
            invalidRejected = false
        }
        check("非备份 ZIP 被拒绝", invalidRejected)

        // 只含错误清单的 ZIP
        let wrongStage = base.appendingPathComponent("wrong-stage", isDirectory: true)
        try write(#"{"format":"other","version":1,"categories":[]}"#,
                  to: wrongStage.appendingPathComponent("manifest.json"))
        let wrongArchive = base.appendingPathComponent("wrong.zip")
        try BackupArchive.zip(directory: wrongStage, to: wrongArchive)
        var wrongFormatRejected = false
        do {
            _ = try BackupArchive.validate(archive: wrongArchive)
        } catch BackupError.invalidArchive {
            wrongFormatRejected = true
        } catch {
            wrongFormatRejected = false
        }
        check("格式标识不对的归档被拒绝", wrongFormatRejected)

        // 自动清理：保留最近 N 份，最老的 ZIP 与附属清单一起删
        let library = base.appendingPathComponent("library", isDirectory: true)
        try fm.createDirectory(at: library, withIntermediateDirectories: true)
        let dates = (0..<4).map { Date(timeIntervalSince1970: 1_795_000_000 + Double($0) * 3600) }
        for (index, date) in dates.enumerated() {
            let archive = library.appendingPathComponent("backup-\(index).zip")
            try Data("zip-\(index)".utf8).write(to: archive)
            let manifest = BackupManifest(createdAt: date,
                                          appVersion: "test",
                                          categories: [.appSettings],
                                          fileCount: index + 1)
            BackupLibrary.writeSidecar(manifest: manifest, for: archive)
        }
        let before = BackupLibrary.records(in: library)
        checkEqual("清理前 4 份按时间倒序", ["backup-3.zip", "backup-2.zip", "backup-1.zip", "backup-0.zip"],
                   before.map(\.fileName))
        let removed = BackupRetention.trim(in: library, keep: 2)
        checkEqual("清理掉 2 份旧备份", 2, removed)
        let after = BackupLibrary.records(in: library)
        checkEqual("保留最新 2 份", ["backup-3.zip", "backup-2.zip"], after.map(\.fileName))
        check("最老的 ZIP 被删除", !fm.fileExists(atPath: library.appendingPathComponent("backup-0.zip").path))
        check("最老的附属清单被删除",
              !fm.fileExists(atPath: BackupLibrary.sidecarURL(for: library.appendingPathComponent("backup-0.zip")).path))
        check("最新一份保留", fm.fileExists(atPath: library.appendingPathComponent("backup-3.zip").path))

        // keep 传 0 时按至少保留 1 份处理
        let removedZero = BackupRetention.trim(in: library, keep: 0)
        checkEqual("keep 0 只清掉多余的一份", 1, removedZero)
        checkEqual("keep 0 仍留最新一份", ["backup-3.zip"],
                   BackupLibrary.records(in: library).map(\.fileName))
    }
}
