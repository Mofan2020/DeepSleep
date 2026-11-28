//
//  PlistView.swift
//  Deep Sleep
//
//  「Plist 编辑器」页：左边选文件，中间树形浏览，右边键解释 + 编辑。
//
//  为什么是这个三栏结构（不是「打开文件 → 一大片 XML」）：
//
//    用户要的是「看得懂」。一个 launchd plist 展开成 XML 有上百行，
//    里面 `KeepAlive`、`ThrottleInterval`、`RunAtLoad` 这些键光看名字
//    猜不出行为。所以界面必须三件事一起给：结构（树）、含义（解释）、
//    当前值。只给其中一件都不够。
//
//  几个硬约定：
//
//    - **默认只读**。改 `.app` 内的 `Info.plist` 会破坏代码签名，
//      macOS 会拒绝启动那个 app。必须用户明确确认才允许写。
//    - 编辑只做**叶子节点**（字符串 / 数字 / 布尔 / 数组元素）。
//      增删整块结构风险太高，不放进来。
//    - 保存前把「要改成什么」写清楚，保存后把「备份在哪」写清楚。
//      用户改坏了一个 launchd 作业，得知道去哪找原文件。
//    - 读不到的文件不装作空：老实说「读不到，而且助手也读不到」。
//

import SwiftUI
import UniformTypeIdentifiers

struct PlistView: View {

    @EnvironmentObject private var controller: SleepController
    @ObservedObject private var explorer = PlistExplorer.shared

