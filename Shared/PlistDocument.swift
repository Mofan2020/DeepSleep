//
//  PlistDocument.swift
//  Shared
//
//  plist 文件的读取、树形建模、编辑与写回。
//
//  用 `PropertyListSerialization` 而不是 `plutil`：
//    - 它是系统的正式 API，格式（xml / binary）由它自己识别与保持；
//    - 不 spawn 进程，也就不用解析命令输出 —— 命令输出会随系统语言变。
//
//  写回的安全边界（这一层的动作会改用户/系统的文件，必须守住）：
//    1. **只写用户明确选中的那个文件**，路径从入口一路带下来，不做二次猜测；
//    2. 写之前先备份到 `<路径>.deepsleep.bak`；
//    3. 写用「同目录临时文件 + rename」原子替换；
//    4. 写完回读校验，读回来的内容必须和写进去的一致；
//    5. **校验失败就把原文件换回去**，不留半截文件。
//
//  修改 .app 里的 Info.plist 有一个副作用必须说清楚：会破坏代码签名。
//  macOS 会因为签名不匹配而拒绝启动这个 app。这不是能靠本工具绕过的，
//  所以界面上必须警告，并且默认只读 —— 要写要用户自己确认。
//

import Foundation

// MARK: - 文档类型

/// 这份 plist 是什么。
public enum PlistKind: String, Sendable, Equatable {
    /// .app 束里的 Info.plist。
    case appInfo
    /// launchd 作业描述文件。
    case launchd
    /// 其它 plist（不认识就按普通 plist 处理）。
    case generic

    public var displayName: String {
        switch self {
        case .appInfo: return L10n.t("应用 Info.plist")
        case .launchd: return L10n.t("launchd 作业")
        case .generic: return L10n.t("属性列表")
        }
    }

    /// 英文名。
    public var englishName: String {
        switch self {
        case .appInfo: return "App Info.plist"
        case .launchd: return "launchd Job"
        case .generic: return "Property List"
        }
    }

    /// 对应的键解释分类。
    public var explanationCategory: PlistKeyExplanation.Category? {
        switch self {
        case .appInfo: return .appBundle
        case .launchd: return .launchd
        case .generic: return nil
        }
    }
}

// MARK: - 节点

/// plist 树上的一个节点。
///
/// 值本身是 `Any`（plist 的值可以是字符串、数字、数组、字典…），
/// 但**只有叶子节点会被编辑** —— 数组与字典的结构改动太容易出错，
/// 而键级的增删改已经覆盖了绝大多数实际需求。
///
/// 刻意**不**实现 `Equatable` / `Sendable`：节点里的 `value` 是 `Any`，
/// 编译器无法给它合成这两个一致性。硬凑一个 `==` 只会写出「比较两边
/// 打印出来的文本」这种脆弱实现 —— plist 的值里就有 `Data`，
/// 拿它跟另一个 `Data` 比文本永远不等。
/// 需要比较节点时用 `path`（路径唯一）。
public struct PlistNode: Identifiable {

    /// 键名。根节点为 nil。
    public let key: String?
    /// 路径（形如 `CFBundleURLTypes.0.CFBundleURLSchemes`）。
    /// 数组索引用数字表示。
    public let path: String
    /// 值。
    public let value: Any
    /// 子节点。
    public let children: [PlistNode]
    /// 这个值是不是叶子（可以直接编辑）。
    public let isLeaf: Bool

    public var id: String { path }

    /// 界面上的标题。根节点用文件名。
    public func title(fileName: String) -> String {
        key ?? fileName
    }

    /// 构造一棵树。
    public static func tree(from plist: Any) -> PlistNode {
        build(key: nil, path: "", value: plist)
    }

    private static func build(key: String?, path: String, value: Any) -> PlistNode {
        if let dict = value as? [String: Any] {
            let children = dict.keys.sorted().map { childKey in
                build(key: childKey,
                      path: path.isEmpty ? childKey : "\(path).\(childKey)",
                      value: dict[childKey]!)
            }
            return PlistNode(key: key, path: path, value: value, children: children, isLeaf: false)
        }
        if let array = value as? [Any] {
            let children = array.enumerated().map { index, element in
                build(key: "\(index)",
                      path: path.isEmpty ? "\(index)" : "\(path).\(index)",
                      value: element)
            }
            return PlistNode(key: key, path: path, value: value, children: children, isLeaf: false)
        }
        return PlistNode(key: key, path: path, value: value, children: [], isLeaf: true)
    }
}

