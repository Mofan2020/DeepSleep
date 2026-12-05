//
//  ChmodView.swift
//  Deep Sleep
//
//  「chmod 权限」工具页：算权限值 → 选路径 → 应用 → 可撤销。
//
//  这一页要解决的是同一个动作的三个阶段，所以按阶段分卡，不按「功能」分卡：
//    1. 权限值 —— 三组开关 + 八进制输入框，两边实时互相同步；
//    2. 目标路径 —— 选文件或目录，实时显示它现在的权限；
//    3. 执行 —— 应用、撤销、以及这一轮改过的每一条记录。
//
//  为什么撤销记录要留在页面上（而不是只留一个「撤销上一次」按钮）：
//    用户改权限经常是「改完发现不对，想改回去」，但他记不清刚才改了几处。
//    逐条列出「哪个路径、从什么值改成什么值」，用户才知道自己在撤什么。
//
//  权限的读与写全部走 ChmodService（FileManager 的 posixPermissions），
//  本页不解析任何命令输出 —— 与 UpdateManager 里「不拿命令输出当数据」的
// 规矩一致。
//
//  说明文字一律并进所属主卡的副标题，不单独开「说明」卡。
//

import SwiftUI
import AppKit

// MARK: - 页面

struct ChmodView: View {

    @EnvironmentObject private var controller: SleepController

    /// 三组权限开关。默认值 755 —— 目录最常用的那一档。
    @State private var permissions = ChmodPermissions(
        owner: ChmodPermissions.Triplet(read: true, write: true, execute: true),
        group: ChmodPermissions.Triplet(read: true, write: false, execute: true),
        other: ChmodPermissions.Triplet(read: true, write: false, execute: true)
    )
    /// 八进制输入框里的文本。它跟上面的开关是同一个值的两种写法。
    @State private var octalText: String = "755"
    /// 八进制填错时的提示。nil 表示当前输入没发现错误。
    @State private var octalProblem: String?
    /// 输入到一半（比如刚敲了 "7"）：不算错，但还不能拿去应用。
    /// 分开记是为了不在用户打字过程中一直闪红 —— 那只让人以为自己做错了。
    @State private var octalIncomplete = false

    /// 选中的路径。
    @State private var targetURL: URL?
    /// 那个路径当前的权限（读不到时为 nil）。
    @State private var targetMode: Int?

    /// 这一轮改过的每一条记录 —— 撤销的依据。
    @State private var changes: [ChmodChange] = []

