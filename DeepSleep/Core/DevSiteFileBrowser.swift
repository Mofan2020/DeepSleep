//
//  DevSiteFileBrowser.swift
//  Deep Sleep
//
//  站点目录文件浏览与管理：列目录、读写文本文件、新建、重命名、删除、导入。
//  所有路径都限制在站点根目录内，拒绝 `..`、绝对路径与指向外部的符号链接。
//

import Foundation

public struct DevFileEntry: Identifiable, Hashable, Sendable {
    /// 相对站点根目录的路径（用 `/` 分隔）。
    public var id: String { relativePath }
    public var relativePath: String
    public var name: String
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var sizeBytes: Int64?
    public var modifiedAt: Date?

    public init(relativePath: String, name: String, isDirectory: Bool,
                isSymlink: Bool = false, sizeBytes: Int64? = nil, modifiedAt: Date? = nil) {
        self.relativePath = relativePath
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.sizeBytes = sizeBytes
        self.modifiedAt = modifiedAt
    }
}

public enum DevSiteFileError: LocalizedError, Equatable {
    case invalidPath
    case outsideRoot
    case notFound(String)
    case alreadyExists(String)
    case notDirectory(String)
    case isDirectory(String)
    case tooLarge(String, Int)
    case binaryFile(String)

    public var errorDescription: String? {
        switch self {
        case .invalidPath:
            return L10n.t("路径不合法")
        case .outsideRoot:
            return L10n.t("不能访问站点目录以外的路径")
        case .notFound(let path):
            return L10n.f("找不到文件或文件夹：{0}", path)
        case .alreadyExists(let path):
            return L10n.f("已经存在同名文件或文件夹：{0}", path)
        case .notDirectory(let path):
            return L10n.f("不是文件夹：{0}", path)
        case .isDirectory(let path):
            return L10n.f("目标是文件夹，不能这样操作：{0}", path)
        case .tooLarge(let path, let limit):
            return L10n.f("文件太大，无法在界面里编辑（上限 {1} 字节）：{0}", path, limit)
        case .binaryFile(let path):
            return L10n.f("这是二进制文件，无法按文本编辑：{0}", path)
        }
    }
}

public final class DevSiteFileBrowser {

    public let rootURL: URL
    private let manager: FileManager
    /// 文本编辑的大小上限（字节）。
    public let textLimit: Int

    public init(rootURL: URL, textLimit: Int = 2_000_000, manager: FileManager = .default) {
        self.rootURL = rootURL.standardizedFileURL
        self.textLimit = textLimit
        self.manager = manager
    }

    // MARK: - 路径

    /// 把相对路径解析成站点目录内的绝对 URL；任何越界都抛错。
    public func resolve(_ relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if relativePath.hasPrefix("/") || trimmed.split(separator: "/").contains("..") {
            throw DevSiteFileError.invalidPath
        }
        let candidate = trimmed.isEmpty
            ? rootURL
            : rootURL.appendingPathComponent(trimmed).standardizedFileURL
        guard isContained(candidate) else { throw DevSiteFileError.outsideRoot }
        // 已经存在的路径不能通过符号链接逃出站点目录。
        if manager.fileExists(atPath: candidate.path) {
            let resolved = candidate.resolvingSymlinksInPath().standardizedFileURL
            guard isContained(resolved) else { throw DevSiteFileError.outsideRoot }
        }
        return candidate
    }

    private func isContained(_ url: URL) -> Bool {
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        let path = url.path
        return path == rootURL.path || path.hasPrefix(rootPath)
    }

    private func relativeString(for url: URL) -> String {
        let rootPath = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"
        guard url.path.hasPrefix(rootPath) else { return "" }
        return String(url.path.dropFirst(rootPath.count))
    }

    // MARK: - 列目录

