//
//  PlistExplorer.swift
//  Deep Sleep
//
//  Plist 浏览与编辑的应用侧服务。
//
//  与 `Shared/PlistDocument.swift` 的分工：
//    - Shared 那边是**纯逻辑**：解析、树模型、编辑、原子写。可以脱离 UI 单测。
//    - 这里是**取用环境**：去哪找候选文件、什么时候该请助手代劳、
//      哪些操作要拦下来先问用户。
//
//  三条判断（都在这里，不在 UI 里）：
//
//    1. 这个文件我自己读得到吗？读不到（`/Library/LaunchDaemons` 下的
//       `-rw------- root`）就走助手。判断方式是**真的试读一次**，
//       而不是按路径猜 —— 有些文件权限被改过。
//    2. 这个文件能不能直接写？`.app` 内的 `Info.plist` 改了就破坏代码签名，
//       必须拦下来让用户明确确认，默认只读。
//    3. 写走哪条路？自己写得动就自己写；写不动且在白名单目录里就走助手。
//

import Foundation
import SwiftUI
import AppKit

/// Plist 浏览页的数据源与动作。
@MainActor
final class PlistExplorer: ObservableObject {

    static let shared = PlistExplorer()

    // MARK: - 当前文档

    /// 当前打开的文档。nil 表示还没选。
    @Published private(set) var document: PlistDocument?
    /// 打开失败的原因。
    @Published private(set) var loadError: String?
    /// 正在加载。
    @Published private(set) var isLoading = false
    /// 当前选中的节点路径。
    @Published var selectedPath: String?
    /// 正在保存。
    @Published private(set) var isSaving = false

    /// 最近一次操作的结果（成功/失败都给一句话）。
    @Published var statusMessage: String?

    private init() {}

    // MARK: - 打开

    /// 打开一个 plist。
    ///
    /// 先试自己读；读不到再请助手。两条路都不行就报原因 ——
    /// 不把「没权限」说成「文件不存在」。
    func open(_ url: URL) async {
        isLoading = true
        loadError = nil
        statusMessage = nil
        defer { isLoading = false }

        let standardized = url.standardizedFileURL

        // 1) 自己读。
        if let data = try? Data(contentsOf: standardized) {
            do {
                document = try PlistService.read(at: standardized, data: data)
                selectedPath = nil
                return
            } catch {
                loadError = error.localizedDescription
                document = nil
                return
            }
        }

        // 2) 读不到，请助手。只有白名单目录里的才值得一试。
        guard PlistPaths.isPrivilegedDirectory(standardized) else {
            loadError = "读不到这个文件（没有权限），而且它不在助手可以代读的目录里。"
            document = nil
            return
        }

        do {
            let response = try await HelperClient.shared.send(.init(
                command: .readPrivilegedPlist,
                arguments: ["path": standardized.path]
            ))
            guard response.success,
                  let encoded = response.payload["data"],
                  let data = Data(base64Encoded: encoded) else {
                loadError = response.message
                document = nil
                return
            }
            document = try PlistService.read(at: standardized, data: data)
            selectedPath = nil
        } catch {
            loadError = "请助手代读失败：\(error.localizedDescription)"
            document = nil
        }
    }

    /// 关掉当前文档。
    func close() {
        document = nil
        selectedPath = nil
        loadError = nil
        statusMessage = nil
    }

    // MARK: - 保存

