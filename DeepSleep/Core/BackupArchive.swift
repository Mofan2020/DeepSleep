//
//  BackupArchive.swift
//  Deep Sleep
//
//  备份存档：把选中的内容收集到暂存目录，用 ditto 打包成 ZIP，读取 manifest，
//  解压与恢复。归档结构：
//    manifest.json
//    categories/<category rawValue>/...
//

import Foundation

/// 属于本应用的 LaunchAgent 文件名前缀（开机自启、每周重启等）。
private let backupLaunchAgentPrefix = "com.skyc8266.deepsleep"

public enum BackupArchive {

    // MARK: - 暂存与打包

    public struct PreparedSnapshot {
        public var stageURL: URL
        public var manifest: BackupManifest
    }

    private static let appVersion: String = {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }()

    /// 把所选分类复制到临时暂存目录；调用方负责删除 stageURL。
    public static func prepareSnapshot(paths: BackupPaths,
                                       categories: Set<BackupCategory>,
                                       certificateBackup: Data? = nil,
                                       now: Date = Date()) throws -> PreparedSnapshot {
        guard !categories.isEmpty else { throw BackupError.emptySelection }
        let fm = FileManager.default
        let stage = fm.temporaryDirectory
            .appendingPathComponent("DeepSleepBackupStage-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            let categoriesRoot = stage.appendingPathComponent("categories", isDirectory: true)
            try fm.createDirectory(at: categoriesRoot, withIntermediateDirectories: true)

            for category in BackupCategory.allCases where categories.contains(category) {
                let dest = categoriesRoot.appendingPathComponent(category.rawValue, isDirectory: true)
                try fm.createDirectory(at: dest, withIntermediateDirectories: true)
                switch category {
                case .appSettings:
                    try copyAppSettings(paths: paths, to: dest, fm: fm)
                case .appData:
                    try copyAppData(paths: paths, to: dest, fm: fm)
                case .certificates:
                    guard let certificateBackup else { throw BackupError.missingCertificateData }
                    try certificateBackup.write(to: dest.appendingPathComponent("certificates-backup.json"),
                                                options: .atomic)
                case .devToolsConfig:
                    try copyIfExists(paths.devToolsRoot.appendingPathComponent("devtools.json"),
                                     to: dest.appendingPathComponent("devtools.json"), fm: fm)
                    try copyIfExists(paths.devToolsRoot.appendingPathComponent("config", isDirectory: true),
                                     to: dest.appendingPathComponent("config", isDirectory: true), fm: fm)
                case .websites:
                    try copyIfExists(paths.devToolsRoot.appendingPathComponent("sites", isDirectory: true),
                                     to: dest.appendingPathComponent("sites", isDirectory: true), fm: fm)
                case .databases:
                    try copyIfExists(paths.devToolsRoot.appendingPathComponent("data", isDirectory: true),
                                     to: dest.appendingPathComponent("data", isDirectory: true), fm: fm)
                case .packages:
                    try copyIfExists(paths.devToolsRoot.appendingPathComponent("packages", isDirectory: true),
                                     to: dest.appendingPathComponent("packages", isDirectory: true), fm: fm)
                }
            }

            let stats = try directoryStats(at: stage)
            let manifest = BackupManifest(createdAt: now,
                                          appVersion: appVersion,
                                          categories: BackupCategory.allCases.filter { categories.contains($0) },
                                          fileCount: stats.files,
                                          totalBytes: stats.bytes)
            let manifestData: Data
            do {
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                manifestData = try encoder.encode(manifest)
            } catch {
                throw BackupError.io(error.localizedDescription)
            }
            try manifestData.write(to: stage.appendingPathComponent(BackupLibrary.manifestFileName), options: .atomic)
            return PreparedSnapshot(stageURL: stage, manifest: manifest)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    private static func copyAppSettings(paths: BackupPaths, to dest: URL, fm: FileManager) throws {
        let files = ["com.skyc8266.deepsleep.plist", "com.skyc8266.deepsleep.audio.v1.plist"]
        for name in files {
            let src = paths.preferencesDirectory.appendingPathComponent(name)
            guard fm.fileExists(atPath: src.path) else { continue }
            try? fm.removeItem(at: dest.appendingPathComponent(name))
            try fm.copyItem(at: src, to: dest.appendingPathComponent(name))
        }
        // 开机自启 / 每周重启这些 LaunchAgent 也是应用设置的一部分。
        let launchDirectory = paths.home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let agents = ((try? fm.contentsOfDirectory(at: launchDirectory,
                                                   includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix(backupLaunchAgentPrefix)
                && $0.pathExtension.lowercased() == "plist" }
        guard !agents.isEmpty else { return }
        let agentDest = dest.appendingPathComponent("launchAgents", isDirectory: true)
        try fm.createDirectory(at: agentDest, withIntermediateDirectories: true)
        for agent in agents {
            if (try? agent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
            try fm.copyItem(at: agent, to: agentDest.appendingPathComponent(agent.lastPathComponent))
        }
    }

    private static func copyAppData(paths: BackupPaths, to dest: URL, fm: FileManager) throws {
        let excluded: Set<String> = ["DevTools", "Backups", "certificates.json", ".DS_Store"]
        guard let items = try? fm.contentsOfDirectory(at: paths.supportRoot,
                                                      includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles]) else { return }
        for item in items where !excluded.contains(item.lastPathComponent) {
            try? fm.removeItem(at: dest.appendingPathComponent(item.lastPathComponent))
            try fm.copyItem(at: item, to: dest.appendingPathComponent(item.lastPathComponent))
        }
    }

    private static func copyIfExists(_ src: URL, to dst: URL, fm: FileManager) throws {
        guard fm.fileExists(atPath: src.path) else { return }
        try? fm.removeItem(at: dst)
        try fm.copyItem(at: src, to: dst)
    }

    private static func directoryStats(at root: URL) throws -> (files: Int, bytes: Int64) {
        let fm = FileManager.default
        var files = 0
        var bytes: Int64 = 0
        if let enumerator = fm.enumerator(at: root,
                                          includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                          options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if values?.isRegularFile == true {
                    files += 1
                    bytes += Int64(values?.fileSize ?? 0)
                }
            }
        }
        return (files, bytes)
    }

    // MARK: - 压缩 / 解压

    @discardableResult
    public static func run(_ executable: String, _ arguments: [String]) throws -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw BackupError.zip(error.localizedDescription)
        }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, outData, errText)
    }

