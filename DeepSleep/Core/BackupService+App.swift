//
//  BackupService+App.swift
//  Deep Sleep
//
//  把备份中心接到应用里的开发者工具服务与证书中心。
//

import Foundation

/// 应用内共享的备份服务实例。
@MainActor
public enum BackupCenter {
    public static let shared = BackupService(
        paths: .default(),
        pauseDatabases: { await BackupAppHooks.pauseDatabases() },
        resumeDatabases: { ids in await BackupAppHooks.resumeDatabases(ids) },
        stopDevToolsForRestore: { await DevToolsService.shared.stopAllForExit() },
        certificateExporter: { try CertificateService.shared.exportBackup() },
        certificateImporter: { try CertificateService.shared.importBackup(data: $0) },
        preferencesApplier: { try BackupAppHooks.applyPreferences($0) }
    )
}

@MainActor
enum BackupAppHooks {

    static func pauseDatabases() async -> [UUID] {
        let service = DevToolsService.shared
        let kinds: Set<DevToolKind> = [.postgres, .mysql, .redis]
        let running = service.installations.filter { installation in
            kinds.contains(installation.kind) && service.state(for: installation.id).status == .running
        }
        var paused: [UUID] = []
        for installation in running {
            await service.stop(installation.id)
            paused.append(installation.id)
        }
        return paused
    }

    static func resumeDatabases(_ ids: [UUID]) async {
        let service = DevToolsService.shared
        for id in ids {
            await service.start(id)
        }
    }

    static func applyPreferences(_ fileURL: URL) throws {
        let data = try Data(contentsOf: fileURL)
        guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else {
            throw BackupError.restoreFailed(L10n.t("偏好设置文件格式不正确"))
        }
        let name = fileURL.lastPathComponent
        if name == "com.skyc8266.deepsleep.plist" {
            let domain = "com.skyc8266.deepsleep"
            UserDefaults.standard.setPersistentDomain(plist, forName: domain)
            UserDefaults.standard.synchronize()
        } else if name == "com.skyc8266.deepsleep.audio.v1.plist" {
            let suite = "com.skyc8266.deepsleep.audio.v1"
            if let defaults = UserDefaults(suiteName: suite) {
                defaults.setPersistentDomain(plist, forName: suite)
                defaults.synchronize()
            }
        }
    }
}
