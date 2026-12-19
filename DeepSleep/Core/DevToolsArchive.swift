//
//  DevToolsArchive.swift
//  Deep Sleep
//
//  安装包解压：
//  - tar.* 走 /usr/bin/tar，zip 走 /usr/bin/ditto（保留权限与符号链接）；
//  - 可选去掉唯一顶层目录；
//  - 解压后顶层只剩单个可执行文件时自动收进 bin/（caddy、mailpit、cloudflared 这类）；
//  - 给 bin/ 下的文件补上可执行位。
//  所有子进程只走参数数组，不经 shell。
//

import Foundation

public enum DevToolsArchiveExtractor {

    /// 解压 `archiveURL` 到 `destination`（目录必须已存在或由本函数创建）。
    public static func extract(archiveURL: URL,
                               format: DevArchiveFormat,
                               into destination: URL,
                               stripRoot: Bool = true,
                               normalizeExecutables: Bool = true) async throws {
        if Task.isCancelled { throw DevToolsError.cancelled }
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)

        func fail(_ message: String) -> DevToolsError {
            .archiveFailed(message.isEmpty ? L10n.t("解压工具返回错误") : message)
        }

        switch format {
        case .tarGz, .tarXz, .tarBz2:
            let result = await ExternalCommand.run("/usr/bin/tar",
                                                   ["-xf", archiveURL.path, "-C", destination.path],
                                                   timeout: 300,
                                                   captureOutput: true)
            if result.cancelled { throw DevToolsError.cancelled }
            guard !result.timedOut else { throw fail(L10n.t("解压超时")) }
            guard result.status == 0 else {
                throw fail(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        case .zip:
            let result = await ExternalCommand.run("/usr/bin/ditto",
                                                   ["-x", "-k", archiveURL.path, destination.path],
                                                   timeout: 300,
                                                   captureOutput: true)
            if result.cancelled { throw DevToolsError.cancelled }
            guard !result.timedOut else { throw fail(L10n.t("解压超时")) }
            guard result.status == 0 else {
                throw fail(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        case .raw:
            if Task.isCancelled { throw DevToolsError.cancelled }
            let target = destination.appendingPathComponent(archiveURL.lastPathComponent)
            try manager.copyItem(at: archiveURL, to: target)
        }
        if Task.isCancelled { throw DevToolsError.cancelled }

        if stripRoot {
            try stripSingleRootDirectory(in: destination)
        }
        if Task.isCancelled { throw DevToolsError.cancelled }
        if normalizeExecutables {
            try normalizeLayout(in: destination, stripRoot: stripRoot)
            try markBinariesExecutable(in: destination)
        }
        if Task.isCancelled { throw DevToolsError.cancelled }
    }

    // MARK: - 顶层目录

    private static func isDirectory(_ url: URL) -> Bool {
        var flag: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &flag)
        return flag.boolValue
    }

    private static func stripSingleRootDirectory(in destination: URL) throws {
        let manager = FileManager.default
        let entries = try manager.contentsOfDirectory(at: destination,
                                                      includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [])
        guard entries.count == 1, let only = entries.first, isDirectory(only) else { return }
        // 唯一的顶层目录本身就叫 bin（而不是包名目录）时不能剥，否则 bin 这层会丢。
        if only.lastPathComponent == "bin" { return }

        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".strip-\(UUID().uuidString)", isDirectory: true)
        try manager.moveItem(at: only, to: temp)
        try manager.removeItem(at: destination)
        try manager.moveItem(at: temp, to: destination)
    }

    // MARK: - 单文件收进 bin/

    private static func normalizeLayout(in destination: URL, stripRoot: Bool) throws {
        let manager = FileManager.default
        let entries = try manager.contentsOfDirectory(at: destination,
                                                      includingPropertiesForKeys: [.isDirectoryKey],
                                                      options: [])
        let bin = destination.appendingPathComponent("bin", isDirectory: true)
        if isDirectory(bin) { return }

        // 顶层没有 bin/ 时，把根目录下的可执行文件（如 caddy、mailpit、frpc、php）收进 bin/。
        var executables: [URL] = []
        var others: [URL] = []
        for entry in entries {
            if isDirectory(entry) {
                others.append(entry)
                continue
            }
            let attrs = try? manager.attributesOfItem(atPath: entry.path)
            let mode = (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
            if mode & 0o111 != 0 && !entry.lastPathComponent.lowercased().hasSuffix(".dylib") {
                executables.append(entry)
            } else {
                others.append(entry)
            }
        }
        if executables.isEmpty, entries.count == 1, let only = entries.first, !isDirectory(only) {
            executables = [only]
        }
        guard !executables.isEmpty else { return }
        // .dylib / .so 之类的库留在根目录。
        if others.contains(where: { !isDirectory($0) && $0.pathExtension.lowercased() == "dylib" }) {
            // 有依赖库时不挪，避免破坏 rpath。
            return
        }
        try manager.createDirectory(at: bin, withIntermediateDirectories: true)
        for file in executables {
            let target = bin.appendingPathComponent(file.lastPathComponent)
            if manager.fileExists(atPath: target.path) { try? manager.removeItem(at: target) }
            try manager.moveItem(at: file, to: target)
            try? manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
        }
    }

    private static func markBinariesExecutable(in destination: URL) throws {
        let manager = FileManager.default
        let bin = destination.appendingPathComponent("bin", isDirectory: true)
        guard isDirectory(bin) else { return }
        let enumerator = manager.enumerator(at: bin, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        while let url = enumerator?.nextObject() as? URL {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            if let attrs = try? manager.attributesOfItem(atPath: url.path),
               let permissions = attrs[.posixPermissions] as? NSNumber {
                let updated = permissions.uint16Value | 0o111
                if updated != permissions.uint16Value {
                    try? manager.setAttributes([.posixPermissions: updated], ofItemAtPath: url.path)
                }
            }
        }
    }
}