    public static func zip(directory: URL, to archive: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: archive)
        let result = try run("/usr/bin/ditto", ["-c", "-k", "--sequesterRsrc", "--norsrc",
                                                directory.path, archive.path])
        guard result.status == 0 else {
            throw BackupError.zip(result.stderr.isEmpty ? "ditto exit \(result.status)" : result.stderr)
        }
    }

    public static func unzip(archive: URL, to directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let result = try run("/usr/bin/ditto", ["-x", "-k", archive.path, directory.path])
        guard result.status == 0 else {
            throw BackupError.zip(result.stderr.isEmpty ? "ditto exit \(result.status)" : result.stderr)
        }
    }

    // MARK: - 读取 / 校验

    public static func readManifest(archive: URL) throws -> BackupManifest {
        let result = try run("/usr/bin/unzip", ["-p", archive.path, BackupLibrary.manifestFileName])
        guard result.status == 0 else {
            throw BackupError.invalidArchive(result.stderr.isEmpty ? L10n.t("压缩包损坏或不包含清单") : result.stderr)
        }
        do {
            return try BackupLibrary.decodeManifest(result.stdout)
        } catch {
            throw BackupError.invalidArchive(error.localizedDescription)
        }
    }

    public static func validate(archive: URL) throws -> BackupManifest {
        let manifest = try readManifest(archive: archive)
        guard manifest.isValid else {
            throw BackupError.invalidArchive(L10n.t("清单格式或版本不支持"))
        }
        return manifest
    }

    // MARK: - 分类内容统计

    public static func categoryFileCount(in extracted: URL, category: BackupCategory) -> Int {
        let dir = extracted.appendingPathComponent("categories", isDirectory: true)
            .appendingPathComponent(category.rawValue, isDirectory: true)
        let fm = FileManager.default
        var count = 0
        if let enumerator = fm.enumerator(at: dir,
                                          includingPropertiesForKeys: [.isRegularFileKey],
                                          options: [.skipsHiddenFiles]) {
            for case let url as URL in enumerator {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    count += 1
                }
            }
        }
        return count
    }
}

// MARK: - 恢复

public enum BackupRestore {

