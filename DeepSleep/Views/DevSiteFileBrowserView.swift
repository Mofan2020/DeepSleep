//
//  DevSiteFileBrowserView.swift
//  Deep Sleep
//
//  站点目录文件浏览管理弹窗：左侧目录列表，右侧文本编辑器。
//  支持进入文件夹、编辑并保存文本文件、新建文件夹/文件、导入文件、
//  重命名、移到废纸篓、在 Finder 中显示。
//

import SwiftUI
import AppKit

struct DevSiteFileBrowserSheet: View {

    let site: DevSite
    @Environment(\.dismiss) private var dismiss

    @State private var browser: DevSiteFileBrowser?
    @State private var currentPath = ""
    @State private var entries: [DevFileEntry] = []
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var statusText: String?

    @State private var editingPath: String?
    @State private var originalText = ""
    @State private var editorText = ""
    @State private var editingSize: Int64?

    @State private var showNewFolder = false
    @State private var showNewFile = false
    @State private var showRename = false
    @State private var newFolderName = ""
    @State private var newFileName = ""
    @State private var renameText = ""
    @State private var renameTarget: DevFileEntry?
    @State private var deleteTarget: DevFileEntry?
    @State private var showDeleteConfirm = false
    @State private var pendingOpen: DevFileEntry?
    @State private var showUnsavedAlert = false
    @State private var showCloseConfirm = false