// MARK: - 文档

/// 一份打开的 plist。
public struct PlistDocument: Sendable {

    /// 文件路径。
    public let url: URL
    /// 这份 plist 是什么类型。
    public let kind: PlistKind
    /// 顶层字典的内容（plist 顶层总是字典；不是字典的按空处理）。
    public let root: [String: Any]
    /// 读到的原始数据。写回时用来判断格式（xml 还是 binary）。
    public let rawData: Data
    /// 读到的原始格式。
    public let format: PropertyListSerialization.PropertyListFormat

    public var fileName: String { url.lastPathComponent }
    public var directory: String { url.deletingLastPathComponent().path }

    /// 树。
    public var tree: PlistNode { PlistNode.tree(from: root) }

    /// 这个文件能不能安全地改。
    ///
    /// 改 .app 里的 Info.plist 会破坏签名 —— 系统会拒绝启动那个 app。
    /// 这不是能绕过的，所以默认**只读**，要写必须用户明确确认。
    public var requiresSignatureWarning: Bool {
        kind == .appInfo
    }

    /// 文件属主是不是 root（只有 root 能改）。
    public var isOwnedByRoot: Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let owner = attrs[.ownerAccountID] as? NSNumber else { return false }
        return owner.int32Value == 0
    }
}

// MARK: - 服务

/// plist 的读写服务。纯 Foundation + POSIX，不 import SwiftUI。
public enum PlistService {

    /// 备份文件后缀。
    public static let backupSuffix = ".deepsleep.bak"

    // MARK: - 读

