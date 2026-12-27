//
//  SignatureView.swift
//  Deep Sleep
//
//  签名管理：把原来的「代码签名」工具扩展成多分区页面。
//  分区：代码签名（复用 CodeSignView）、签名身份、文档签名、邮件签名、验签。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

private enum SignatureSection: String, CaseIterable, Identifiable {
    case codeSign
    case identities
    case document
    case mail
    case verify

    var id: String { rawValue }

    var title: String {
        switch self {
        case .codeSign:   return L10n.t("代码签名")
        case .identities: return L10n.t("签名身份")
        case .document:   return L10n.t("文档签名")
        case .mail:       return L10n.t("邮件签名")
        case .verify:     return L10n.t("验签")
        }
    }

    var symbol: String {
        switch self {
        case .codeSign:   return "checkmark.seal"
        case .identities: return "person.badge.key"
        case .document:   return "doc.badge.plus"
        case .mail:       return "envelope.badge.shield.half.filled"
        case .verify:     return "checkmark.seal.fill"
        }
    }
}

struct SignatureManagementView: View {

    @StateObject private var signatures = SignatureService.shared
    @State private var section: SignatureSection = .codeSign

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            Picker("", selection: $section) {
                ForEach(SignatureSection.allCases) { item in
                    Label(item.title, systemImage: item.symbol).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding(.horizontal, DS.Space.xl)
            .padding(.top, DS.Space.lg)

            switch section {
            case .codeSign:
                CodeSignView()
            case .identities:
                IdentitySection()
                    .environmentObject(signatures)
            case .document:
                DocumentSignSection()
                    .environmentObject(signatures)
            case .mail:
                MailSignSection()
                    .environmentObject(signatures)
            case .verify:
                VerifySection()
                    .environmentObject(signatures)
            }
        }
        .task { signatures.refreshIdentities() }
    }
}

// MARK: - 签名身份

private struct IdentitySection: View {

    @EnvironmentObject private var signatures: SignatureService
    @State private var p12Path = ""
    @State private var password = ""
    @State private var importMessage: String?
    @State private var importFailed = false
    @State private var importing = false
    @State private var detailIdentity: SignatureIdentity?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            SectionCard(
                title: L10n.t("签名身份"),
                subtitle: L10n.t("来自登录钥匙串里带私钥的证书（SecIdentity）。文档签名、邮件签名与验签共用这张列表。"),
                symbol: "person.badge.key",
                accessory: AnyView(
                    Button {
                        signatures.refreshIdentities()
                    } label: {
                        Label(L10n.t("刷新"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                )
            ) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    if signatures.identities.isEmpty {
                        Text(L10n.t("钥匙串里没有可用的签名身份。可以在下面导入 .p12（含证书与私钥），或在「证书中心」签发邮件 / 文档证书后导出再导入。"))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        ForEach(signatures.identities) { identity in
                            HStack(alignment: .top, spacing: DS.Space.sm) {
                                Image(systemName: "signature")
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 22)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(identity.commonName)
                                        .font(.callout.weight(.medium))
                                    if !identity.email.isEmpty {
                                        Text(identity.email)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(identitySummary(identity))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .textSelection(.enabled)
                                }
                                Spacer()
                                Button {
                                    detailIdentity = identity
                                } label: {
                                    Label(L10n.t("详细信息"), systemImage: "info.circle")
                                }
                                .controlSize(.mini)
                            }
                        }
                    }
                }
            }