    public func list(_ relativePath: String = "") throws -> [DevFileEntry] {
        let dirURL = try resolve(relativePath)
        var isDir: ObjCBool = false
        guard manager.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
            throw DevSiteFileError.notFound(relativePath)
        }
        guard isDir.boolValue else { throw DevSiteFileError.notDirectory(relativePath) }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let items = try manager.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: keys, options: [])
        var entries: [DevFileEntry] = []
        for item in items {
            // 指向站点目录外的符号链接不列出来，避免界面给出一条点进去必错的入口。
            if (try? item.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                let resolved = item.resolvingSymlinksInPath().standardizedFileURL
                if !isContained(resolved) { continue }
            }
            let values = try? item.resourceValues(forKeys: Set(keys))
            let isDirectory = values?.isDirectory ?? false
            entries.append(DevFileEntry(relativePath: relativeString(for: item.standardizedFileURL),
                                        name: item.lastPathComponent,
                                        isDirectory: isDirectory,
                                        isSymlink: values?.isSymbolicLink ?? false,
                                        sizeBytes: isDirectory ? nil : Int64(values?.fileSize ?? 0),
                                        modifiedAt: values?.contentModificationDate))
        }
        return entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory && !rhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    // MARK: - 读取与写入

    public func readText(_ relativePath: String) throws -> String {
        let url = try resolve(relativePath)
        guard manager.fileExists(atPath: url.path) else { throw DevSiteFileError.notFound(relativePath) }
        let attrs = try manager.attributesOfItem(atPath: url.path)
        if (attrs[.type] as? FileAttributeType) == .typeDirectory {
            throw DevSiteFileError.isDirectory(relativePath)
        }
        let size = (attrs[.size] as? NSNumber)?.intValue ?? 0
        if size > textLimit {
            throw DevSiteFileError.tooLarge(relativePath, textLimit)
        }
        let data = try Data(contentsOf: url)
        if data.prefix(8192).contains(0) {
            throw DevSiteFileError.binaryFile(relativePath)
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        throw DevSiteFileError.binaryFile(relativePath)
    }

    public func writeText(_ relativePath: String, content: String) throws {
        let url = try resolve(relativePath)
        guard manager.fileExists(atPath: url.path) else { throw DevSiteFileError.notFound(relativePath) }
        let attrs = try manager.attributesOfItem(atPath: url.path)
        if (attrs[.type] as? FileAttributeType) == .typeDirectory {
            throw DevSiteFileError.isDirectory(relativePath)
        }
        try Data(content.utf8).write(to: url, options: .atomic)
    }

    // MARK: - 新建、重命名、删除

    @discardableResult
    public func createDirectory(_ relativePath: String) throws -> String {
        let url = try resolve(relativePath)
        guard !relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else {
            throw DevSiteFileError.invalidPath
        }
        guard !manager.fileExists(atPath: url.path) else {
            throw DevSiteFileError.alreadyExists(relativePath)
        }
        try manager.createDirectory(at: url, withIntermediateDirectories: false)
        return relativePath
    }

    @discardableResult
    public func createFile(_ relativePath: String, content: String = "") throws -> String {
        let url = try resolve(relativePath)
        guard !relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else {
            throw DevSiteFileError.invalidPath
        }
        guard !manager.fileExists(atPath: url.path) else {
            throw DevSiteFileError.alreadyExists(relativePath)
        }
        let parent = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        guard manager.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
            throw DevSiteFileError.notDirectory(parent.path)
        }
        try Data(content.utf8).write(to: url, options: [.withoutOverwriting])
        return relativePath
    }

    @discardableResult
    public func rename(_ relativePath: String, to newRelativePath: String) throws -> String {
        let oldURL = try resolve(relativePath)
        let newURL = try resolve(newRelativePath)
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { throw DevSiteFileError.invalidPath }
        guard manager.fileExists(atPath: oldURL.path) else {
            throw DevSiteFileError.notFound(relativePath)
        }
        // 大小写不敏感的文件系统上，仅改大小写的重命名不应被当成「已存在」。
        let sameFile = oldURL.path.lowercased() == newURL.path.lowercased()
        if !sameFile, manager.fileExists(atPath: newURL.path) {
            throw DevSiteFileError.alreadyExists(newRelativePath)
        }
        try manager.moveItem(at: oldURL, to: newURL)
        return newRelativePath
    }

    /// 删除文件或文件夹：交给系统废纸篓（可恢复）。没有废纸篓的环境退回直接删除。
    public func delete(_ relativePath: String) throws {
        let url = try resolve(relativePath)
        let clean = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !clean.isEmpty else { throw DevSiteFileError.invalidPath }
        guard manager.fileExists(atPath: url.path) else {
            throw DevSiteFileError.notFound(relativePath)
        }
        do {
            try manager.trashItem(at: url, resultingItemURL: nil)
        } catch {
            try manager.removeItem(at: url)
        }
    }

    // MARK: - 导入

    /// 把外部文件复制进站点目录里的某个文件夹，返回新文件的相对路径。
    @discardableResult
    public func importFile(from sourceURL: URL, intoDirectory relativeDirectory: String) throws -> String {
        let dirURL = try resolve(relativeDirectory)
        var isDir: ObjCBool = false
        guard manager.fileExists(atPath: dirURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw DevSiteFileError.notDirectory(relativeDirectory)
        }
        let name = sourceURL.lastPathComponent
        guard !name.isEmpty, name != "/" else { throw DevSiteFileError.invalidPath }
        let destination = dirURL.appendingPathComponent(name).standardizedFileURL
        guard isContained(destination) else { throw DevSiteFileError.outsideRoot }
        guard !manager.fileExists(atPath: destination.path) else {
            throw DevSiteFileError.alreadyExists(relativeDirectory.isEmpty ? name : relativeDirectory + "/" + name)
        }
        try manager.copyItem(at: sourceURL, to: destination)
        return relativeString(for: destination)
    }
}