    /// 保存一条叶子节点的修改。
    ///
    /// 返回是否成功。失败原因进 `statusMessage` 与 `loadError`。
    @discardableResult
    func updateLeaf(path: String, to newValue: Any) async -> Bool {
        guard let document else { return false }
        do {
            let root = try PlistService.settingValue(at: path, to: newValue, in: document.root)
            return await save(root: root, original: document)
        } catch {
            statusMessage = "修改失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 在顶层增删一个键。
    @discardableResult
    func updateTopLevelKey(_ key: String, to newValue: Any?) async -> Bool {
        guard let document else { return false }
        let root = PlistService.settingTopLevelKey(key, to: newValue, in: document.root)
        return await save(root: root, original: document)
    }

    /// 改顶层键的名字。值不变。
    ///
    /// 顶层键改名不能拆成「加新键 + 删旧键」两次保存 —— 中间那一步
    /// 落盘就会有一个键名错误的状态。一次性改完再写。
    @discardableResult
    func renameTopLevelKey(from oldKey: String, to newKey: String) async -> Bool {
        guard let document else { return false }
        let old = oldKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !old.isEmpty, !new.isEmpty, old != new else { return false }
        guard document.root[old] != nil else {
            statusMessage = L10n.t("这个键不存在")
            return false
        }
        guard document.root[new] == nil else {
            statusMessage = L10n.t("已经有同名的键了")
            return false
        }
        var root = document.root
        let value = root[old]
        root.removeValue(forKey: old)
        root[new] = value
        return await save(root: root, original: document)
    }

    /// 把改好的顶层字典写回去。
    ///
    /// 分两种情况：
    ///   - 自己写得动（用户自己目录下的文件、或者有写权限的）→ 直接写；
    ///   - 写不动但在白名单目录里 → 请助手。
    private func save(root: [String: Any], original document: PlistDocument) async -> Bool {
        isSaving = true
        defer { isSaving = false }

        // .app 内的 Info.plist：改了就破坏代码签名，必须用户先确认。
        // 这个确认在 UI 层做（`PlistView` 有弹窗），到这里说明已经点过「仍然修改」。

        // 先把新内容序列化出来 —— 走助手时需要把字节交给它。
        let data: Data
        do {
            data = try PropertyListSerialization.data(
                fromPropertyList: root,
                format: document.format,
                options: 0
            )
        } catch {
            statusMessage = "序列化失败：\(error.localizedDescription)"
            return false
        }

        // 1) 自己能写吗？用「目录能不能创建文件」判断，比 `isWritableFile`
        //    更接近真实情况（文件可能不存在、或者是只读的目录）。
        if PlistPaths.canWriteDirectly(document.url) {
            do {
                try PlistService.write(root, to: document)
                reloadAfterSave()
                statusMessage = "已保存。原文件备份为 \(document.fileName)\(PlistService.backupSuffix)"
                return true
            } catch {
                statusMessage = "保存失败：\(error.localizedDescription)"
                return false
            }
        }

        // 2) 写不动，请助手。
        guard PlistPaths.isPrivilegedDirectory(document.url) else {
            statusMessage = "没有写权限，而且这个文件不在助手可以代写的目录里。"
            return false
        }

        do {
            let response = try await HelperClient.shared.send(.init(
                command: .writePrivilegedPlist,
                arguments: [
                    "path": document.url.path,
                    "data": data.base64EncodedString()
                ]
            ), timeout: 10)

            guard response.success else {
                statusMessage = "助手拒绝：\(response.message)"
                return false
            }
            reloadAfterSave()
            statusMessage = "已保存（由助手代写）。原文件备份为 \(document.fileName)\(PlistService.backupSuffix)"
            return true
        } catch {
            statusMessage = "请助手代写失败：\(error.localizedDescription)"
            return false
        }
    }

    private func reloadAfterSave() {
        guard let document else { return }
        if let data = try? Data(contentsOf: document.url),
           let refreshed = try? PlistService.read(at: document.url, data: data) {
            self.document = refreshed
            return
        }
        // 刚写完读不到（助手写的、权限变了）—— 保持原对象，只更新 root。
        // 这里不强求重新读，因为写入本身已经被回读校验过了。
    }

    /// 把备份恢复回去。
    @discardableResult
    func restoreBackup() async -> Bool {
        guard let document else { return false }
        do {
            try PlistService.restoreBackup(for: document)
            if let data = try? Data(contentsOf: document.url),
               let refreshed = try? PlistService.read(at: document.url, data: data) {
                self.document = refreshed
            }
            statusMessage = "已恢复备份"
            return true
        } catch {
            statusMessage = "恢复失败：\(error.localizedDescription)"
            return false
        }
    }

    /// 当前文档是否已有备份。
    var hasBackup: Bool {
        guard let document else { return false }
        return PlistService.hasBackup(for: document.url)
    }
}

// MARK: - 路径判断

enum PlistPaths {

    /// 助手可以代读代写的目录。必须与 `DeepSleepHelper` 里的白名单一致。
    static let privilegedDirectories = [
        "/Library/LaunchDaemons/",
        "/Library/LaunchAgents/"
    ]

    static func isPrivilegedDirectory(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return privilegedDirectories.contains { path.hasPrefix($0) }
    }

    /// 自己能不能直接写这个文件。
    ///
    /// 判据是「父目录能不能创建文件」，而不是文件本身的权限位：
    ///  - 文件不存在时（新建）权限位没有意义；
    ///  - 父目录没有写权限时，改文件本身也没用（原子替换要在同目录建临时文件）。
    static func canWriteDirectly(_ url: URL) -> Bool {
        let directory = url.deletingLastPathComponent()
        return FileManager.default.isWritableFile(atPath: directory.path)
    }

    /// 按目录列出一批候选 plist。
    ///
    /// 只列这一层，不递归 —— 递归会扫到几百个文件，而且用户多半不知道
    /// 自己在看什么。
    static func plists(in directory: String) -> [URL] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: directory) else { return [] }
        return names
            .filter { $0.hasSuffix(".plist") }
            .sorted()
            .map { URL(fileURLWithPath: directory).appendingPathComponent($0) }
    }

