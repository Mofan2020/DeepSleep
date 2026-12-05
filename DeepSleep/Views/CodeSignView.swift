//
//  CodeSignView.swift
//  Deep Sleep
//
//  代码签名工具页：看一个 .app / 可执行文件现在是什么签名状态，
//  以及在需要时重新签一次。
//
//  为什么单独做一页（而不是塞进别处）：
//    - 「提示已损坏」「无法验证开发者」「被 Gatekeeper 拦下」这几类问题，
//      十有八九出在签名上。用户能自己看一眼签名状态，比让人猜要快得多；
//    - 重签需要一整套参数（身份、强制覆盖、加固运行时、时间戳、权限文件），
//      放在终端里敲 codesign 容易漏参数，漏一个就签废。
//
//  与其它页面的对齐：
//    - 页面用 SectionCard 分块，根视图 .pageLayout()；
//    - 错误与结果用内联文字，不弹窗（用户要能一边看结果一边改参数）；
//    - 间距 / 圆角 / 颜色一律走 DS.*，不出现字面量。
//
//  一个刻意的取舍：
//    验证状态**只**来自 Security.framework（CodeSignService.inspect），
//    不解析 codesign 的输出 —— 输出格式不是稳定接口，
//    解析它迟早出错。codesign 的输出只在失败时原样摆给用户看。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct CodeSignView: View {

    // MARK: - 目标

    /// 当前选中的路径（.app 包或可执行文件）。
    @State private var targetPath: String = ""

    // MARK: - 验证

    /// 上一次检查的结果。
    @State private var report: CodeSignReport? = nil
    /// 检查过程中的提示 / 错误。
    @State private var inspectMessage: String? = nil
    @State private var inspectFailed: Bool = false
    @State private var isInspecting: Bool = false

    // MARK: - 签名

    /// 选中的身份（按指纹存）。空串 = ad-hoc。
    ///
    /// 为什么不再单独存一个「是否 ad-hoc」的布尔：
    /// 那样就有两个真相来源，一旦不同步（比如程序里改了身份却没改布尔），
    /// 用户看到选的是证书，实际签出来的是 ad-hoc —— 静默签错，很难发现。
    /// 现在 ad-hoc 就是「没选身份」这一种状态，只有一个来源。
    @State private var selectedIdentityID: String = ""

    @State private var force: Bool = false
    @State private var deep: Bool = false
    @State private var hardenedRuntime: Bool = false
    @State private var timestamp: CodeSignOptions.TimestampMode = .none
    @State private var generateEntitlementDer: Bool = false

    /// 权限文件（entitlements）与 requirement 文件的路径。
    @State private var entitlementsPath: String = ""
    @State private var requirementsPath: String = ""

    @State private var isSigning: Bool = false
    @State private var signMessage: String? = nil
    @State private var signFailed: Bool = false

    // MARK: - 身份

    /// 本机可用身份。
    @State private var identities: [CodeSignIdentity] = []

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            targetCard
            verifyCard
            signCard
            identitiesCard
        }
        .pageLayout()
        .task {
            reloadIdentities()
        }
    }

    // MARK: - 目标

    private var targetCard: some View {
        SectionCard(
            title: L10n.t("目标"),
            subtitle: L10n.t("选一个 .app 应用包或可执行文件。签名状态、证书链、权限都会显示在这里。"),
            symbol: "target",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        chooseTarget()
                    } label: {
                        Label(L10n.t("选择路径…"), systemImage: "folder")
                    }
                    .controlSize(.small)

                    if !targetPath.isEmpty {
                        Button {
                            Task { await inspect() }
                        } label: {
                            if isInspecting {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(L10n.t("重新检查"), systemImage: "arrow.clockwise")
                            }
                        }
                        .controlSize(.small)
                        .disabled(isInspecting || isSigning)
                    }

                    Spacer()
                }

                if targetPath.isEmpty {
                    Text(L10n.t("还没选文件。点「选择路径…」挑一个 .app 或可执行文件。"))
                        .caption2()
                } else {
                    Text(targetPath)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    // MARK: - 验证

    private var verifyCard: some View {
        SectionCard(
            title: L10n.t("验证"),
            subtitle: L10n.t("用系统自己的代码签名接口检查，不解析命令输出。未签名不是错误，会如实显示为「未签名」。"),
            symbol: "checkmark.shield",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task { await inspect() }
                    } label: {
                        if isInspecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(L10n.t("检查签名"), systemImage: "magnifyingglass")
                        }
                    }
                    .controlSize(.regular)
                    .buttonStyle(.borderedProminent)
                    .disabled(targetPath.isEmpty || isInspecting || isSigning)

                    if !targetPath.isEmpty && report == nil && !isInspecting {
                        Text(L10n.t("点「检查签名」看当前状态。"))
                            .caption2()
                    }

                    Spacer()
                }

                if let message = inspectMessage {
                    messageRow(message,
                               symbol: inspectFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                               tone: inspectFailed ? DS.Tone.critical : DS.Tone.good)
                }

                if let report {
                    reportView(report)
                }
            }
        }
    }

    /// 报告的展示。
    ///
    /// 用「颜色 + 文字」双编码：颜色只是辅助，文字才说清是什么状态。
    @ViewBuilder
    private func reportView(_ report: CodeSignReport) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {

            // 两个状态指标并排：一眼看出「签了没有」「签得对不对」。
            HStack(spacing: DS.Space.md) {
                MetricTile(
                    title: L10n.t("是否已签名"),
                    value: report.isSigned ? L10n.t("已签名") : L10n.t("未签名"),
                    status: report.statusDescription,
                    tint: report.isSigned ? DS.Tone.good : DS.Tone.idle,
                    symbol: report.isSigned ? "checkmark.seal.fill" : "seal"
                )
                MetricTile(
                    title: L10n.t("签名是否有效"),
                    value: report.isValid ? L10n.t("有效") : L10n.t("无效"),
                    status: report.isValid
                        ? L10n.t("校验通过")
                        : L10n.t("校验未通过"),
                    tint: report.isValid ? DS.Tone.good : DS.Tone.critical,
                    symbol: report.isValid ? "checkmark.circle.fill" : "xmark.circle.fill"
                )
            }

            if let error = report.errorMessage, !error.isEmpty {
                messageRow(L10n.f("失败原因：{0}", error),
                           symbol: "exclamationmark.triangle.fill",
                           tone: DS.Tone.critical)
            }

            // 标识符与团队。
            detailRow(title: L10n.t("标识符"), value: report.identifier)
            detailRow(title: L10n.t("团队标识符"), value: report.teamIdentifier)

            // 证书链：每张证书一行。
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                SubsectionHeader(title: L10n.t("证书链"),
                                 symbol: "checkmark.seal",
                                 accessory: report.certificateChain.isEmpty
                                     ? L10n.t("无（ad-hoc 签名没有证书）")
                                     : L10n.f("{0} 张证书", report.certificateChain.count))
                if report.certificateChain.isEmpty {
                    Text(L10n.t("ad-hoc 签名不绑定证书，所以没有证书链。"))
                        .caption2()
                } else {
                    ForEach(Array(report.certificateChain.enumerated()), id: \.offset) { index, name in
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                            Text(L10n.f("{0}.", index + 1))
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .frame(minWidth: DS.Space.xl, alignment: .trailing)
                            Text(name)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .padding(DS.Space.sm)
            .insetPanel(cornerRadius: DS.Radius.control)

            // entitlements：key: value 列表。
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                SubsectionHeader(title: L10n.t("权限（entitlements）"),
                                 symbol: "lock",
                                 accessory: report.entitlements.isEmpty
                                     ? L10n.t("无")
                                     : L10n.f("{0} 项", report.entitlements.count))
                if report.entitlements.isEmpty {
                    Text(L10n.t("这个签名里没有嵌权限。"))
                        .caption2()
                } else {
                    ForEach(report.entitlements.keys.sorted(), id: \.self) { key in
                        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
                            Text(key)
                                .font(.system(.caption, design: .monospaced))
                            Text(":")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Text(report.entitlements[key] ?? "")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .padding(DS.Space.sm)
            .insetPanel(cornerRadius: DS.Radius.control)

            // designated requirement。
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                SubsectionHeader(title: L10n.t("指定要求（designated requirement）"),
                                 symbol: "text.badge.checkmark")
                if report.designatedRequirement.isEmpty {
                    Text(L10n.t("没有读到指定要求（未签名或读不到时会是空的）。"))
                        .caption2()
                } else {
                    Text(report.designatedRequirement)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(DS.Space.sm)
            .insetPanel(cornerRadius: DS.Radius.control)
        }
    }

    /// 一行「标题 + 值」。值为空时写「—」，不留空白。
    @ViewBuilder
    private func detailRow(title: String, value: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Space.sm)
            Text(value?.isEmpty == false ? value! : "—")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    /// 内联消息。颜色 + 图标 + 文字三重编码。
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

    // MARK: - 签名

    private var signCard: some View {
        SectionCard(
            title: L10n.t("签名"),
            subtitle: L10n.t("用 /usr/bin/codesign 重新签名。签 .app 时包里的 helper、XPC、framework 会先签，再签外层 —— 顺序反了外层封印会让内层签名失效。"),
            symbol: "signature",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {

                // 身份。
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    SubsectionHeader(title: L10n.t("签名身份"))
                    // 只用**带私钥**的身份：没有私钥的签不了，
                    // 让它出现在可选列表里，用户选了、点了签名、然后失败 ——
                    // 那是把人往坑里带。没私钥的身份在下面的「本机可用身份」
                    // 卡里会如实列出来（带「无私钥」标记）。
                    Picker("", selection: $selectedIdentityID) {
                        Text(L10n.t("临时签名（ad-hoc，不绑定证书）")).tag("")
                        ForEach(signingCandidates) { identity in
                            Text(identity.displayName).tag(identity.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .disabled(isSigning)

                    if !isAdHoc {
                        if signingCandidates.isEmpty {
                            Text(L10n.t("本机钥匙串里没有带私钥的签名身份，先用临时签名，或者导入一张证书。"))
                                .font(.caption)
                                .foregroundStyle(DS.Tone.caution)
                        } else if let picked = selectedIdentity {
                            HStack(spacing: DS.Space.xs) {
                                Tag(text: L10n.t("带私钥"), color: DS.Tone.good)
                                if !picked.isValidForCodeSigning {
                                    // 证书链在信任校验上没过 —— 但 codesign 照样能用它签。
                                    Tag(text: L10n.t("证书链不受信任"), color: DS.Tone.caution)
                                }
                                Text(L10n.f("指纹 {0}", picked.id))
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                // 开关。
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    SubsectionHeader(title: L10n.t("选项"))
                    Toggle(L10n.t("强制覆盖已有签名（--force）"), isOn: $force)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(isSigning)
                    Toggle(L10n.t("递归签嵌套代码（--deep）"), isOn: $deep)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(isSigning)
                    Toggle(L10n.t("加固运行时（--options runtime）"), isOn: $hardenedRuntime)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(isSigning)
                    Toggle(L10n.t("生成 DER 形式的权限（--generate-entitlement-der）"), isOn: $generateEntitlementDer)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(isSigning)

                    // 时间戳三态。
                    Picker("", selection: $timestamp) {
                        ForEach(CodeSignOptions.TimestampMode.allCases) { mode in
                            Text(timestampLabel(mode)).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                    .disabled(isSigning)
                    HStack(spacing: DS.Space.xs) {
                        Text(L10n.t("时间戳"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(timestampLabel(timestamp))
                            .font(.caption.weight(.medium))
                    }
                }

                // 可选文件。
                filePickerRow(title: L10n.t("权限文件（entitlements）"),
                              path: $entitlementsPath,
                              placeholder: L10n.t("不指定就不带权限"))
                filePickerRow(title: L10n.t("Requirement 文件"),
                              path: $requirementsPath,
                              placeholder: L10n.t("不指定就由系统生成"))

                // 动作。
                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task { await sign() }
                    } label: {
                        if isSigning {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(L10n.t("签名"), systemImage: "signature")
                        }
                    }
                    .controlSize(.regular)
                    .buttonStyle(.borderedProminent)
                    .disabled(targetPath.isEmpty || isSigning || isInspecting)

                    Spacer()
                }

                if let message = signMessage {
                    messageRow(message,
                               symbol: signFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill",
                               tone: signFailed ? DS.Tone.critical : DS.Tone.good)
                }
            }
        }
    }

    /// 一个「标题 + 路径输入 + 选择按钮」的行。
    private func filePickerRow(title: String,
                               path: Binding<String>,
                               placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: DS.Space.sm) {
                TextField(placeholder, text: path)
                    .font(.system(.caption, design: .monospaced))
                    .textFieldStyle(.roundedBorder)
                    .disabled(isSigning)
                Button {
                    chooseFile(for: path)
                } label: {
                    Label(L10n.t("选择…"), systemImage: "doc")
                }
                .controlSize(.small)
                .disabled(isSigning)
            }
        }
    }

    // MARK: - 身份列表

    private var identitiesCard: some View {
        SectionCard(
            title: L10n.t("本机可用身份"),
            subtitle: L10n.t("钥匙串里能拿来签名的身份。没有私钥的证书不能签名，这里会标出来。"),
            symbol: "key",
            accent: .accentColor
        ) {
            if identities.isEmpty {
                EmptyStateView(
                    title: L10n.t("没有可用身份"),
                    message: L10n.t("钥匙串里没有代码签名身份。可以先用临时签名，或在「钥匙串访问」里导入一张证书。"),
                    systemImage: "key.slash"
                )
            } else {
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    ForEach(identities) { identity in
                        identityRow(identity)
                        if identity.id != identities.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func identityRow(_ identity: CodeSignIdentity) -> some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(identity.commonName.isEmpty ? identity.id : identity.commonName)
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(identity.id)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Spacer(minLength: DS.Space.sm)

            VStack(alignment: .trailing, spacing: DS.Space.xxs) {
                HStack(spacing: DS.Space.xs) {
                    Tag(text: identity.hasPrivateKey ? L10n.t("带私钥") : L10n.t("无私钥"),
                        color: identity.hasPrivateKey ? DS.Tone.good : DS.Tone.idle)
                    Tag(text: identity.isValidForCodeSigning ? L10n.t("可用于签名") : L10n.t("证书链不受信任"),
                        color: identity.isValidForCodeSigning ? DS.Tone.good : DS.Tone.caution)
                }
                if !identity.hasPrivateKey {
                    Text(L10n.t("没有私钥，签不了。"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, DS.Space.xxs)
    }

    // MARK: - 派生

    /// 当前选中的身份。
    private var selectedIdentity: CodeSignIdentity? {
        identities.first { $0.id == selectedIdentityID }
    }

    // MARK: - 操作

    /// 选目标文件。
    ///
    /// 用 NSOpenPanel 而不是 fileImporter：这里要能选 .app **包**，
    /// 也可能要选没有扩展名的可执行文件，fileImporter 的类型过滤
    /// 在这种场景下会把很多该选的东西挡掉。
    private func chooseTarget() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = true
        // .app 是「包」：不把它当目录，用户才能直接选中它而不是进包里面。
        panel.treatsFilePackagesAsDirectories = false
        panel.message = L10n.t("选一个 .app 应用包或可执行文件")
        panel.prompt = L10n.t("选择")

        guard panel.runModal() == .OK, let url = panel.url else { return }

        targetPath = url.resolvingSymlinksInPath().path
        // 换了目标，上一次的结果就不作数了 —— 清掉，免得看着旧结果误判。
        report = nil
        inspectMessage = nil
        signMessage = nil
    }

    /// 选一个权限 / requirement 文件。
    private func chooseFile(for binding: Binding<String>) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = true
        panel.message = L10n.t("选一个文件")
        panel.prompt = L10n.t("选择")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        binding.wrappedValue = url.path
    }

    /// 检查签名。
    private func inspect() async {
        let path = targetPath
        guard !path.isEmpty else {
            inspectMessage = L10n.t("先选一个文件再检查。")
            inspectFailed = true
            return
        }

        isInspecting = true
        defer { isInspecting = false }

        // 检查要走 Security.framework，放后台线程做，别卡住界面。
        let result = await Task.detached(priority: .userInitiated) {
            CodeSignService.inspect(path: path)
        }.value

        report = result
        if let error = result.errorMessage, !error.isEmpty {
            inspectMessage = L10n.f("检查完成，但有问题：{0}", error)
            inspectFailed = true
        } else {
            inspectMessage = L10n.f("检查完成：{0}", result.statusDescription)
            inspectFailed = !result.isSigned
        }
    }

    /// 执行签名。
    private func sign() async {
        let path = targetPath
        guard !path.isEmpty else {
            signMessage = L10n.t("先选一个文件再签名。")
            signFailed = true
            return
        }

        isSigning = true
        defer { isSigning = false }
        signMessage = nil

        var options = CodeSignOptions()
        options.force = force
        options.deep = deep
        options.hardenedRuntime = hardenedRuntime
        options.timestamp = timestamp
        options.generateEntitlementDer = generateEntitlementDer
        options.preserveMetadata = false
        options.adHoc = isAdHoc
        options.entitlementsPath = entitlementsPath.isEmpty ? nil : entitlementsPath
        options.requirementsPath = requirementsPath.isEmpty ? nil : requirementsPath

        let identity = isAdHoc ? nil : selectedIdentity?.id

        do {
            // .app 包要走「从里往外」的顺序：包里的 helper / XPC / framework
            // 先签，外层最后签。顺序反了外层封印会让内层签名作废。
            let result: CodeSignReport
            if isBundle(path) {
                result = try await CodeSignService.signBundle(
                    path: path,
                    identity: identity,
                    options: options
                )
            } else {
                result = try await CodeSignService.sign(
                    path: path,
                    identity: identity,
                    options: options
                )
            }
            report = result
            signFailed = !result.isValid
            signMessage = result.isValid
                ? L10n.f("签名完成：{0}", result.statusDescription)
                : L10n.f("签名命令跑完了，但结果不对：{0}", result.statusDescription)
        } catch {
            signFailed = true
            signMessage = L10n.f("签名失败：{0}", "\(error)")
        }
    }

    /// 刷新身份列表。
    private func reloadIdentities() {
        identities = CodeSignService.availableIdentities()
        // 选中的身份如果已经不在列表里（比如换了钥匙串），把它退回 ad-hoc。
        if !selectedIdentityID.isEmpty && !identities.contains(where: { $0.id == selectedIdentityID }) {
            selectedIdentityID = ""
        }
    }

    /// 是否用 ad-hoc 签名 —— 就是「没选具体身份」。
    private var isAdHoc: Bool { selectedIdentityID.isEmpty }

    /// 能真正拿去签名的身份（必须有私钥）。
    private var signingCandidates: [CodeSignIdentity] {
        identities.filter { $0.hasPrivateKey }
    }

    /// 选中的东西是不是一个 bundle（.app / .framework / .xpc 之类）。
    ///
    /// 判据是「有没有 Contents 目录」—— 不靠扩展名：
    /// 扩展名能改名，目录结构改不了。
    private func isBundle(_ path: String) -> Bool {
        var isDir: ObjCBool = false
        let contents = (path as NSString).appendingPathComponent("Contents")
        return FileManager.default.fileExists(atPath: contents, isDirectory: &isDir) && isDir.boolValue
    }

    /// 时间戳三态的中文说明。
    private func timestampLabel(_ mode: CodeSignOptions.TimestampMode) -> String {
        switch mode {
        case .none:
            return L10n.t("不加时间戳")
        case .secure:
            return L10n.t("安全时间戳（--timestamp）")
        case .noneExplicit:
            return L10n.t("明确不加时间戳（--timestamp=none）")
        }
    }
}