    /// 读一个 plist 文件。
    ///
    /// 读不到、不是 plist、顶层不是字典，都抛错 —— 「打开了一个不该打开的
    /// 文件」要如实说出来，不能给一个空界面。
    public static func read(at url: URL) throws -> PlistDocument {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            throw PlistError.notFound(url.path)
        }

        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PlistError.readFailed("\(url.path)：\(error.localizedDescription)")
        }

        return try parse(data, at: url)
    }

    /// 从**已有的字节**解析一份 plist。
    ///
    /// 为什么单独开一个入口：特权 plist（`/Library/LaunchDaemons` 下
    /// `-rw------- root`）应用读不到，是助手代读回来的一串 base64。
    /// 那条路上没有「应用自己 Data(contentsOf:)」这一步，但解析规则
    /// 必须完全一样 —— 所以两边都收敛到这个函数。
    public static func read(at url: URL, data: Data) throws -> PlistDocument {
        try parse(data, at: url)
    }

    private static func parse(_ data: Data, at url: URL) throws -> PlistDocument {
        var format = PropertyListSerialization.PropertyListFormat.xml
        var plist: Any
        do {
            plist = try PropertyListSerialization.propertyList(from: data,
                                                              options: [],
                                                              format: &format)
        } catch {
            throw PlistError.readFailed("\(url.path)：不是有效的 plist（\(error.localizedDescription)）")
        }

        guard let dictionary = plist as? [String: Any] else {
            throw PlistError.readFailed("\(url.path)：plist 顶层不是字典")
        }

        return PlistDocument(url: url,
                             kind: kind(for: url),
                             root: dictionary,
                             rawData: data,
                             format: format)
    }

    /// 判断一个路径是什么类型的 plist。
    ///
    /// 判据是**路径形状**，不是读文件内容：
    ///   - 路径里含 `/Contents/Info.plist` → .app 的 Info.plist；
    ///   - 文件名以 `.plist` 结尾且目录名是 LaunchDaemons / LaunchAgents
    ///     → launchd 作业；
    ///   - 其它 → 普通 plist。
    ///
    /// 为什么 launchd 只按目录名判断：launchd 的作业文件在
    /// `/Library/LaunchDaemons`、`/Library/LaunchAgents`、
    /// `~/Library/LaunchAgents` 三处，文件名是作业的 Label，
    /// 没有统一前缀，靠路径才能认出来。
    public static func kind(for url: URL) -> PlistKind {
        let path = url.path
        if path.hasSuffix("/Contents/Info.plist") {
            return .appInfo
        }
        let parent = url.deletingLastPathComponent().lastPathComponent
        if parent == "LaunchDaemons" || parent == "LaunchAgents" {
            return .launchd
        }
        return .generic
    }

    // MARK: - 改

    /// 改一个叶子节点的值。返回新的顶层字典。
    ///
    /// 只支持改叶子。数组与字典的结构改动留给界面上的「增删键」，
    /// 那两个操作走单独的路径，不在这里混着做。
    ///
    /// 路径按 `.` 分段：字典用键名，数组用下标（十进制数字）。
    /// 例如 `CFBundleURLTypes.0.CFBundleURLSchemes`。
    public static func settingValue(at path: String,
                                    to newValue: Any,
                                    in root: [String: Any]) throws -> [String: Any] {
        let components = path.split(separator: ".").map(String.init)
        guard !components.isEmpty else {
            throw PlistError.editFailed("路径为空")
        }

        // 从根开始逐段往下走，边走边把「已经走过的部分」重建回去。
        var current: Any = root
        for (index, component) in components.enumerated() {
            let isLast = index == components.count - 1
            let next: Any?

            if let array = current as? [Any], let position = Int(component) {
                guard position >= 0, position < array.count else {
                    throw PlistError.editFailed("数组下标 \(position) 越界")
                }
                next = array[position]
                if isLast {
                    var updated = array
                    updated[position] = newValue
                    return try replacing(containerComponents: Array(components.dropLast()),
                                         with: updated,
                                         in: root)
                }
            } else if let dict = current as? [String: Any] {
                guard let value = dict[component] else {
                    throw PlistError.editFailed("路径「\(path)」不存在")
                }
                next = value
                if isLast {
                    var updated = dict
                    updated[component] = newValue
                    return try replacing(containerComponents: Array(components.dropLast()),
                                         with: updated,
                                         in: root)
                }
            } else {
                throw PlistError.editFailed("路径「\(path)」的第 \(component) 段既不是字典也不是数组")
            }

            current = next!
        }

        throw PlistError.editFailed("路径「\(path)」不是有效的叶子节点")
    }

    /// 把容器塞回它在父字典里的位置。
    ///
    /// `containerComponents` 是「容器」的路径（不含容器自己）。
    /// 空路径表示容器就是根。
    private static func replacing(containerComponents: [String],
                                   with newContainer: Any,
                                   in root: [String: Any]) throws -> [String: Any] {
        // 容器就是根。
        guard let leafKey = containerComponents.last else {
            guard let dict = newContainer as? [String: Any] else {
                throw PlistError.editFailed("顶层必须是字典")
            }
            return dict
        }
        let parent = Array(containerComponents.dropLast())

        // 走到父容器。父容器可能是字典，也可能是数组。
        var current: Any = root
        for component in parent {
            if let dict = current as? [String: Any], let next = dict[component] {
                current = next
            } else if let array = current as? [Any],
                      let index = Int(component), index >= 0, index < array.count {
                current = array[index]
            } else {
                throw PlistError.editFailed("路径「\(parent.joined(separator: "."))」不存在")
            }
        }

        // 把新容器塞进父容器。
        let updatedParent: Any
        if var dict = current as? [String: Any] {
            dict[leafKey] = newContainer
            updatedParent = dict
        } else if var array = current as? [Any],
                  let index = Int(leafKey), index >= 0, index < array.count {
            array[index] = newContainer
            updatedParent = array
        } else {
            throw PlistError.editFailed("父节点既不是字典也不是数组")
        }

        // 再把父容器塞回它的上一层。
        guard !parent.isEmpty else {
            guard let dict = updatedParent as? [String: Any] else {
                throw PlistError.editFailed("顶层必须是字典")
            }
            return dict
        }
        return try replacing(containerComponents: parent, with: updatedParent, in: root)
    }

    /// 在顶层字典里增删一个键。返回新的顶层字典。
    public static func settingTopLevelKey(_ key: String,
                                           to newValue: Any?,
                                           in root: [String: Any]) -> [String: Any] {
        var result = root
        if let newValue {
            result[key] = newValue
        } else {
            result.removeValue(forKey: key)
        }
        return result
    }

    // MARK: - 写

    /// 写回一个 plist 文件。
    ///
    /// 顺序：备份 → 序列化 → 原子写 → 回读校验 → 不一致就还原。
    public static func write(_ root: [String: Any], to document: PlistDocument) throws {
        let fm = FileManager.default
        let url = document.url

        // 1) 序列化。用原文件的格式，保持 xml / binary 一致。
        let data: Data
        do {
            data = try PropertyListSerialization.data(fromPropertyList: root,
                                                      format: document.format,
                                                      options: 0)
        } catch {
            throw PlistError.writeFailed("序列化失败：\(error.localizedDescription)")
        }

        // 2) 备份原文件。
        let original = fm.fileExists(atPath: url.path) ? (try? Data(contentsOf: url)) ?? Data() : Data()
        try writeAtomically(original, to: backupURL(for: url))

        // 3) 原子写。
        try writeAtomically(data, to: url, permissions: currentPermissions(of: url))

        // 4) 回读校验。
        guard let written = try? Data(contentsOf: url), written == data else {
            // 5) 校验不过就把原文件换回去，不留半截文件。
            try? writeAtomically(original, to: url, permissions: currentPermissions(of: url))
            throw PlistError.verifyFailed(url.path)
        }
    }

    /// 备份文件路径。
    public static func backupURL(for url: URL) -> URL {
        URL(fileURLWithPath: url.path + backupSuffix)
    }

    /// 是否存在备份。
    public static func hasBackup(for url: URL) -> Bool {
        FileManager.default.fileExists(atPath: backupURL(for: url).path)
    }

    /// 把备份恢复回去。备份本身保持不变（可以反复恢复）。
    public static func restoreBackup(for document: PlistDocument) throws {
        let backup = backupURL(for: document.url)
        guard let data = try? Data(contentsOf: backup) else {
            throw PlistError.noBackup(backup.path)
        }
        try writeAtomically(data, to: document.url, permissions: currentPermissions(of: document.url))
    }

    // MARK: - 内部

    private static func currentPermissions(of url: URL) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let number = attrs[.posixPermissions] as? NSNumber else { return nil }
        return number.intValue
    }

    /// 同目录临时文件 + rename。rename 在同一卷内是原子的。
    private static func writeAtomically(_ data: Data,
                                        to url: URL,
                                        permissions: Int? = nil) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).deepsleep.tmp.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }

        guard fm.createFile(atPath: tmp.path, contents: data) else {
            throw PlistError.writeFailed("无法创建临时文件 \(tmp.path)")
        }
        let mode = permissions ?? (currentPermissions(of: url) ?? 0o644)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: mode)], ofItemAtPath: tmp.path)

        if rename(tmp.path, url.path) != 0 {
            throw PlistError.writeFailed("替换 \(url.path) 失败：\(String(cString: strerror(errno)))")
        }
    }
}

// MARK: - 错误

/// plist 操作的错误。
public enum PlistError: LocalizedError, Equatable {
    case notFound(String)
    case readFailed(String)
    case editFailed(String)
    case writeFailed(String)
    case verifyFailed(String)
    case noBackup(String)

    public var errorDescription: String? {
        switch self {
        case .notFound(let path):
            return L10n.f("文件不存在：{0}", path)
        case .readFailed(let detail):
            return L10n.f("读取失败：{0}", detail)
        case .editFailed(let detail):
            return L10n.f("修改失败：{0}", detail)
        case .writeFailed(let detail):
            return L10n.f("写入失败：{0}", detail)
        case .verifyFailed(let path):
            return L10n.f("写入后校验不一致，已还原原文件：{0}", path)
        case .noBackup(let path):
            return L10n.f("没有备份可恢复：{0}", path)
        }
    }
}