    /// 常用位置。界面上左边一栏就是这几个分组。
    struct Location: Identifiable {
        let id: String
        let title: String
        let symbol: String
        let directory: String
        /// 是否需要助手才能读。界面据此标注。
        let needsHelper: Bool
    }

    static var commonLocations: [Location] {
        [
            Location(id: "userAgents",
                     title: L10n.t("用户 LaunchAgents"),
                     symbol: "person.crop.circle",
                     directory: NSHomeDirectory() + "/Library/LaunchAgents",
                     needsHelper: false),
            Location(id: "systemAgents",
                     title: L10n.t("系统 LaunchAgents"),
                     symbol: "gearshape.2",
                     directory: "/Library/LaunchAgents",
                     needsHelper: true),
            Location(id: "systemDaemons",
                     title: L10n.t("系统 LaunchDaemons"),
                     symbol: "gearshape.2.fill",
                     directory: "/Library/LaunchDaemons",
                     needsHelper: true),
            Location(id: "appInfo",
                     title: L10n.t("应用 Info.plist"),
                     symbol: "app.badge",
                     directory: "/Applications",
                     needsHelper: false)
        ]
    }

    /// 一个 `.app` 束里的 Info.plist 路径。
    static func infoPlist(ofApp appURL: URL) -> URL? {
        let candidate = appURL.appendingPathComponent("Contents/Info.plist")
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    /// `/Applications` 下的应用（只这一层，不递归）。
    ///
    /// 只取 `/Applications` 是因为它是最常见的位置；系统自带的
    /// `/System/Applications` 在 SIP 保护下，改了也没用，干脆不列。
    static func appBundlesInApplications() -> [URL] {
        let fm = FileManager.default
        let roots = ["/Applications", NSHomeDirectory() + "/Applications"]
        var result: [URL] = []
        for root in roots {
            guard let names = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for name in names where name.hasSuffix(".app") {
                let app = URL(fileURLWithPath: root).appendingPathComponent(name)
                if infoPlist(ofApp: app) != nil {
                    result.append(app)
                }
            }
        }
        return result.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}