    /// 把已解压的备份内容写回应用目录。
    /// - Parameters:
    ///   - certificateImport: 证书分类的导入器，返回导入的证书数量。
    ///   - preferencesApplier: 偏好设置 plist 的应用器；nil 时直接把 plist 复制到 Preferences。
    public static func apply(extracted: URL,
                             manifest: BackupManifest,
                             paths: BackupPaths,
                             certificateImport: ((Data) throws -> Int)? = nil,
                             preferencesApplier: ((URL) throws -> Void)? = nil) throws -> BackupRestoreSummary {
        guard manifest.isValid else {
            throw BackupError.invalidArchive(L10n.t("清单格式或版本不支持"))
        }
        let fm = FileManager.default
        let categoriesRoot = extracted.appendingPathComponent("categories", isDirectory: true)
        var summary = BackupRestoreSummary()

        for category in manifest.categories {
            let catDir = categoriesRoot.appendingPathComponent(category.rawValue, isDirectory: true)
            guard fm.fileExists(atPath: catDir.path) else { continue }
            let files = BackupArchive.categoryFileCount(in: extracted, category: category)
            switch category {
            case .appSettings:
                let allowed: Set<String> = ["com.skyc8266.deepsleep.plist", "com.skyc8266.deepsleep.audio.v1.plist"]
                let items = (try? fm.contentsOfDirectory(at: catDir, includingPropertiesForKeys: nil)) ?? []
                for item in items where allowed.contains(item.lastPathComponent) {
                    if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                        continue
                    }
                    if let preferencesApplier {
                        try preferencesApplier(item)
                    } else {
                        try replaceItem(from: item,
                                        to: paths.preferencesDirectory.appendingPathComponent(item.lastPathComponent),
                                        fm: fm)
                    }
                    summary.fileCount += 1
                }
                let agentsDir = catDir.appendingPathComponent("launchAgents", isDirectory: true)
                let agents = ((try? fm.contentsOfDirectory(at: agentsDir,
                                                           includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.lastPathComponent.hasPrefix(backupLaunchAgentPrefix)
                        && $0.pathExtension.lowercased() == "plist" }
                let launchDirectory = paths.home.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
                for agent in agents {
                    if (try? agent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true { continue }
                    try replaceItem(from: agent,
                                    to: launchDirectory.appendingPathComponent(agent.lastPathComponent),
                                    fm: fm)
                    summary.fileCount += 1
                }
                if !agents.isEmpty {
                    summary.notes.append(L10n.t("LaunchAgent 已恢复，重新登录或重启后生效"))
                }
                summary.categories.append(category)
                summary.requiresRestart = true
                summary.notes.append(L10n.t("应用设置需要重新启动 Deep Sleep 后完全生效"))

            case .appData:
                let excluded: Set<String> = ["DevTools", "Backups", "certificates.json", ".DS_Store"]
                let items = (try? fm.contentsOfDirectory(at: catDir, includingPropertiesForKeys: nil)) ?? []
                for item in items where !excluded.contains(item.lastPathComponent) {
                    if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                        continue
                    }
                    try replaceItem(from: item,
                                    to: paths.supportRoot.appendingPathComponent(item.lastPathComponent),
                                    fm: fm)
                    summary.fileCount += 1
                }
                summary.categories.append(category)
                summary.requiresRestart = true

            case .certificates:
                let file = catDir.appendingPathComponent("certificates-backup.json")
                guard fm.fileExists(atPath: file.path) else {
                    throw BackupError.invalidArchive(L10n.t("备份里没有证书数据"))
                }
                guard let certificateImport else { throw BackupError.missingCertificateImporter }
                let data = try Data(contentsOf: file)
                let imported = try certificateImport(data)
                summary.fileCount += imported
                summary.categories.append(category)
                summary.notes.append(L10n.t("证书已合并导入钥匙串；原系统信任需要在证书中心重新确认"))

            case .devToolsConfig:
                let file = catDir.appendingPathComponent("devtools.json")
                if fm.fileExists(atPath: file.path) {
                    try replaceItem(from: file, to: paths.devToolsRoot.appendingPathComponent("devtools.json"), fm: fm)
                }
                let config = catDir.appendingPathComponent("config", isDirectory: true)
                if fm.fileExists(atPath: config.path) {
                    try replaceItem(from: config, to: paths.devToolsRoot.appendingPathComponent("config", isDirectory: true), fm: fm)
                }
                summary.fileCount += files
                summary.categories.append(category)

            case .websites:
                let source = catDir.appendingPathComponent("sites", isDirectory: true)
                if fm.fileExists(atPath: source.path) {
                    try replaceItem(from: source, to: paths.devToolsRoot.appendingPathComponent("sites", isDirectory: true), fm: fm)
                }
                summary.fileCount += files
                summary.categories.append(category)

            case .databases:
                let source = catDir.appendingPathComponent("data", isDirectory: true)
                if fm.fileExists(atPath: source.path) {
                    try replaceItem(from: source, to: paths.devToolsRoot.appendingPathComponent("data", isDirectory: true), fm: fm)
                }
                summary.fileCount += files
                summary.categories.append(category)

            case .packages:
                let source = catDir.appendingPathComponent("packages", isDirectory: true)
                if fm.fileExists(atPath: source.path) {
                    try replaceItem(from: source, to: paths.devToolsRoot.appendingPathComponent("packages", isDirectory: true), fm: fm)
                }
                summary.fileCount += files
                summary.categories.append(category)
            }
        }
        return summary
    }

    /// 先复制到目标同目录的临时项再替换，避免复制一半留下坏目录。
    private static func replaceItem(from source: URL, to dest: URL, fm: FileManager) throws {
        let parent = dest.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".deepsleep-restore-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: source, to: staging)
            let destValues = try? dest.resourceValues(forKeys: [.isSymbolicLinkKey])
            if destValues?.isSymbolicLink == true {
                try fm.removeItem(at: dest)
            }
            if fm.fileExists(atPath: dest.path) {
                _ = try fm.replaceItemAt(dest, withItemAt: staging)
            } else {
                try fm.moveItem(at: staging, to: dest)
            }
        } catch {
            try? fm.removeItem(at: staging)
            throw BackupError.restoreFailed(error.localizedDescription)
        }
    }
}
