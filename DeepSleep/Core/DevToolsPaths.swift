//
//  DevToolsPaths.swift
//  Deep Sleep
//
//  开发者工具的目录布局。全部落在
//  `~/Library/Application Support/DeepSleep/DevTools/` 下，
//  测试可用环境变量 `DEEPSLEEP_DEVTOOLS_DIR` 指到临时目录。
//

import Foundation

public struct DevToolsPaths: Sendable {

    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    public static func `default`() -> DevToolsPaths {
        if let override = ProcessInfo.processInfo.environment["DEEPSLEEP_DEVTOOLS_DIR"],
           !override.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return DevToolsPaths(root: URL(fileURLWithPath: override, isDirectory: true))
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        return DevToolsPaths(root: base
            .appendingPathComponent("DeepSleep", isDirectory: true)
            .appendingPathComponent("DevTools", isDirectory: true))
    }

    public var packagesDirectory: URL { root.appendingPathComponent("packages", isDirectory: true) }
    public var downloadsDirectory: URL { root.appendingPathComponent("downloads", isDirectory: true) }
    public var buildDirectory: URL { root.appendingPathComponent("build", isDirectory: true) }
    public var dataDirectory: URL { root.appendingPathComponent("data", isDirectory: true) }
    public var configDirectory: URL { root.appendingPathComponent("config", isDirectory: true) }
    public var logsDirectory: URL { root.appendingPathComponent("logs", isDirectory: true) }
    public var runtimeDirectory: URL { root.appendingPathComponent("runtime", isDirectory: true) }
    public var sitesDirectory: URL { root.appendingPathComponent("sites", isDirectory: true) }
    public var binDirectory: URL { root.appendingPathComponent("bin", isDirectory: true) }

    public func packageDirectory(kind: DevToolKind, version: String) -> URL {
        packagesDirectory
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent(DevToolPathSanitizer.safeComponent(version), isDirectory: true)
    }

    public func installationDirectory(for installation: DevInstallation) -> URL {
        root.appendingPathComponent(installation.relativePath, isDirectory: true)
    }

    public func configDirectory(kind: DevToolKind, version: String) -> URL {
        configDirectory
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent(DevToolPathSanitizer.safeComponent(version), isDirectory: true)
    }

    public func dataDirectory(kind: DevToolKind, version: String) -> URL {
        dataDirectory
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent(DevToolPathSanitizer.safeComponent(version), isDirectory: true)
    }

    public func logsDirectory(kind: DevToolKind, version: String) -> URL {
        logsDirectory
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent(DevToolPathSanitizer.safeComponent(version), isDirectory: true)
    }

    public func runtimeDirectory(kind: DevToolKind, version: String) -> URL {
        runtimeDirectory
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent(DevToolPathSanitizer.safeComponent(version), isDirectory: true)
    }

    public func ensureDirectories() throws {
        let manager = FileManager.default
        for directory in [root, packagesDirectory, downloadsDirectory, buildDirectory,
                          dataDirectory, configDirectory, logsDirectory, runtimeDirectory,
                          sitesDirectory, binDirectory] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