            SectionCard(
                title: L10n.t("导入 .p12 / .pfx"),
                subtitle: L10n.t("导入后身份进入登录钥匙串，私钥不会导出到其他位置。"),
                symbol: "square.and.arrow.down"
            ) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack(spacing: DS.Space.sm) {
                        TextField(L10n.t(".p12 文件路径"), text: $p12Path)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.t("选择文件…")) {
                            if let url = chooseOpenFile(types: [UTType(filenameExtension: "p12") ?? .data,
                                                               UTType(filenameExtension: "pfx") ?? .data]) {
                                p12Path = url.path
                            }
                        }
                        .controlSize(.small)
                    }
                    SecureField(L10n.t("P12 密码"), text: $password)
                        .textFieldStyle(.roundedBorder)
                    HStack(spacing: DS.Space.sm) {
                        Button {
                            Task { await importP12() }
                        } label: {
                            if importing {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(L10n.t("导入身份"), systemImage: "key.fill")
                            }
                        }
                        .disabled(importing || p12Path.isEmpty || password.isEmpty)
                        if let importMessage {
                            Text(importMessage)
                                .font(.caption)
                                .foregroundStyle(importFailed ? .red : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                }
            }
        }
        .pageLayout()
        .sheet(item: $detailIdentity) { identity in
            CertificateDetailSheet(
                title: identity.commonName,
                subtitle: L10n.t("签名身份（SecIdentity）的证书详细信息"),
                info: CertificateInspector.inspect(certificateData: identity.certificateData),
                extras: [
                    CertificateDetailExtra(label: L10n.t("用途"), value: L10n.t("文档签名 / 邮件签名 / 验签")),
                    CertificateDetailExtra(label: L10n.t("指纹（SHA-256 摘要）"), value: identity.id),
                    CertificateDetailExtra(label: L10n.t("组织"), value: identity.organization.isEmpty ? "—" : identity.organization),
                    CertificateDetailExtra(label: L10n.t("邮箱"), value: identity.email.isEmpty ? "—" : identity.email),
                    CertificateDetailExtra(label: L10n.t("到期时间"), value: identity.notAfter.map { CertificateDateFormatter.string($0) } ?? "—"),
                ])
        }
    }

    private func identitySummary(_ identity: SignatureIdentity) -> String {
        var parts: [String] = []
        if !identity.organization.isEmpty { parts.append(identity.organization) }
        if let expiry = identity.notAfter {
            parts.append(L10n.f("有效期至 {0}", expiry.formatted(date: .abbreviated, time: .omitted)))
        }
        if let info = CertificateInspector.inspect(certificateData: identity.certificateData),
           !info.serial.isEmpty {
            parts.append(L10n.f("序列号 {0}", info.serial))
        }
        parts.append(L10n.f("SHA-256 {0}…", String(identity.id.prefix(16))))
        return parts.joined(separator: " · ")
    }

    private func importP12() async {
        importing = true
        defer { importing = false }
        do {
            let url = URL(fileURLWithPath: p12Path)
            let imported = try signatures.importPKCS12(url: url, password: password)
            importFailed = false
            importMessage = L10n.f("已导入：{0}（{1}）", imported.commonName, String(imported.id.prefix(12)))
            password = ""
        } catch {
            importFailed = true
            importMessage = error.localizedDescription
        }
    }
}

// MARK: - 文档签名

private struct DocumentSignSection: View {

    @EnvironmentObject private var signatures: SignatureService
    @State private var filePath = ""
    @State private var identityID = ""
    @State private var detached = true
    @State private var message: String?
    @State private var failed = false
    @State private var outputURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            SectionCard(
                title: L10n.t("文档签名"),
                subtitle: L10n.t("对任意文件生成 CMS 签名。分离式输出 .p7s（签名与原文分开保存，可用同一页的验签核对原文）；封装式输出 .p7m（签名里嵌着原文）。"),
                symbol: "doc.badge.plus"
            ) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    identityPicker(identityID: $identityID, signatures: signatures)
                    HStack(spacing: DS.Space.sm) {
                        TextField(L10n.t("要签名的文件"), text: $filePath)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.t("选择文件…")) {
                            if let url = chooseOpenFile(types: [.item]) { filePath = url.path }
                        }
                        .controlSize(.small)
                    }
                    Picker("", selection: $detached) {
                        Text(L10n.t("分离式 (.p7s)")).tag(true)
                        Text(L10n.t("封装式 (.p7m)")).tag(false)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360)
                    HStack(spacing: DS.Space.sm) {
                        Button {
                            Task { await signDocument() }
                        } label: {
                            Label(L10n.t("签名"), systemImage: "signature")
                        }
                        .disabled(identityID.isEmpty || filePath.isEmpty)
                        if let message {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(failed ? .red : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if let outputURL {
                            Button(L10n.t("在 Finder 中显示")) {
                                NSWorkspace.shared.activateFileViewerSelecting([outputURL])
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .pageLayout()
    }

    private func signDocument() async {
        guard !identityID.isEmpty else {
            failed = true; message = L10n.t("请先选择签名身份"); return
        }
        do {
            let url = URL(fileURLWithPath: filePath)
            let output = try signatures.signFile(url: url, identityID: identityID, detached: detached)
            outputURL = output
            failed = false
            message = L10n.f("已写出：{0}", output.path)
        } catch {
            outputURL = nil
            failed = true
            message = error.localizedDescription
        }
    }
}

// MARK: - 邮件签名

private struct MailSignSection: View {

    @EnvironmentObject private var signatures: SignatureService
    @State private var identityID = ""
    @State private var from = ""
    @State private var to = ""
    @State private var subject = ""
    @State private var bodyText = ""
    @State private var message: String?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            SectionCard(
                title: L10n.t("邮件签名"),
                subtitle: L10n.t("生成一封 multipart/signed 的 S/MIME 邮件（.eml），可直接交给邮件客户端发送；正文原文与签名绑在一起。"),
                symbol: "envelope.badge.shield.half.filled"
            ) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    identityPicker(identityID: $identityID, signatures: signatures)
                    HStack(spacing: DS.Space.sm) {
                        TextField(L10n.t("发件人（From）"), text: $from)
                            .textFieldStyle(.roundedBorder)
                        TextField(L10n.t("收件人（To）"), text: $to)
                            .textFieldStyle(.roundedBorder)
                    }
                    TextField(L10n.t("主题（Subject）"), text: $subject)
                        .textFieldStyle(.roundedBorder)
                    TextEditor(text: $bodyText)
                        .font(.body)
                        .frame(minHeight: 160)
                        .padding(4)
                        .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .fill(Color.primary.opacity(0.04)))
                    HStack(spacing: DS.Space.sm) {
                        Button {
                            Task { await exportSignedMail() }
                        } label: {
                            Label(L10n.t("生成已签名邮件…"), systemImage: "envelope.badge.plus")
                        }
                        .disabled(identityID.isEmpty || bodyText.isEmpty)
                        if let message {
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(failed ? .red : .secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                    }
                }
            }
        }
        .pageLayout()
    }

    private func exportSignedMail() async {
        guard let destination = chooseSaveFile(defaultName: "signed-mail.eml",
                                              fileExtension: "eml") else { return }
        do {
            let data = try signatures.signMail(body: bodyText, subject: subject,
                                               from: from, to: to, identityID: identityID)
            try data.write(to: destination, options: .atomic)
            failed = false
            message = L10n.f("已写出：{0}", destination.path)
        } catch {
            failed = true
            message = error.localizedDescription
        }
    }
}

