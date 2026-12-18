//
//  DevToolsPersistence.swift
//  Deep Sleep
//
//  开发者工具存档的读写：`devtools.json`。
//  写入走临时文件 + 原子替换；解析失败时先把损坏文件另存一份再返回空存档，
//  不让一次损坏把用户所有安装记录直接抹掉。
//

import Foundation

public protocol DevToolsArchiveStoring: AnyObject {
    func load() -> DevToolsArchive
    func save(_ archive: DevToolsArchive) throws
}

public final class DevToolsPersistence: DevToolsArchiveStoring {

    public let fileURL: URL
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent("devtools.json")
    }

    public func load() -> DevToolsArchive {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else {
            return DevToolsArchive()
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var archive = try decoder.decode(DevToolsArchive.self, from: data)
            if archive.version > DevToolsArchive.currentVersion {
                archive.version = DevToolsArchive.currentVersion
            }
            return archive
        } catch {
            // 存档损坏：先复制一份带时间戳的备份，后面返回空存档，不清掉原文件。
            let stamp = ISO8601DateFormatter().string(from: Date())
                .replacingOccurrences(of: ":", with: "-")
            let backup = directory.appendingPathComponent("devtools-corrupt-\(stamp).json")
            try? manager.copyItem(at: fileURL, to: backup)
            return DevToolsArchive()
        }
    }

    public func save(_ archive: DevToolsArchive) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(archive)
        let temp = directory.appendingPathComponent("devtools.json.tmp-\(UUID().uuidString)")
        do {
            try data.write(to: temp, options: .atomic)
            if manager.fileExists(atPath: fileURL.path) {
                _ = try manager.replaceItemAt(fileURL, withItemAt: temp)
            } else {
                try manager.moveItem(at: temp, to: fileURL)
            }
            // 存档里的配置可能含 token / 密码，权限收紧到仅当前用户可读写。
            try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            try? manager.removeItem(at: temp)
            throw DevToolsError.storageFailed(error.localizedDescription)
        }
    }
}

/// 测试用内存存档。
public final class DevToolsMemoryStore: DevToolsArchiveStoring {

    public var archive: DevToolsArchive
    public private(set) var saveCount = 0
    public var failNextSave = false

    public init(archive: DevToolsArchive = DevToolsArchive()) {
        self.archive = archive
    }

    public func load() -> DevToolsArchive { archive }

    public func save(_ archive: DevToolsArchive) throws {
        if failNextSave {
            failNextSave = false
            throw DevToolsError.storageFailed("测试注入的写入失败")
        }
        self.archive = archive
        saveCount += 1
    }
}