    /// 左侧选中的位置分组。
    @State private var selectedLocation = "userAgents"
    /// 左侧文件列表。
    @State private var files: [URL] = []
    /// 正在编辑的叶子。
    @State private var editing: PlistNode?
    /// 编辑用的草稿值。
    @State private var draftValue = ""
    /// 新建顶层键的 sheet。
    @State private var isAddingKey = false
    @State private var newKeyName = ""
    @State private var newKeyValue = ""
    @State private var newKeyDetail: PlistValueKind = .string
    /// 待删除的顶层键。
    @State private var pendingDeleteKey: String?
    /// 改键名的弹窗。
    @State private var isRenamingKey = false
    @State private var renameKeyName = ""
    @State private var renameKeyValue = ""
    /// 改 .app 内 Info.plist 的确认。
    @State private var pendingSignatureWarning = false
    /// 待应用的编辑（用户确认签名警告后落地）。
    @State private var pendingEdit: (() async -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.lg) {
            fileColumn
                .frame(width: 240)

            if let document = explorer.document {
                treeColumn(document)
                    .frame(minWidth: 300)
                inspectorColumn(document)
                    .frame(width: 320)
            } else {
                emptyColumn
            }
        }
        .onAppear { reloadFiles() }
        .onChange(of: selectedLocation) { _, _ in reloadFiles() }
        .sheet(isPresented: $isAddingKey) { addKeySheet }
        .sheet(isPresented: $isRenamingKey) { renameKeySheet }
        .alert("修改这个文件会破坏代码签名", isPresented: $pendingSignatureWarning) {
            Button("仍然修改", role: .destructive) {
                if let edit = pendingEdit {
                    pendingEdit = nil
                    Task { await edit() }
                }
            }
            Button("取消", role: .cancel) { pendingEdit = nil }
        } message: {
            Text("这是应用包里的 Info.plist。改过之后 macOS 会因为签名不一致拒绝启动这个应用。原始文件会备份，可以恢复，但应用可能已经打不开了。")
        }
        .alert(
            "删除这个键？",
            isPresented: Binding(
                get: { pendingDeleteKey != nil },
                set: { if !$0 { pendingDeleteKey = nil } }
            ),
            presenting: pendingDeleteKey
        ) { key in
            Button("删除", role: .destructive) {
                pendingDeleteKey = nil
                Task { await explorer.updateTopLevelKey(key, to: nil) }
            }
            Button("取消", role: .cancel) { pendingDeleteKey = nil }
        } message: { key in
            Text(L10n.f("顶层键「{0}」会从文件里删掉。原文件会备份，之后可以恢复。", key))
        }
    }

    // MARK: - 左：文件

    private var fileColumn: some View {
        SectionCard(title: L10n.t("位置"), symbol: "folder") {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Picker("", selection: $selectedLocation) {
                    ForEach(PlistPaths.commonLocations) { location in
                        Text(location.title).tag(location.id)
                    }
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)

                Divider()

                HStack(spacing: DS.Space.sm) {
                    Button {
                        chooseFile()
                    } label: {
                        Label("打开其它文件", systemImage: "doc.badge.plus")
                    }
                    .controlSize(.small)
                }
                .help("选择一个 .plist，或者一个 .app（会读它里面的 Info.plist）")

                Button {
                    reloadFiles()
                } label: {
                    Label("刷新列表", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)

                Divider()

                if files.isEmpty {
                    Text(currentLocation?.needsHelper == true && !controller.helperState.isReady
                         ? L10n.t("这个目录里的文件需要助手才能读。先到「完全控制」页安装助手。")
                         : L10n.t("这个目录里没有 plist 文件。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: DS.Space.xxs) {
                            ForEach(files, id: \.path) { url in
                                fileRow(url)
                            }
                        }
                    }
                    .frame(maxHeight: 260)
                }
            }
        }
    }

    private func fileRow(_ url: URL) -> some View {
        // 「应用 Info.plist」这一组列出来的是 .app 包，点进去要换成它里面的
        // Info.plist；其它组列的就是 plist 文件本身。
        let target = url.pathExtension == "app"
            ? (PlistPaths.infoPlist(ofApp: url) ?? url)
            : url
        let isCurrent = explorer.document?.url.standardizedFileURL == target.standardizedFileURL
        return Button {
            Task { await explorer.open(target) }
        } label: {
            HStack(spacing: DS.Space.xs) {
                Image(systemName: url.pathExtension == "app" ? "app" : "doc.text")
                    .font(.system(size: 10))
                    .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
                Text(url.lastPathComponent)
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(isCurrent ? Color.accentColor : .primary)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2)
            .padding(.horizontal, DS.Space.xs)
            .background(
                isCurrent ? Color.accentColor.opacity(0.12) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5)
            )
        }
        .buttonStyle(.plain)
        .help(target.path)
    }

    private var currentLocation: PlistPaths.Location? {
        PlistPaths.commonLocations.first { $0.id == selectedLocation }
    }

    // MARK: - 中：树

    private func treeColumn(_ document: PlistDocument) -> some View {
        SectionCard(
            title: document.fileName,
            subtitle: L10n.f("{0} · {1} 个顶层键 · {2}", document.kind.displayName, document.root.count, formatName(document.format)),
            symbol: "list.bullet.indent",
            accent: document.requiresSignatureWarning ? DS.Tone.caution : .accentColor,
            accessory: AnyView(
                HStack(spacing: DS.Space.xs) {
                    if document.requiresSignatureWarning {
                        Tag(text: L10n.t("改动会破坏签名"), color: DS.Tone.caution)
                    }
                    if document.isOwnedByRoot {
                        Tag(text: L10n.t("root 所有"), color: DS.Tone.idle)
                    }
                }
            )
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        newKeyName = ""
                        newKeyValue = ""
                        newKeyDetail = .string
                        isAddingKey = true
                    } label: {
                        Label("新增顶层键", systemImage: "plus")
                    }
                    .controlSize(.small)

                    Button {
                        Task { await explorer.restoreBackup() }
                    } label: {
                        Label("恢复备份", systemImage: "arrow.uturn.backward")
                    }
                    .controlSize(.small)
                    .disabled(!explorer.hasBackup)

                    Spacer(minLength: DS.Space.sm)

                    Button("关闭") { explorer.close() }
                        .controlSize(.small)
                }

                if let message = explorer.statusMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(message.contains(L10n.t("失败")) || message.contains(L10n.t("拒绝"))
                                         ? DS.Tone.critical : DS.Tone.good)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(document.tree.children) { node in
                            PlistNodeRow(
                                node: node,
                                depth: 0,
                                documentKind: document.kind,
                                selectedPath: $explorer.selectedPath,
                                onDeleteTopLevel: { key in pendingDeleteKey = key }
                            )
                        }
                    }
                    .padding(.vertical, DS.Space.xxs)
                }
                .frame(maxHeight: 340)
            }
        }
    }

    // MARK: - 右：解释与编辑

    private func inspectorColumn(_ document: PlistDocument) -> some View {
        SectionCard(title: L10n.t("键说明"), symbol: "text.magnifyingglass") {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if let node = selectedNode(in: document) {
                    nodeInspector(node, document: document)
                } else {
                    Text("在左边的树里点一个键，这里会说明它是做什么的、当前值是什么。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func selectedNode(in document: PlistDocument) -> PlistNode? {
        guard let path = explorer.selectedPath else { return nil }
        return findNode(path: path, in: document.tree)
    }

    private func findNode(path: String, in node: PlistNode) -> PlistNode? {
        if node.path == path { return node }
        for child in node.children {
            if let hit = findNode(path: path, in: child) {
                return hit
            }
        }
        return nil
    }

    @ViewBuilder
    private func nodeInspector(_ node: PlistNode, document: PlistDocument) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            if let key = node.key {
                Text(key)
                    .font(.body.weight(.semibold))
                    .textSelection(.enabled)
            }
            Text(node.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)

            Divider()

            // 改键名。只对顶层键开放：嵌套键改名要连带改父节点的
            // 整棵子树，一次性写回去容易写坏。
            if let key = node.key, node.path == key {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        renameKeyName = key
                        renameKeyValue = key
                        isRenamingKey = true
                    } label: {
                        Label(L10n.t("改键名"), systemImage: "pencil")
                    }
                    .buttonStyle(.bordered)
                }
            }

            // 解释。知识库里没有的键就老实说没有。
            if let key = node.key {
                if let explanation = PlistKnowledge.explanation(for: key) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        HStack(spacing: DS.Space.xs) {
                            Tag(text: explanation.category.displayName, color: DS.Tone.info)
                        }
                        Text(explanation.chinese)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("这个键不在内置知识库里。它的含义由使用它的程序决定，可以看下面「原始值」自行判断。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: DS.Space.xs) {
                HStack {
                    Text("类型")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(PlistValueFormatter.typeName(of: node.value))
                        .font(.caption.weight(.medium))
                }
                HStack {
                    Text("当前值")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(PlistValueFormatter.summary(of: node.value))
                        .font(.caption.monospaced())
                        .lineLimit(3)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                }
            }

            if node.isLeaf {
                Divider()
                editControls(node, document: document)
            } else {
                Text("这是容器节点，展开后在它的子项上编辑。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func editControls(_ node: PlistNode, document: PlistDocument) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.sm) {
            Text("修改为")
                .font(.callout.weight(.medium))

            if node.value is Bool {
                // 布尔值直接给两个按钮，别让人手打 "true"。
                HStack(spacing: DS.Space.sm) {
                    Button("true") { applyEdit(node: node, document: document, newValue: true) }
                        .disabled((node.value as? Bool) == true)
                    Button("false") { applyEdit(node: node, document: document, newValue: false) }
                        .disabled((node.value as? Bool) == false)
                }
                .controlSize(.small)
            } else {
                TextField("新值", text: $draftValue)
                    .textFieldStyle(.roundedBorder)
                    .onAppear { draftValue = PlistValueFormatter.editableText(of: node.value) }

                HStack {
                    Button("应用") {
                        guard let value = PlistValueFormatter.parse(draftValue,
                                                                    like: node.value) else {
                            explorer.statusMessage = L10n.f("输入的内容和这个键的类型对不上（当前类型：{0}）", PlistValueFormatter.typeName(of: node.value))
                            return
                        }
                        applyEdit(node: node, document: document, newValue: value)
                    }
                    .disabled(draftValue.isEmpty)
                    Button("还原") {
                        draftValue = PlistValueFormatter.editableText(of: node.value)
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func applyEdit(node: PlistNode, document: PlistDocument, newValue: Any) {
        let action: () async -> Void = {
            let ok = await explorer.updateLeaf(path: node.path, to: newValue)
            if ok {
                draftValue = PlistValueFormatter.editableText(of: newValue)
            }
        }
        // .app 里的 Info.plist 先问一遍。
        if document.requiresSignatureWarning {
            pendingEdit = action
            pendingSignatureWarning = true
        } else {
            Task { await action() }
        }
    }

    // MARK: - 空态

    private var emptyColumn: some View {
        Group {
            if let error = explorer.loadError {
                EmptyStateView(
                    title: L10n.t("打不开这个文件"),
                    message: error,
                    systemImage: "exclamationmark.triangle"
                )
            } else if explorer.isLoading {
                VStack(spacing: DS.Space.md) {
                    ProgressView()
                    Text("正在读取…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                EmptyStateView(
                    title: L10n.t("选一个 plist 文件"),
                    message: L10n.t("从左边挑一个，或者点「打开其它文件」。也可以直接选一个 .app，会读它里面的 Info.plist。"),
                    systemImage: "doc.text.magnifyingglass"
                )
            }
        }
        .frame(minWidth: 480)
    }

    // MARK: - 动作

    private func reloadFiles() {
        guard let location = currentLocation else { return }
        if location.id == "appInfo" {
            // 「应用 Info.plist」这一组列的是 /Applications 下的 app 包。
            files = PlistPaths.appBundlesInApplications()
        } else {
            files = PlistPaths.plists(in: location.directory)
        }
    }

    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.propertyList]
        panel.allowsOtherFileTypes = true
        panel.message = L10n.t("选一个 plist 文件，或者一个 .app 应用包")
        panel.prompt = L10n.t("打开")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        // 选的是 .app 的话，换成它里面的 Info.plist。
        if url.pathExtension == "app" {
            guard let info = PlistPaths.infoPlist(ofApp: url) else {
                explorer.statusMessage = L10n.t("这个应用包里没有 Contents/Info.plist")
                return
            }
            Task { await explorer.open(info) }
        } else {
            Task { await explorer.open(url) }
        }
    }

    // MARK: - 新增键

    private var renameKeySheet: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(L10n.t("改键名"))
                .font(.title3.weight(.semibold))
            Text(L10n.f("把「{0}」改成新的键名，值不变。", renameKeyName))
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField(L10n.t("新键名"), text: $renameKeyValue)
                .textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button(L10n.t("取消")) { isRenamingKey = false }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.t("保存")) {
                    let old = renameKeyName
                    let new = renameKeyValue
                    isRenamingKey = false
                    Task { await explorer.renameTopLevelKey(from: old, to: new) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(renameKeyValue.trimmingCharacters(in: .whitespaces).isEmpty
                          || renameKeyValue == renameKeyName)
            }
        }
        .padding(DS.Space.xl)
        .frame(width: 420)
    }

    private var addKeySheet: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text("新增顶层键")
                .font(.title3.weight(.semibold))

            SectionCard(title: L10n.t("内容"), symbol: "plus.square") {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("键名").font(.callout.weight(.medium))
                        TextField("例如：LSUIElement", text: $newKeyName)
                            .textFieldStyle(.roundedBorder)
                    }

                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("类型").font(.callout.weight(.medium))
                        Picker("", selection: $newKeyDetail) {
                            ForEach(PlistValueKind.allCases, id: \.self) { kind in
                                Text(kind.displayName).tag(kind)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }

                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("值").font(.callout.weight(.medium))
                        TextField(newKeyDetail.placeholder, text: $newKeyValue)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }

            HStack {
                Spacer()
                Button("取消") { isAddingKey = false }
                    .keyboardShortcut(.cancelAction)
                Button("添加") {
                    guard let value = newKeyDetail.parse(newKeyValue) else {
                        explorer.statusMessage = L10n.f("值「{0}」不是合法的{1}", newKeyValue, newKeyDetail.displayName)
                        return
                    }
                    isAddingKey = false
                    Task { await explorer.updateTopLevelKey(newKeyName, to: value) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(newKeyName.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(DS.Space.xl)
        .frame(width: 480)
    }

    private func formatName(_ format: PropertyListSerialization.PropertyListFormat) -> String {
        switch format {
        case .xml:    return "XML"
        case .binary: return "Binary"
        case .openStep: return "OpenStep"
        default:      return L10n.t("未知格式")
        }
    }
}

// MARK: - 树节点行

/// 树里的一行。可以展开的节点用 DisclosureGroup 递归。
struct PlistNodeRow: View {

    let node: PlistNode
    let depth: Int
    let documentKind: PlistKind
    @Binding var selectedPath: String?
    let onDeleteTopLevel: (String) -> Void

    @State private var isExpanded = true

    private var isSelected: Bool { selectedPath == node.path }

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            row
            if !node.isLeaf, isExpanded {
                ForEach(node.children) { child in
                    PlistNodeRow(
                        node: child,
                        depth: depth + 1,
                        documentKind: documentKind,
                        selectedPath: $selectedPath,
                        onDeleteTopLevel: onDeleteTopLevel
                    )
                }
            }
        }
    }

    private var row: some View {
        HStack(spacing: DS.Space.xs) {
            // 缩进用空视图，不用 padding —— 保证点击区域跟文字对齐。
            if depth > 0 {
                Color.clear.frame(width: CGFloat(depth) * 14, height: 1)
            }

            if node.isLeaf {
                Image(systemName: iconName)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .frame(width: 12)
            } else {
                Button {
                    isExpanded.toggle()
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                }
                .buttonStyle(.plain)
            }

            if let key = node.key, !key.isEmpty {
                Text(key)
                    .font(.caption.weight(key == node.key ? .medium : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }

            Text(PlistValueFormatter.summary(of: node.value))
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: DS.Space.xs)

            // 有解释的键给一个小圆点，暗示「右边能看说明」。
            if let key = node.key, PlistKnowledge.explanation(for: key) != nil {
                Circle()
                    .fill(DS.Tone.info.opacity(0.6))
                    .frame(width: 4, height: 4)
            }
        }
        .padding(.vertical, 2)
        .padding(.horizontal, DS.Space.xs)
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 5)
        )
        .contentShape(Rectangle())
        .onTapGesture { selectedPath = node.path }
        .contextMenu {
            Button("复制路径") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(node.path, forType: .string)
            }
            if depth == 0, let key = node.key {
                Divider()
                Button("删除这个顶层键", role: .destructive) {
                    onDeleteTopLevel(key)
                }
            }
        }
    }

    private var iconName: String {
        switch node.value {
        case is Bool:            return "switch.2"
        case is Int, is Double:  return "number"
        case is [Any]:           return "square.stack.3d.up"
        case is [String: Any]:   return "square.stack.3d.down.right"
        default:                 return "textformat"
        }
    }
}

// MARK: - 新键的类型

/// 新增键时可选的值类型。
enum PlistValueKind: String, CaseIterable {
    case string
    case integer
    case boolean
    case real

    var displayName: String {
        switch self {
        case .string:  return L10n.t("字符串")
        case .integer: return L10n.t("整数")
        case .boolean: return L10n.t("布尔")
        case .real:    return L10n.t("小数")
        }
    }

    var placeholder: String {
        switch self {
        case .string:  return L10n.t("文本内容")
        case .integer: return L10n.t("整数，例如 30")
        case .boolean: return L10n.t("true 或 false")
        case .real:    return L10n.t("小数，例如 1.5")
        }
    }

    /// 把用户输入解析成对应类型。解析不出来返回 nil。
    func parse(_ raw: String) -> Any? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch self {
        case .string:
            return trimmed
        case .integer:
            return Int(trimmed)
        case .real:
            return Double(trimmed)
        case .boolean:
            switch trimmed.lowercased() {
            case "true", "yes", "1":  return true
            case "false", "no", "0":  return false
            default:                   return nil
            }
        }
    }
}