// MARK: - 验签

private struct VerifySection: View {

    @EnvironmentObject private var signatures: SignatureService
    @State private var signaturePath = ""
    @State private var contentPath = ""
    @State private var message: String?
    @State private var failed = false
    @State private var result: SignatureVerifyResult?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            SectionCard(
                title: L10n.t("验证签名"),
                subtitle: L10n.t("选择 .p7s 或 .p7m 文件。分离式签名（.p7s）还要选原文件，封装式签名（.p7m）不需要。"),
                symbol: "checkmark.seal.fill"
            ) {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    HStack(spacing: DS.Space.sm) {
                        TextField(L10n.t("签名文件"), text: $signaturePath)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.t("选择文件…")) {
                            if let url = chooseOpenFile(types: [.data]) { signaturePath = url.path }
                        }
                        .controlSize(.small)
                    }
                    HStack(spacing: DS.Space.sm) {
                        TextField(L10n.t("原文件（仅分离式签名需要）"), text: $contentPath)
                            .textFieldStyle(.roundedBorder)
                        Button(L10n.t("选择文件…")) {
                            if let url = chooseOpenFile(types: [.item]) { contentPath = url.path }
                        }
                        .controlSize(.small)
                    }
                    Button {
                        Task { await verify() }
                    } label: {
                        Label(L10n.t("验签"), systemImage: "checkmark.shield")
                    }
                    .disabled(signaturePath.isEmpty)
                    if let message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(failed ? .red : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if let result {
                SectionCard(
                    title: L10n.t("验签结果"),
                    subtitle: result.detail,
                    symbol: result.isValid ? "checkmark.seal.fill" : "exclamationmark.triangle"
                ) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        HStack(spacing: DS.Space.sm) {
                            StatusPill(text: result.isValid ? L10n.t("签名有效") : L10n.t("签名无效"),
                                       isActive: result.isValid,
                                       color: result.isValid ? .green : .red)
                            StatusPill(text: result.isTrusted ? L10n.t("证书受信任") : L10n.t("证书未受信任"),
                                       isActive: result.isTrusted,
                                       color: result.isTrusted ? .green : .orange)
                        }
                        Text(L10n.f("签名者：{0}", result.signerName))
                            .font(.callout)
                        if let email = result.email, !email.isEmpty {
                            Text(L10n.f("邮箱：{0}", email))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .pageLayout()
    }

    private func verify() async {
        do {
            let sig = URL(fileURLWithPath: signaturePath)
            let content = contentPath.isEmpty ? nil : URL(fileURLWithPath: contentPath)
            let output = try signatures.verify(signatureURL: sig, contentURL: content)
            result = output
            failed = !output.isValid
            message = output.detail
        } catch {
            result = nil
            failed = true
            message = error.localizedDescription
        }
    }
}

// MARK: - 公用

@MainActor
@ViewBuilder
private func identityPicker(identityID: Binding<String>, signatures: SignatureService) -> some View {
    HStack(spacing: DS.Space.sm) {
        Text(L10n.t("签名身份"))
            .font(.callout)
        Picker("", selection: identityID) {
            Text(L10n.t("请选择身份")).tag("")
            ForEach(signatures.identities) { identity in
                Text(identityPickLabel(identity)).tag(identity.id)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 320)
    }
}

private func identityPickLabel(_ identity: SignatureIdentity) -> String {
    var parts = [identity.commonName]
    if !identity.email.isEmpty { parts.append(identity.email) }
    if let info = CertificateInspector.inspect(certificateData: identity.certificateData),
       !info.serial.isEmpty {
        parts.append(String(info.serial.suffix(8)))
    } else {
        parts.append(String(identity.id.prefix(8)))
    }
    return parts.joined(separator: " · ")
}

private func chooseOpenFile(types: [UTType]) -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = types
    return panel.runModal() == .OK ? panel.url : nil
}

private func chooseSaveFile(defaultName: String, fileExtension: String) -> URL? {
    let panel = NSSavePanel()
    panel.nameFieldStringValue = defaultName
    panel.allowedContentTypes = [UTType(filenameExtension: fileExtension) ?? .data]
    return panel.runModal() == .OK ? panel.url : nil
}