    @State private var isWorking = false
    @State private var lastResult: String?
    @State private var lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            valueCard
            targetCard
            applyCard
        }
        .pageLayout()
        .onChange(of: permissions) { _, _ in syncOctalFromSwitches() }
        .onChange(of: octalText) { _, newValue in applyOctalToSwitches(newValue) }
    }

    // MARK: - 一、权限值

    private var valueCard: some View {
        SectionCard(
            title: L10n.t("权限值"),
            subtitle: L10n.t("勾选三组权限，或直接填八进制（0755、4755 都认）。改一边，另一边立刻跟着变。"),
            symbol: "lock.open",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                ChmodTripletRow(title: L10n.t("所有者"), triplet: $permissions.owner)
                ChmodTripletRow(title: L10n.t("同组用户"), triplet: $permissions.group)
                ChmodTripletRow(title: L10n.t("其他人"), triplet: $permissions.other)

                Divider()

                // 特殊位单独一行：它们不影响 rwx，但会体现在 4 位八进制里。
                HStack(spacing: DS.Space.md) {
                    Text(L10n.t("特殊位"))
                        .font(.body)
                        .frame(width: 64, alignment: .leading)
                    Toggle(L10n.t("setuid"), isOn: $permissions.setuid)
                        .toggleStyle(.checkbox)
                    Toggle(L10n.t("setgid"), isOn: $permissions.setgid)
                        .toggleStyle(.checkbox)
                    Toggle(L10n.t("sticky"), isOn: $permissions.sticky)
                        .toggleStyle(.checkbox)
                    Spacer(minLength: 0)
                }

                HStack(alignment: .top, spacing: DS.Space.md) {
                    MetricTile(
                        title: L10n.t("八进制"),
                        value: permissions.octalString,
                        status: L10n.t("三位是权限组，第四位是特殊位"),
                        tint: DS.Tone.info
                    )
                    MetricTile(
                        title: L10n.t("符号形式"),
                        value: permissions.symbolicString,
                        status: L10n.t("r 读、w 写、x 执行"),
                        tint: DS.Tone.info
                    )
                }

                // 八进制输入框：这是「反着填」的那条路。
                HStack(spacing: DS.Space.sm) {
                    Text(L10n.t("八进制值"))
                        .font(.body)
                    TextField("755", text: $octalText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .font(.system(.body, design: .monospaced))
                    if octalProblem != nil {
                        Tag(text: L10n.t("填错了"), color: DS.Tone.critical)
                    } else if octalIncomplete {
                        Tag(text: L10n.t("还没填完"), color: DS.Tone.idle)
                    } else {
                        Tag(text: L10n.t("有效"), color: DS.Tone.good)
                    }
                    Spacer(minLength: 0)
                }

                if let octalProblem {
                    Text(octalProblem)
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                        .fixedSize(horizontal: false, vertical: true)
                }

                presetRow
            }
        }
    }

    /// 常用值按钮。点一下就把整组开关换过去 —— 算权限值最费时间的不是算，
    /// 是想不起来 755 到底是哪三档，所以按钮上直接写清楚用途。
    private var presetRow: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(L10n.t("常用值"))
                .font(.caption)
                .foregroundStyle(.secondary)
            // 用自适应网格而不是一整行 HStack：九个预设排一行会挤到窗口外面，
            // 窄窗口下还会把文字压成省略号。
            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 132), spacing: DS.Space.sm, alignment: .leading)],
                alignment: .leading,
                spacing: DS.Space.xs
            ) {
                ForEach(Array(ChmodPermissions.presets.enumerated()), id: \.offset) { _, preset in
                    Button {
                        octalText = preset.value
                    } label: {
                        Text(L10n.t(preset.name))
                            .font(.caption)
                            .lineLimit(1)
                    }
                    .controlSize(.small)
                    .help(L10n.t(preset.name))
                }
            }
        }
    }

    // MARK: - 二、目标路径

    private var targetCard: some View {
        SectionCard(
            title: L10n.t("目标路径"),
            subtitle: L10n.t("选一个文件或目录。下面显示它现在的权限；权限值填好后，这里填的值就是要写进去的值。"),
            symbol: "folder",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        choosePath()
                    } label: {
                        Label(L10n.t("选择路径…"), systemImage: "folder")
                    }
                    .controlSize(.small)

                    if let targetURL {
                        Text(targetURL.path)
                            .font(.system(.caption, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    } else {
                        Text(L10n.t("还没选路径"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: DS.Space.sm)
                }

                if let targetMode {
                    HStack(spacing: DS.Space.sm) {
                        Text(L10n.t("现在的权限"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Tag(text: ChmodService.modeText(targetMode),
                            color: DS.Tone.info)
                        Text(ChmodPermissions.fromMode(targetMode).symbolicString)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Button {
                            octalText = ChmodService.modeText(targetMode)
                        } label: {
                            Text(L10n.t("填入上面的输入框"))
                        }
                        .controlSize(.small)
                        Spacer(minLength: 0)
                    }
                }

                // 现在的权限跟要写入的值一样吗？一样就别白跑一趟。
                if let targetMode {
                    StatusPill(
                        text: targetMode == permissions.modeValue
                            ? L10n.t("与要写入的值相同")
                            : L10n.f("将被改成 {0}", permissions.octalString),
                        isActive: targetMode == permissions.modeValue,
                        color: targetMode == permissions.modeValue ? DS.Tone.good : DS.Tone.caution
                    )
                }

                HStack(spacing: DS.Space.sm) {
                    Text(L10n.t("要写入的权限值"))
                        .font(.body)
                    TextField("755", text: $octalText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 90)
                        .font(.system(.body, design: .monospaced))
                    Text(permissions.symbolicString)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - 三、应用

    private var applyCard: some View {
        SectionCard(
            title: L10n.t("应用"),
            subtitle: L10n.t("改之前会先读一遍旧权限并记下来，之后可以逐条改回去。文件当前用户改不动时才会问你要管理员授权。"),
            symbol: "checkmark.shield",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task { await applyPermissions() }
                    } label: {
                        if isWorking {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(L10n.t("应用权限"), systemImage: "checkmark.shield")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(targetURL == nil || isWorking || octalProblem != nil || octalIncomplete)

                    Button {
                        Task { await revertLast() }
                    } label: {
                        Label(L10n.t("撤销上一次"), systemImage: "arrow.uturn.backward")
                    }
                    .controlSize(.regular)
                    .disabled(changes.isEmpty || isWorking)

                    Spacer(minLength: DS.Space.sm)
                }

                // 按钮变灰时要说清为什么 —— 只灰不说，用户只会觉得点了没反应。
                if targetURL == nil {
                    Text(L10n.t("先选一个路径，再点「应用权限」。"))
                        .caption2()
                } else if octalProblem != nil || octalIncomplete {
                    Text(L10n.t("八进制值还没填对，填好之后才能应用。"))
                        .caption2()
                }

                if let lastResult {
                    messageRow(lastResult, symbol: "checkmark.circle.fill", tone: DS.Tone.good)
                }
                if let lastError {
                    messageRow(lastError, symbol: "exclamationmark.triangle.fill", tone: DS.Tone.critical)
                }

                if changes.isEmpty {
                    EmptyStateView(
                        title: L10n.t("这一轮还没有改过任何东西"),
                        message: L10n.t("改过的权限会记在这里，随时可以改回去。"),
                        systemImage: "arrow.uturn.backward.circle"
                    )
                } else {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        ForEach(Array(changes.enumerated()), id: \.offset) { index, change in
                            changeRow(change, index: index)
                            if index != changes.count - 1 {
                                Divider()
                            }
                        }
                    }
                    .padding(DS.Space.sm)
                    .insetPanel(cornerRadius: DS.Radius.control)
                }
            }
        }
    }

    /// 撤销列表的一行：路径 + 旧值 → 新值 + 单独的撤销按钮。
    private func changeRow(_ change: ChmodChange, index: Int) -> some View {
        HStack(spacing: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text((change.path as NSString).lastPathComponent)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .lineLimit(1)
                Text(change.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            HStack(spacing: DS.Space.xs) {
                Text(ChmodService.modeText(change.previousMode))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Image(systemName: "arrow.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(ChmodService.modeText(change.newMode))
                    .font(.system(.caption, design: .monospaced).weight(.semibold))
            }

            if change.wasElevated {
                Tag(text: L10n.t("管理员授权"), color: DS.Tone.caution)
            }

            Spacer(minLength: DS.Space.sm)

            Button {
                Task { await revert(change, at: index) }
            } label: {
                Label(L10n.t("撤销"), systemImage: "arrow.uturn.backward")
            }
            .controlSize(.small)
            .disabled(isWorking)
        }
        .padding(.vertical, DS.Space.xxs)
    }

    /// 内联消息。颜色 + 图标 + 文字三重编码，不靠颜色单独区分。
    private func messageRow(_ text: String, symbol: String, tone: Color) -> some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Image(systemName: symbol)
                .foregroundStyle(tone)
                .font(.system(size: 11, weight: .semibold))
            Text(text)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    // MARK: - 同步

    /// 开关变了 → 八进制输入框跟着变。
    private func syncOctalFromSwitches() {
        // 用户正在输入框里打字时不要抢他的文本：输入框的内容能解析成
        // 当前这组开关，说明两边本来就一致，不用改。
        if let parsed = ChmodPermissions.fromOctal(octalText), parsed == permissions {
            return
        }
        octalText = permissions.octalString
        octalProblem = nil
        octalIncomplete = false
    }

    /// 八进制输入框变了 → 开关跟着变。
    private func applyOctalToSwitches(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = ChmodPermissions.fromOctal(trimmed) {
            octalProblem = nil
            octalIncomplete = false
            if parsed != permissions {
                permissions = parsed
            }
            return
        }
        // 空着、或者全是八进制数字但位数还不够（1~2 位）：用户还在打字，
        // 不当错误 —— 打字过程中一直闪红只会让人以为自己弄错了。
        let allOctalDigits = trimmed.allSatisfy { $0.isASCII && $0.isNumber && $0 != "8" && $0 != "9" }
        if allOctalDigits && trimmed.count < 3 {
            octalProblem = nil
            octalIncomplete = true
            return
        }
        octalIncomplete = false
        octalProblem = L10n.t("看不懂这个值。填三位八进制（755），或者带特殊位的四位（4755）。")
    }

    // MARK: - 操作

    private func choosePath() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = L10n.t("选一个要改权限的文件或目录")
        panel.prompt = L10n.t("选择")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        targetURL = url
        targetMode = ChmodService.readMode(at: url)
        lastResult = nil
        lastError = nil
    }

    private func applyPermissions() async {
        guard let targetURL else {
            lastError = L10n.t("先选一个路径。")
            return
        }
        let trimmed = octalText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = ChmodPermissions.fromOctal(trimmed) else {
            lastError = L10n.t("权限值填错了，没有改任何东西。")
            return
        }

        isWorking = true
        lastResult = nil
        lastError = nil
        defer { isWorking = false }

        do {
            let change = try await ChmodService.apply(mode: parsed.modeValue, to: targetURL)
            changes.insert(change, at: 0)
            targetMode = ChmodService.readMode(at: targetURL)
            lastResult = change.wasElevated
                ? L10n.f("已用管理员权限改了 {0}。", change.describe)
                : L10n.f("已改了 {0}。", change.describe)
            controller.appendLog("已修改权限：\(change.describe)")
        } catch {
            lastError = "\(error)"
            controller.appendLog("修改权限失败：\(error)", isError: true)
        }
    }

    /// 撤销最近一次改动。
    private func revertLast() async {
        guard !changes.isEmpty else { return }
        await revert(changes[0], at: 0)
    }

    /// 撤销指定的一条改动。撤销成功后只把这一条从列表里去掉。
    ///
    /// 按下标删而不是按内容删：同一个路径可能被改过两次，两条记录的值
    /// 完全一样 —— 按内容删会把两条都抹掉，用户就找不到第二条的记录了。
    private func revert(_ change: ChmodChange, at index: Int) async {
        isWorking = true
        lastResult = nil
        lastError = nil
        defer { isWorking = false }

        do {
            try await ChmodService.revert(change)
            if changes.indices.contains(index) {
                changes.remove(at: index)
            }
            if let targetURL {
                targetMode = ChmodService.readMode(at: targetURL)
            }
            lastResult = L10n.f("已撤销：{0}。", change.describe)
            controller.appendLog("已撤销权限改动：\(change.describe)")
        } catch {
            lastError = "\(error)"
            controller.appendLog("撤销权限失败：\(error)", isError: true)
        }
    }
}

// MARK: - 一行三开关

/// 一组权限（读 / 写 / 执行）。抽出来是因为三组长得一模一样，
/// 写在 body 里会重复三遍几乎相同的代码。
private struct ChmodTripletRow: View {

    let title: String
    @Binding var triplet: ChmodPermissions.Triplet

    var body: some View {
        HStack(spacing: DS.Space.md) {
            Text(title)
                .font(.body)
                .frame(width: 64, alignment: .leading)
            Toggle(L10n.t("读"), isOn: $triplet.read)
                .toggleStyle(.checkbox)
            Toggle(L10n.t("写"), isOn: $triplet.write)
                .toggleStyle(.checkbox)
            Toggle(L10n.t("执行"), isOn: $triplet.execute)
                .toggleStyle(.checkbox)
            Spacer(minLength: 0)
        }
    }
}