    private var isDirty: Bool {
        editingPath != nil && editorText != originalText
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.f("站点文件 · {0}", site.name))
                        .font(.headline)
                    Text(site.documentRoot)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(L10n.t("关闭")) { requestClose() }
            }
            .padding(16)
            Divider()

            toolbar
            Divider()

            if let loadError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 26))
                        .foregroundStyle(.orange)
                    Text(loadError)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Button(L10n.t("重试")) { setup() }
                        if let browser {
                            Button(L10n.t("在 Finder 中显示")) {
                                NSWorkspace.shared.open(browser.rootURL.deletingLastPathComponent())
                            }
                        }
                    }
                }
                .padding(30)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    fileList
                        .frame(width: 330)
                    Divider()
                    editorPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { setup() }
        .alert(L10n.t("新建文件夹"), isPresented: $showNewFolder) {
            TextField(L10n.t("文件夹名称"), text: $newFolderName)
            Button(L10n.t("取消"), role: .cancel) {}
            Button(L10n.t("创建")) { createFolder() }
        }
        .alert(L10n.t("新建文件"), isPresented: $showNewFile) {
            TextField(L10n.t("文件名"), text: $newFileName)
            Button(L10n.t("取消"), role: .cancel) {}
            Button(L10n.t("创建")) { createFile() }
        }
        .alert(L10n.t("重命名"), isPresented: $showRename) {
            TextField(L10n.t("新名称"), text: $renameText)
            Button(L10n.t("取消"), role: .cancel) {}
            Button(L10n.t("确定")) { commitRename() }
        }
        .alert(L10n.t("删除文件或文件夹？"), isPresented: $showDeleteConfirm, presenting: deleteTarget) { target in
            Button(L10n.t("删除"), role: .destructive) { performDelete(target) }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: { target in
            Text(L10n.f("「{0}」会被移到废纸篓，可以从废纸篓恢复。", target.name))
        }
        .alert(L10n.t("有未保存的修改"), isPresented: $showUnsavedAlert, presenting: pendingOpen) { entry in
            Button(L10n.t("保存并继续")) {
                saveCurrent()
                if !isDirty { openEntry(entry) }
            }
            Button(L10n.t("放弃修改"), role: .destructive) { openEntry(entry) }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: { entry in
            Text(L10n.f("「{0}」还没保存，要先保存吗？", (editingPath ?? "")))
        }
        .alert(L10n.t("有未保存的修改"), isPresented: $showCloseConfirm) {
            Button(L10n.t("保存并关闭")) {
                saveCurrent()
                if !isDirty { dismiss() }
            }
            Button(L10n.t("放弃修改"), role: .destructive) { dismiss() }
            Button(L10n.t("取消"), role: .cancel) {}
        } message: {
            Text(L10n.t("关闭前要先保存修改吗？"))
        }
    }

    // MARK: - 顶栏

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    goUp()
                } label: {
                    Label(L10n.t("上一级"), systemImage: "chevron.left")
                }
                .disabled(currentPath.isEmpty || browser == nil)

                Text(pathDisplay)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                Button(L10n.t("刷新")) { reload() }
                    .disabled(browser == nil)
                Button(L10n.t("新建文件夹")) { newFolderName = ""; showNewFolder = true }
                    .disabled(browser == nil)
                Button(L10n.t("新建文件")) { newFileName = ""; showNewFile = true }
                    .disabled(browser == nil)
                Button(L10n.t("导入文件")) { importFile() }
                    .disabled(browser == nil)
                Button(L10n.t("在 Finder 中显示")) { revealCurrentInFinder() }
                    .disabled(browser == nil)
            }
            if let actionError {
                Text(actionError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let statusText {
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
    }

    private var pathDisplay: String {
        currentPath.isEmpty ? L10n.t("站点根目录") : "/" + currentPath
    }

    // MARK: - 文件列表

    private var fileList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if entries.isEmpty {
                    Text(L10n.t("这个文件夹是空的。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(12)
                }
                ForEach(entries) { entry in
                    fileRow(entry)
                }
            }
            .padding(6)
        }
    }

    private func fileRow(_ entry: DevFileEntry) -> some View {
        Button {
            attemptOpen(entry)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc.text")
                    .frame(width: 18)
                    .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(entry.name)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if entry.isSymlink {
                            Image(systemName: "link")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(entrySubtitle(entry))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let size = entry.sizeBytes, !entry.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(editingPath == entry.relativePath ? Color.accentColor.opacity(0.14) : Color.clear))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(L10n.t("重命名")) { beginRename(entry) }
            Button(L10n.t("删除"), role: .destructive) { requestDelete(entry) }
        }
    }

    private func entrySubtitle(_ entry: DevFileEntry) -> String {
        let kind = entry.isDirectory ? L10n.t("文件夹") : L10n.t("文件")
        guard let date = entry.modifiedAt else { return kind }
        return "\(kind) · \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    // MARK: - 编辑区

    @ViewBuilder
    private var editorPane: some View {
        if let path = editingPath {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Text((path as NSString).lastPathComponent)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let size = editingSize {
                        Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if isDirty {
                        Text(L10n.t("未保存"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    Spacer()
                    Button(L10n.t("保存")) { saveCurrent() }
                        .disabled(!isDirty)
                    Button(L10n.t("重命名")) {
                        if let entry = entryForEditingFile() { beginRename(entry) }
                    }
                    Button(L10n.t("删除")) {
                        if let entry = entryForEditingFile() { requestDelete(entry) }
                    }
                }
                Text(path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                TextEditor(text: $editorText)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.1)))
            }
            .padding(12)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text(L10n.t("从左侧选择文件查看和编辑"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text(L10n.t("单击文件夹进入；右键文件或文件夹可以重命名、删除。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - 动作

    private func setup() {
        let fm = FileManager.default
        let expanded = (site.documentRoot as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard !expanded.isEmpty,
              fm.fileExists(atPath: expanded, isDirectory: &isDir),
              isDir.boolValue else {
            browser = nil
            loadError = L10n.f("站点根目录不存在或不是文件夹：{0}", expanded)
            return
        }
        loadError = nil
        browser = DevSiteFileBrowser(rootURL: URL(fileURLWithPath: expanded, isDirectory: true))
        reload()
    }

    private func reload() {
        guard let browser else { return }
        do {
            entries = try browser.list(currentPath)
        } catch {
            entries = []
            actionError = error.localizedDescription
        }
    }

    private func goUp() {
        guard !currentPath.isEmpty else { return }
        currentPath = (currentPath as NSString).deletingLastPathComponent
        clearEditor()
        actionError = nil
        statusText = nil
        reload()
    }

    private func attemptOpen(_ entry: DevFileEntry) {
        if entry.relativePath == editingPath { return }
        if isDirty {
            pendingOpen = entry
            showUnsavedAlert = true
        } else {
            openEntry(entry)
        }
    }

    private func openEntry(_ entry: DevFileEntry) {
        actionError = nil
        statusText = nil
        guard let browser else { return }
        if entry.isDirectory {
            currentPath = entry.relativePath
            clearEditor()
            reload()
            return
        }
        do {
            let text = try browser.readText(entry.relativePath)
            editingPath = entry.relativePath
            originalText = text
            editorText = text
            editingSize = entry.sizeBytes
        } catch {
            clearEditor()
            actionError = error.localizedDescription
        }
    }

    private func clearEditor() {
        editingPath = nil
        originalText = ""
        editorText = ""
        editingSize = nil
    }

    private func entryForEditingFile() -> DevFileEntry? {
        guard let path = editingPath else { return nil }
        let name = (path as NSString).lastPathComponent
        return DevFileEntry(relativePath: path, name: name, isDirectory: false,
                            sizeBytes: editingSize)
    }

    private func saveCurrent() {
        guard let path = editingPath, let browser else { return }
        do {
            try browser.writeText(path, content: editorText)
            originalText = editorText
            editingSize = Int64(editorText.utf8.count)
            actionError = nil
            statusText = L10n.f("已保存：{0}", path)
            reload()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func createFolder() {
        guard let browser else { return }
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validateNewName(name) else { return }
        do {
            let result = try browser.createDirectory(joinPath(currentPath, name))
            actionError = nil
            statusText = L10n.f("已新建文件夹：{0}", result)
            reload()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func createFile() {
        guard let browser else { return }
        let name = newFileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validateNewName(name) else { return }
        let path = joinPath(currentPath, name)
        do {
            try browser.createFile(path)
            actionError = nil
            statusText = L10n.f("已新建文件：{0}", path)
            reload()
            let expanded = (site.documentRoot as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).appendingPathComponent(path)
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            openEntry(DevFileEntry(relativePath: path, name: name, isDirectory: false, sizeBytes: size))
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func importFile() {
        guard let browser else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = L10n.t("导入")
        guard panel.runModal() == .OK, let source = panel.url else { return }
        do {
            let result = try browser.importFile(from: source, intoDirectory: currentPath)
            actionError = nil
            statusText = L10n.f("已导入：{0}", result)
            reload()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func revealCurrentInFinder() {
        guard let browser, let url = try? browser.resolve(currentPath) else { return }
        NSWorkspace.shared.open(url)
    }

    private func beginRename(_ entry: DevFileEntry) {
        renameTarget = entry
        renameText = entry.name
        showRename = true
    }

    private func commitRename() {
        guard let target = renameTarget, let browser else { return }
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard validateNewName(name) else { return }
        let parent = (target.relativePath as NSString).deletingLastPathComponent
        let newPath = joinPath(parent, name)
        do {
            try browser.rename(target.relativePath, to: newPath)
            if editingPath == target.relativePath {
                editingPath = newPath
            }
            renameTarget = nil
            actionError = nil
            statusText = L10n.f("已重命名：{0}", newPath)
            reload()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func requestDelete(_ entry: DevFileEntry) {
        deleteTarget = entry
        showDeleteConfirm = true
    }

    private func performDelete(_ target: DevFileEntry) {
        guard let browser else { return }
        do {
            try browser.delete(target.relativePath)
            if let path = editingPath,
               path == target.relativePath || path.hasPrefix(target.relativePath + "/") {
                clearEditor()
            }
            deleteTarget = nil
            actionError = nil
            statusText = L10n.f("已移到废纸篓：{0}", target.name)
            reload()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func requestClose() {
        if isDirty {
            showCloseConfirm = true
        } else {
            dismiss()
        }
    }

    private func validateNewName(_ name: String) -> Bool {
        if name.isEmpty {
            actionError = L10n.t("名称不能为空")
            return false
        }
        if name.contains("/") || name == "." || name == ".." {
            actionError = L10n.t("名称里不能包含斜杠，也不能是 . 或 ..")
            return false
        }
        return true
    }

    private func joinPath(_ directory: String, _ name: String) -> String {
        directory.isEmpty ? name : directory + "/" + name
    }
}
