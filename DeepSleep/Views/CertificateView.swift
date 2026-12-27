//
//  CertificateView.swift
//  Deep Sleep
//
//  「证书中心」工具页：一键生成自签 CA 并写入系统信任、签发四种用途的证书
//  （电邮 / 文档 / 代码 / SSL）、自定义证书详情、续期设置与自动续期、
//  导出（含私钥）、全部备份与恢复、导入已有的自签 CA 继续管理。
//
//  视图不直接碰 Security / 钥匙串 / 文件系统存档：全部走 `CertificateService`。
//  私钥只在导出与备份时从钥匙串取出，界面不显示；备份文件含未加密私钥，保存前明确提示。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - 草稿

struct CertificateAuthorityDraft: Identifiable {
    let id = UUID()
    var editingID: UUID?
    var name: String = L10n.t("Deep Sleep 自签 CA")
    var commonName: String = "Deep Sleep Local CA"
    var organization: String = "Deep Sleep"
    var organizationalUnit: String = "Certificates"
    var country: String = "CN"
    var emailAddress: String = ""
    var keyAlgorithm: CertificateKeyAlgorithm = .rsa2048
    var validityDays: String = "3650"
    var renewBeforeDays: String = "30"
    var autoRenew: Bool = true
    var trustScope: CertificateTrustScope = .automatic
}

struct CertificateDraft: Identifiable {
    let id = UUID()
    var editingID: UUID?
    var caID: UUID
    var name: String = ""
    var purpose: CertificatePurpose = .tlsServer
    var commonName: String = ""
    var organization: String = ""
    var organizationalUnit: String = ""
    var country: String = "CN"
    var emailAddress: String = ""
    var sanDNSText: String = ""
    var sanIPText: String = ""
    var sanEmailText: String = ""
    var validityDays: String = "365"
    var renewBeforeDays: String = "30"
    var autoRenew: Bool = true
}

private func describeCertificateError(_ error: Error) -> String {
    if let certificateError = error as? CertificateError {
        if case .validation(let issues) = certificateError {
            return issues.joined(separator: "\n")
        }
        return certificateError.errorDescription ?? certificateError.localizedDescription
    }
    return error.localizedDescription
}

private let certificateDateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale.current
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter
}()

private func certificateDateText(_ date: Date) -> String {
    certificateDateFormatter.string(from: date)
}

/// CA 菜单项的标题：带上有效期；不可签发时把原因放在括号里。
private func signingAuthorityMenuTitle(_ authority: CertificateAuthority, reason: String?) -> String {
    let validity = L10n.f("有效期至 {0}", certificateDateText(authority.notAfter))
    let base = "\(authority.displayName) · \(validity)"
    if let reason { return "\(base)（\(reason)）" }
    return base
}

private func sanitizedFileComponent(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
    let cleaned = trimmed.components(separatedBy: invalid).joined(separator: "-")
    return cleaned.isEmpty ? "certificate" : cleaned
}

// MARK: - 页面

struct CertificateView: View {

    @ObservedObject private var service = CertificateService.shared

    @State private var authorityDraft: CertificateAuthorityDraft?
    @State private var certificateDraft: CertificateDraft?
    @State private var pendingAuthorityDelete: TlDeleteRequest?
    @State private var pendingCertificateDelete: TlDeleteRequest?
    @State private var localError: String?
    @State private var notice: String?
    @State private var isCreatingDefault = false
    @State private var isImporting = false
    @State private var detailTarget: CertificateDetailTarget?

    struct CertificateDetailTarget: Identifiable {
        let id = UUID()
        let title: String
        let subtitle: String
        let info: CertificateDetailedInfo?
        let extras: [CertificateDetailExtra]
        let pem: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            overviewCard
            authoritiesCard
            certificatesCard
            Spacer(minLength: 0)
        }
        .pageLayout()
        .task {
            service.start()
            service.refreshTrustStatuses()
        }
        .sheet(item: $authorityDraft) { draft in
            CertificateAuthorityEditorView(service: service, draft: draft) { message in
                authorityDraft = nil
                if let message {
                    notice = message
                    localError = nil
                }
            }
        }
        .sheet(item: $certificateDraft) { draft in
            CertificateEditorView(service: service, draft: draft) { message in
                certificateDraft = nil
                if let message {
                    notice = message
                    localError = nil
                }
            }
        }
        .sheet(item: $detailTarget) { target in
            CertificateDetailSheet(title: target.title,
                                   subtitle: target.subtitle,
                                   info: target.info,
                                   extras: target.extras,
                                   fallbackPEM: target.pem)
        }
    }

    // MARK: - 概览

    private var overviewCard: some View {
        SectionCard(
            title: L10n.t("证书中心"),
            subtitle: L10n.t("自签 CA、系统信任，签发并管理电邮、文档、代码与 SSL 证书"),
            symbol: "checkmark.seal.fill",
            accent: DS.Tone.good,
            accessory: AnyView(overviewAccessory)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.md) {
                    StatusPill(text: service.isRunning ? L10n.t("自动续期运行中") : L10n.t("自动续期未运行"),
                               isActive: service.isRunning,
                               color: service.isRunning ? DS.Tone.good : DS.Tone.idle)
                    Text(L10n.f("{0} 个 CA · {1} 张证书", service.authorities.count, service.certificates.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    let now = Date()
                    let expiring = service.certificates.filter { $0.isExpiring(now: now) }.count
                        + service.authorities.filter { $0.isExpiring(now: now) }.count
                    let expired = service.certificates.filter { $0.isExpired(now: now) }.count
                        + service.authorities.filter { $0.isExpired(now: now) }.count
                    if expired > 0 {
                        StatusPill(text: L10n.f("已过期 {0}", expired), isActive: true, color: DS.Tone.critical)
                    }
                    if expiring > 0 {
                        StatusPill(text: L10n.f("即将过期 {0}", expiring), isActive: true, color: DS.Tone.caution)
                    }
                    Spacer(minLength: DS.Space.sm)
                }

                if let warning = service.lastTrustWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.Tone.caution)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = service.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let localError {
                    HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                        Label(localError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(L10n.t("清除")) { self.localError = nil }
                            .controlSize(.mini)
                    }
                }
                if let notice {
                    Label(notice, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.Tone.good)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(L10n.t("私钥只保存在 macOS 钥匙串，不写入配置文件也不进日志。系统级信任会弹出管理员授权；取消或失败时自动使用当前用户信任并在上方提示。"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var overviewAccessory: some View {
        HStack(spacing: DS.Space.sm) {
            Button {
                createDefaultAuthority()
            } label: {
                if isCreatingDefault {
                    ProgressView().controlSize(.mini)
                } else {
                    Label(L10n.t("一键生成 CA 并信任"), systemImage: "wand.and.stars")
                        .font(.caption)
                }
            }
            .disabled(isCreatingDefault || isImporting)
            .help(L10n.t("用默认详情生成自签 CA 并自动写入信任"))

            Button {
                importFiles()
            } label: {
                if isImporting {
                    ProgressView().controlSize(.mini)
                } else {
                    Label(L10n.t("导入"), systemImage: "square.and.arrow.down")
                        .font(.caption)
                }
            }
            .disabled(isCreatingDefault || isImporting)
            .help(L10n.t("导入自签 CA 的证书与私钥，或之前的备份文件"))

            Menu {
                Button {
                    service.refreshTrustStatuses()
                    notice = L10n.t("已重新读取信任状态。")
                    localError = nil
                } label: {
                    Label(L10n.t("刷新信任状态"), systemImage: "arrow.clockwise")
                }
                Divider()
                Button {
                    exportBackup()
                } label: {
                    Label(L10n.t("导出全部备份（含私钥）"), systemImage: "externaldrive")
                }
            } label: {
                Label(L10n.t("更多"), systemImage: "ellipsis.circle")
                    .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(isCreatingDefault || isImporting)
        }
    }

    // MARK: - 自签 CA

    private var authoritiesCard: some View {
        SectionCard(
            title: L10n.t("自签 CA 证书"),
            subtitle: L10n.t("用于签发本机证书的根证书；可自定义主题、密钥算法、有效期与续期时间"),
            symbol: "building.columns.fill",
            accent: DS.Tone.info,
            accessory: AnyView(
                Button {
                    authorityDraft = CertificateAuthorityDraft()
                } label: {
                    Label(L10n.t("自定义创建"), systemImage: "plus")
                        .font(.caption)
                }
                .disabled(isCreatingDefault)
            )
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if service.authorities.isEmpty {
                    Text(L10n.t("还没有自签 CA。点右上角「一键生成 CA 并信任」立即开始，或者「自定义创建」填写主题、算法与有效期。生成后可用它签发下方各类证书。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(service.authorities) { authority in
                        authorityRow(authority)
                        if authority.id != service.authorities.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
        .deleteConfirmation($pendingAuthorityDelete)
    }

    private func authorityRow(_ authority: CertificateAuthority) -> some View {
        let status = service.trustStatus(for: authority.id)
        let now = Date()
        let expired = authority.isExpired(now: now)
        let expiring = authority.isExpiring(now: now)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(DS.Tone.good)
                Text(authority.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                if authority.isImported {
                    Tag(text: L10n.t("导入"), color: DS.Tone.info)
                }
                Tag(text: authority.keyAlgorithm.title, color: DS.Tone.idle)
                trustTags(status)
                Spacer(minLength: DS.Space.sm)
            }

            Text(authority.subject.summaryLine)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DS.Space.sm) {
                Text(expired
                     ? L10n.f("已于 {0} 过期", certificateDateText(authority.notAfter))
                     : L10n.f("有效期至 {0}（剩余 {1} 天）", certificateDateText(authority.notAfter), authority.daysRemaining(now: now)))
                    .font(.caption2)
                    .foregroundStyle(expired ? DS.Tone.critical : (expiring ? DS.Tone.caution : Color.secondary))
                Text(L10n.f("续期提前 {0} 天", authority.renewBeforeDays))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if authority.autoRenew {
                    Tag(text: L10n.t("自动续期"), color: DS.Tone.good)
                } else {
                    Tag(text: L10n.t("手动续期"), color: DS.Tone.idle)
                }
                if authority.renewalCount > 0 {
                    Text(L10n.f("已续期 {0} 次", authority.renewalCount))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: DS.Space.sm) {
                Text(L10n.f("序列号 {0}…", String(authority.serialHex.prefix(16))))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                Text("SKI \(String(authority.subjectKeyIdentifierHex.prefix(16)))…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            if let error = authority.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.critical)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DS.Space.sm) {
                let signingReason = service.signingUnavailableReason(for: authority)
                Button(L10n.t("详细信息")) {
                    openAuthorityDetails(authority)
                }
                .controlSize(.small)
                Button(L10n.t("签发证书")) {
                    startNewCertificate(caID: authority.id)
                }
                .controlSize(.small)
                .disabled(signingReason != nil)
                .help(signingReason ?? L10n.t("用这张 CA 签发新证书"))

                Button(L10n.t("续期")) {
                    renewAuthority(authority)
                }
                .controlSize(.small)

                Button(L10n.t("编辑")) {
                    authorityDraft = draftForEditing(authority)
                }
                .controlSize(.small)

                Menu {
                    trustMenu(authority: authority, status: status)
                    Divider()
                    Button {
                        exportAuthority(authority)
                    } label: {
                        Label(L10n.t("导出 ZIP（含私钥与 CA）"), systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button(role: .destructive) {
                        requestAuthorityDelete(authority)
                    } label: {
                        Label(L10n.t("删除 CA"), systemImage: "trash")
                    }
                } label: {
                    Text(L10n.t("更多"))
                }
                .controlSize(.small)
                .fixedSize()

                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 2)
    }

    private func openAuthorityDetails(_ authority: CertificateAuthority) {
        let status = service.trustStatus(for: authority.id)
        let info = CertificateInspector.inspect(pem: authority.certificatePEM)
        let now = Date()
        var extras: [CertificateDetailExtra] = [
            CertificateDetailExtra(label: L10n.t("类型"), value: L10n.t("自签 CA")),
            CertificateDetailExtra(label: L10n.t("算法"), value: authority.keyAlgorithm.title),
            CertificateDetailExtra(label: L10n.t("私钥"), value: service.isSigningAvailable(authority, at: now)
                ? L10n.t("可用（已保存在钥匙串）")
                : (service.signingUnavailableReason(for: authority, at: now) ?? L10n.t("不可用"))),
            CertificateDetailExtra(label: L10n.t("信任状态"), value: trustSummaryText(status)),
            CertificateDetailExtra(label: L10n.t("续期"), value: authority.autoRenew
                ? L10n.f("自动续期（提前 {0} 天）", authority.renewBeforeDays)
                : L10n.f("手动续期（提前 {0} 天）", authority.renewBeforeDays)),
            CertificateDetailExtra(label: L10n.t("剩余天数"), value: L10n.f("{0} 天", authority.daysRemaining(now: now))),
        ]
        if let error = authority.lastError {
            extras.append(CertificateDetailExtra(label: L10n.t("最近错误"), value: error))
        }
        detailTarget = CertificateDetailTarget(
            title: authority.displayName,
            subtitle: L10n.t("自签 CA 的证书详细信息"),
            info: info,
            extras: extras,
            pem: authority.certificatePEM)
    }

    private func openCertificateDetails(_ certificate: ManagedCertificate) {
        let info = CertificateInspector.inspect(pem: certificate.certificatePEM)
        let authority = service.authorities.first(where: { $0.id == certificate.caID })
        let now = Date()
        var extras: [CertificateDetailExtra] = [
            CertificateDetailExtra(label: L10n.t("用途"), value: certificate.purpose.title),
            CertificateDetailExtra(label: L10n.t("签发 CA"), value: authority?.displayName ?? L10n.t("CA 已删除")),
            CertificateDetailExtra(label: L10n.t("私钥"), value: {
                if let authority {
                    let reason = service.signingUnavailableReason(for: authority, at: now)
                    return reason ?? L10n.t("可用（由签发 CA 的私钥匹配）")
                }
                return L10n.t("无法确认（签发 CA 已删除）")
            }()),
            CertificateDetailExtra(label: L10n.t("续期"), value: certificate.autoRenew
                ? L10n.f("自动续期（提前 {0} 天）", certificate.renewBeforeDays)
                : L10n.f("手动续期（提前 {0} 天）", certificate.renewBeforeDays)),
            CertificateDetailExtra(label: L10n.t("剩余天数"), value: L10n.f("{0} 天", certificate.daysRemaining(now: now))),
        ]
        if let error = certificate.lastError {
            extras.append(CertificateDetailExtra(label: L10n.t("最近错误"), value: error))
        }
        detailTarget = CertificateDetailTarget(
            title: certificate.displayName,
            subtitle: L10n.t("已签发证书的证书详细信息"),
            info: info,
            extras: extras,
            pem: certificate.certificatePEM)
    }

    private func trustSummaryText(_ status: CertificateTrustStatus) -> String {
        var parts: [String] = []
        if status.adminTrusted { parts.append(L10n.t("系统信任")) }
        if status.userTrusted { parts.append(L10n.t("当前用户信任")) }
        if parts.isEmpty { parts.append(L10n.t("未信任")) }
        return parts.joined(separator: "、")
    }

    @ViewBuilder
    private func trustTags(_ status: CertificateTrustStatus) -> some View {
        if status.adminTrusted {
            Tag(text: L10n.t("系统信任"), color: DS.Tone.good)
        }
        if status.userTrusted {
            Tag(text: L10n.t("当前用户信任"), color: DS.Tone.info)
        }
        if !status.isTrusted {
            Tag(text: L10n.t("未信任"), color: DS.Tone.caution)
        }
    }

    @ViewBuilder
    private func trustMenu(authority: CertificateAuthority, status: CertificateTrustStatus) -> some View {
        Button {
            updateTrust(authority, domain: .admin, add: true)
        } label: {
            Label(L10n.t("加入系统级信任"), systemImage: "lock.shield")
        }
        .disabled(status.adminTrusted)

        Button {
            updateTrust(authority, domain: .user, add: true)
        } label: {
            Label(L10n.t("加入当前用户信任"), systemImage: "person.badge.key")
        }
        .disabled(status.userTrusted)

        Button {
            updateTrust(authority, domain: .admin, add: false)
        } label: {
            Label(L10n.t("移除系统级信任"), systemImage: "lock.open")
        }
        .disabled(!status.adminTrusted)

        Button {
            updateTrust(authority, domain: .user, add: false)
        } label: {
            Label(L10n.t("移除当前用户信任"), systemImage: "person.badge.minus")
        }
        .disabled(!status.userTrusted)
    }

    // MARK: - 已签发证书

    private var certificatesCard: some View {
        SectionCard(
            title: L10n.t("已签发证书"),
            subtitle: L10n.t("用上面选定的 CA 签发电邮、文档、代码与 SSL/TLS 证书"),
            symbol: "doc.badge.gearshape",
            accent: DS.Tone.info,
            accessory: AnyView(
                Menu {
                    ForEach(service.authorities) { authority in
                        let reason = service.signingUnavailableReason(for: authority)
                        Button(signingAuthorityMenuTitle(authority, reason: reason)) {
                            startNewCertificate(caID: authority.id)
                        }
                        .disabled(reason != nil)
                    }
                } label: {
                    Label(L10n.t("签发证书"), systemImage: "plus")
                        .font(.caption)
                }
                .disabled(!service.authorities.contains { service.signingUnavailableReason(for: $0) == nil })
                .fixedSize()
            )
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if service.certificates.isEmpty {
                    Text(service.authorities.isEmpty
                         ? L10n.t("先生成一个自签 CA，再从它的「签发证书」开始。")
                         : L10n.t("还没有签发证书。点「签发证书」并选择用途：电邮、文档签名、代码签名或 SSL/TLS 服务器。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(service.certificates) { certificate in
                        certificateRow(certificate)
                        if certificate.id != service.certificates.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
        .deleteConfirmation($pendingCertificateDelete)
    }

    private func certificateRow(_ certificate: ManagedCertificate) -> some View {
        let now = Date()
        let expired = certificate.isExpired(now: now)
        let expiring = certificate.isExpiring(now: now)
        let authority = service.authorities.first(where: { $0.id == certificate.caID })
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Image(systemName: certificate.purpose.symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(DS.Tone.info)
                Text(certificate.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Tag(text: certificate.purpose.title, color: DS.Tone.info)
                Spacer(minLength: DS.Space.sm)
            }

            Text(L10n.f("签发者：{0}", authority?.displayName ?? L10n.t("CA 已删除")))
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(certificate.subject.summaryLine)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            if !certificate.sanDNS.isEmpty {
                Text("DNS: \(certificate.sanDNS.joined(separator: ", "))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !certificate.sanIP.isEmpty {
                Text("IP: \(certificate.sanIP.joined(separator: ", "))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !certificate.sanEmails.isEmpty {
                Text("Email: \(certificate.sanEmails.joined(separator: ", "))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DS.Space.sm) {
                Text(expired
                     ? L10n.f("已于 {0} 过期", certificateDateText(certificate.notAfter))
                     : L10n.f("有效期至 {0}（剩余 {1} 天）", certificateDateText(certificate.notAfter), certificate.daysRemaining(now: now)))
                    .font(.caption2)
                    .foregroundStyle(expired ? DS.Tone.critical : (expiring ? DS.Tone.caution : Color.secondary))
                Text(L10n.f("续期提前 {0} 天", certificate.renewBeforeDays))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if certificate.autoRenew {
                    Tag(text: L10n.t("自动续期"), color: DS.Tone.good)
                } else {
                    Tag(text: L10n.t("手动续期"), color: DS.Tone.idle)
                }
                if certificate.renewalCount > 0 {
                    Text(L10n.f("已续期 {0} 次", certificate.renewalCount))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: DS.Space.sm) {
                Text(L10n.f("序列号 {0}…", String(certificate.serialHex.prefix(16))))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                Text("SKI \(String(certificate.subjectKeyIdentifierHex.prefix(16)))…")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }

            if let error = certificate.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.critical)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: DS.Space.sm) {
                Button(L10n.t("详细信息")) {
                    openCertificateDetails(certificate)
                }
                .controlSize(.small)
                Button(L10n.t("续期")) {
                    renewCertificate(certificate)
                }
                .controlSize(.small)

                Button(L10n.t("编辑")) {
                    certificateDraft = draftForEditing(certificate)
                }
                .controlSize(.small)

                Menu {
                    Button {
                        exportCertificate(certificate)
                    } label: {
                        Label(L10n.t("导出 ZIP（含私钥、CA 与证书）"), systemImage: "square.and.arrow.up")
                    }
                    Divider()
                    Button(role: .destructive) {
                        requestCertificateDelete(certificate)
                    } label: {
                        Label(L10n.t("删除证书"), systemImage: "trash")
                    }
                } label: {
                    Text(L10n.t("更多"))
                }
                .controlSize(.small)
                .fixedSize()

                Spacer(minLength: 0)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: - 草稿构造

    private func draftForEditing(_ authority: CertificateAuthority) -> CertificateAuthorityDraft {
        var draft = CertificateAuthorityDraft()
        draft.editingID = authority.id
        draft.name = authority.name
        draft.commonName = authority.subject.commonName
        draft.organization = authority.subject.organization
        draft.organizationalUnit = authority.subject.organizationalUnit
        draft.country = authority.subject.country
        draft.emailAddress = authority.subject.emailAddress
        draft.keyAlgorithm = authority.keyAlgorithm
        draft.validityDays = "\(authority.validityDays)"
        draft.renewBeforeDays = "\(authority.renewBeforeDays)"
        draft.autoRenew = authority.autoRenew
        return draft
    }

    private func startNewCertificate(caID: UUID) {
        var draft = CertificateDraft(caID: caID)
        draft.name = ""
        draft.purpose = .tlsServer
        draft.organization = "Deep Sleep"
        draft.organizationalUnit = "Certificates"
        draft.country = "CN"
        certificateDraft = draft
    }

    private func draftForEditing(_ certificate: ManagedCertificate) -> CertificateDraft {
        var draft = CertificateDraft(caID: certificate.caID)
        draft.editingID = certificate.id
        draft.name = certificate.name
        draft.purpose = certificate.purpose
        draft.commonName = certificate.subject.commonName
        draft.organization = certificate.subject.organization
        draft.organizationalUnit = certificate.subject.organizationalUnit
        draft.country = certificate.subject.country
        draft.emailAddress = certificate.subject.emailAddress
        draft.sanDNSText = certificate.sanDNS.joined(separator: "\n")
        draft.sanIPText = certificate.sanIP.joined(separator: "\n")
        draft.sanEmailText = certificate.sanEmails.joined(separator: "\n")
        draft.validityDays = "\(certificate.validityDays)"
        draft.renewBeforeDays = "\(certificate.renewBeforeDays)"
        draft.autoRenew = certificate.autoRenew
        return draft
    }

    // MARK: - 操作

    private func createDefaultAuthority() {
        guard !isCreatingDefault else { return }
        isCreatingDefault = true
        localError = nil
        notice = nil
        let defaultSubject = CertificateSubject(commonName: "Deep Sleep Local CA",
                                                organization: "Deep Sleep",
                                                organizationalUnit: "Certificates",
                                                country: "CN")
        Task {
            do {
                let ca = try await service.createAuthority(name: L10n.t("Deep Sleep 自签 CA"),
                                                           subject: defaultSubject,
                                                           keyAlgorithm: .rsa2048,
                                                           validityDays: 3650,
                                                           renewBeforeDays: 30,
                                                           autoRenew: true,
                                                           trustScope: .automatic)
                notice = successMessage(for: ca)
                localError = nil
            } catch {
                localError = describeCertificateError(error)
            }
            isCreatingDefault = false
        }
    }

    private func successMessage(for ca: CertificateAuthority) -> String {
        let status = service.trustStatus(for: ca.id)
        if status.adminTrusted {
            return L10n.f("已创建 CA「{0}」并写入系统级信任。", ca.displayName)
        }
        if status.userTrusted {
            if let warning = service.lastTrustWarning {
                return L10n.f("已创建 CA「{0}」，已写入当前用户信任。{1}", ca.displayName, warning)
            }
            return L10n.f("已创建 CA「{0}」，已写入当前用户信任。", ca.displayName)
        }
        return L10n.f("已创建 CA「{0}」，但信任设置尚未生效，请在「更多」中重新加入。", ca.displayName)
    }

    private func renewAuthority(_ authority: CertificateAuthority) {
        localError = nil
        notice = nil
        Task {
            do {
                let renewed = try await service.renewAuthority(id: authority.id)
                notice = L10n.f("CA「{0}」已续期，新的到期时间为 {1}。", renewed.displayName, certificateDateText(renewed.notAfter))
                localError = nil
            } catch {
                localError = describeCertificateError(error)
            }
        }
    }

    private func renewCertificate(_ certificate: ManagedCertificate) {
        localError = nil
        notice = nil
        Task {
            do {
                let renewed = try await service.renewCertificate(id: certificate.id)
                notice = L10n.f("证书「{0}」已续期，新的到期时间为 {1}。", renewed.displayName, certificateDateText(renewed.notAfter))
                localError = nil
            } catch {
                localError = describeCertificateError(error)
            }
        }
    }

    private func updateTrust(_ authority: CertificateAuthority, domain: CertificateTrustDomain, add: Bool) {
        localError = nil
        notice = nil
        Task {
            do {
                let domainLabel = domain == .admin ? L10n.t("系统级信任") : L10n.t("当前用户信任")
                if add {
                    _ = try await service.addTrust(id: authority.id, domain: domain)
                    notice = L10n.f("已为「{0}」写入{1}。", authority.displayName, domainLabel)
                } else {
                    _ = try await service.removeTrust(id: authority.id, domain: domain)
                    notice = L10n.f("已移除「{0}」的{1}。", authority.displayName, domainLabel)
                }
                localError = nil
            } catch {
                localError = describeCertificateError(error)
            }
        }
    }

    private func requestAuthorityDelete(_ authority: CertificateAuthority) {
        let childCount = service.certificates.filter { $0.caID == authority.id }.count
        pendingAuthorityDelete = TlDeleteRequest(
            title: L10n.t("删除这个自签 CA？"),
            message: childCount > 0
                ? L10n.f("将删除「{0}」、它签发的 {1} 张证书和钥匙串里的私钥，并移除已写入的信任设置。此操作不可撤销。", authority.displayName, childCount)
                : L10n.f("将删除「{0}」和钥匙串里的私钥，并移除已写入的信任设置。此操作不可撤销。", authority.displayName),
            confirmTitle: L10n.t("删除"),
            perform: {
                Task { @MainActor in
                    await service.deleteAuthority(id: authority.id)
                    if let error = service.lastError {
                        localError = error
                        notice = nil
                    } else {
                        notice = L10n.f("已删除 CA「{0}」。", authority.displayName)
                        localError = nil
                    }
                }
            }
        )
    }

    private func requestCertificateDelete(_ certificate: ManagedCertificate) {
        pendingCertificateDelete = TlDeleteRequest(
            title: L10n.t("删除这张证书？"),
            message: L10n.f("将删除「{0}」以及保存在钥匙串里的私钥。CA 证书不受影响，之后可以用它重新签发。", certificate.displayName),
            confirmTitle: L10n.t("删除"),
            perform: {
                Task { @MainActor in
                    do {
                        try service.deleteCertificate(id: certificate.id)
                        notice = L10n.f("已删除证书「{0}」。", certificate.displayName)
                        localError = nil
                    } catch {
                        localError = describeCertificateError(error)
                        notice = nil
                    }
                }
            }
        )
    }

    // MARK: - 导入

    private func importFiles() {
        guard !isImporting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowsOtherFileTypes = true
        panel.message = L10n.t("选择自签 CA 的证书和私钥（PEM / DER），或之前导出的备份 JSON")
        panel.prompt = L10n.t("导入")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        guard !urls.isEmpty else { return }

        isImporting = true
        localError = nil
        notice = nil
        Task {
            do {
                var blobs: [Data] = []
                for url in urls {
                    blobs.append(try Data(contentsOf: url))
                }
                let message = try await service.importFiles(blobs)
                notice = message
                localError = nil
            } catch {
                localError = describeCertificateError(error)
                notice = nil
            }
            isImporting = false
        }
    }

    // MARK: - 导出

    private func exportAuthority(_ authority: CertificateAuthority) {
        localError = nil
        notice = nil
        do {
            let data = try service.exportAuthorityZip(id: authority.id)
            saveArchive(data,
                        suggestedName: sanitizedFileComponent(authority.displayName) + ".zip")
        } catch {
            localError = describeCertificateError(error)
        }
    }

    private func exportCertificate(_ certificate: ManagedCertificate) {
        localError = nil
        notice = nil
        do {
            let data = try service.exportCertificateZip(id: certificate.id)
            saveArchive(data,
                        suggestedName: sanitizedFileComponent(certificate.displayName) + ".zip")
        } catch {
            localError = describeCertificateError(error)
        }
    }

    private func exportBackup() {
        localError = nil
        notice = nil
        Task {
            do {
                let data = try service.exportBackup()
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "deepsleep-certificates-backup.json"
                panel.allowedContentTypes = [.json]
                panel.allowsOtherFileTypes = true
                panel.message = L10n.t("备份包含所有 CA、证书与未加密私钥，请妥善保管")
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                notice = L10n.f("已导出备份到 {0}（含未加密私钥，请妥善保管）。", url.path)
                localError = nil
            } catch {
                localError = describeCertificateError(error)
                notice = nil
            }
        }
    }

    private func saveArchive(_ data: Data, suggestedName: String) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = [.zip]
        panel.allowsOtherFileTypes = true
        panel.message = L10n.t("导出的 ZIP 包含未加密私钥、CA 与证书，请妥善保管")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            notice = L10n.f("已导出到 {0}。", url.path)
            localError = nil
        } catch {
            localError = L10n.f("写入失败：{0}", error.localizedDescription)
            notice = nil
        }
    }
}

// MARK: - CA 编辑器

struct CertificateAuthorityEditorView: View {

    @ObservedObject var service: CertificateService
    let draft: CertificateAuthorityDraft
    let onFinish: (String?) -> Void

    @State private var name: String
    @State private var commonName: String
    @State private var organization: String
    @State private var organizationalUnit: String
    @State private var country: String
    @State private var emailAddress: String
    @State private var keyAlgorithm: CertificateKeyAlgorithm
    @State private var validityDaysText: String
    @State private var renewBeforeDaysText: String
    @State private var autoRenew: Bool
    @State private var trustScope: CertificateTrustScope
    @State private var issues: [String] = []
    @State private var isWorking = false

    init(service: CertificateService, draft: CertificateAuthorityDraft, onFinish: @escaping (String?) -> Void) {
        self.service = service
        self.draft = draft
        self.onFinish = onFinish
        _name = State(initialValue: draft.name)
        _commonName = State(initialValue: draft.commonName)
        _organization = State(initialValue: draft.organization)
        _organizationalUnit = State(initialValue: draft.organizationalUnit)
        _country = State(initialValue: draft.country)
        _emailAddress = State(initialValue: draft.emailAddress)
        _keyAlgorithm = State(initialValue: draft.keyAlgorithm)
        _validityDaysText = State(initialValue: draft.validityDays)
        _renewBeforeDaysText = State(initialValue: draft.renewBeforeDays)
        _autoRenew = State(initialValue: draft.autoRenew)
        _trustScope = State(initialValue: draft.trustScope)
    }

    private var isEditing: Bool { draft.editingID != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(isEditing ? L10n.t("编辑自签 CA") : L10n.t("创建自签 CA"))
                .font(.headline)

            if isEditing {
                Text(L10n.t("这里只修改名称、有效期与续期设置；主题、密钥算法与现存证书不会改变。需要更换主题时请新建 CA。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Grid(alignment: .leading, horizontalSpacing: DS.Space.md, verticalSpacing: DS.Space.sm) {
                GridRow {
                    label(L10n.t("名称"))
                    TextField(L10n.t("显示在证书列表里的名称"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                }
                GridRow {
                    label(L10n.t("通用名称 CN"))
                    TextField("Deep Sleep Local CA", text: $commonName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("组织 O"))
                    TextField("Deep Sleep", text: $organization)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("部门 OU"))
                    TextField("Certificates", text: $organizationalUnit)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("国家 C"))
                    TextField("CN", text: $country)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("邮箱"))
                    TextField("ca@example.com", text: $emailAddress)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("密钥算法"))
                    Picker("", selection: $keyAlgorithm) {
                        ForEach(CertificateKeyAlgorithm.allCases) { algorithm in
                            Text(algorithm.title).tag(algorithm)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 180)
                    .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("有效期（天）"))
                    TextField("3650", text: $validityDaysText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    Text(L10n.t("1 到 7300 天"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                GridRow {
                    label(L10n.t("续期提前（天）"))
                    TextField("30", text: $renewBeforeDaysText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    Text(L10n.t("到期前多少天开始自动续期"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                GridRow {
                    label(L10n.t("续期方式"))
                    Toggle(L10n.t("启用自动续期"), isOn: $autoRenew)
                }
                if !isEditing {
                    GridRow {
                        label(L10n.t("信任范围"))
                        Picker("", selection: $trustScope) {
                            ForEach(CertificateTrustScope.allCases) { scope in
                                Text(scope.title).tag(scope)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 260)
                    }
                }
            }

            Text(isEditing
                 ? L10n.t("续期时会用原来的私钥重新签发 CA 证书，已写入的信任设置会尽量一并更新。")
                 : L10n.t("创建后会用这张 CA 的私钥立即自签。自动模式先尝试写入系统级信任（会弹出管理员授权），失败时退回当前用户信任并提示原因。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(issues, id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onFinish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button(isWorking ? L10n.t("正在处理…") : (isEditing ? L10n.t("保存") : L10n.t("创建并添加信任"))) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking)
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 620)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 120, alignment: .trailing)
    }

    private func save() {
        guard !isWorking else { return }
        issues = []
        let subject = CertificateSubject(commonName: commonName,
                                         organization: organization,
                                         organizationalUnit: organizationalUnit,
                                         country: country,
                                         emailAddress: emailAddress)
        let validityDays = Int(validityDaysText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let renewBeforeDays = Int(renewBeforeDaysText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        if let editingID = draft.editingID {
            do {
                let updated = try service.updateAuthoritySettings(id: editingID,
                                                                  name: name,
                                                                  validityDays: validityDays,
                                                                  renewBeforeDays: renewBeforeDays,
                                                                  autoRenew: autoRenew)
                onFinish(L10n.f("已保存 CA「{0}」。", updated.displayName))
            } catch {
                issues = describeCertificateError(error).components(separatedBy: "\n")
            }
            return
        }

        isWorking = true
        Task {
            do {
                let ca = try await service.createAuthority(name: name,
                                                           subject: subject,
                                                           keyAlgorithm: keyAlgorithm,
                                                           validityDays: validityDays,
                                                           renewBeforeDays: renewBeforeDays,
                                                           autoRenew: autoRenew,
                                                           trustScope: trustScope)
                let status = service.trustStatus(for: ca.id)
                let message: String
                if status.adminTrusted {
                    message = L10n.f("已创建 CA「{0}」并写入系统级信任。", ca.displayName)
                } else if status.userTrusted {
                    message = L10n.f("已创建 CA「{0}」，已写入当前用户信任。", ca.displayName)
                } else {
                    message = L10n.f("已创建 CA「{0}」，但信任设置尚未生效。", ca.displayName)
                }
                onFinish(message)
            } catch {
                issues = describeCertificateError(error).components(separatedBy: "\n")
            }
            isWorking = false
        }
    }
}

// MARK: - 证书编辑器

struct CertificateEditorView: View {

    @ObservedObject var service: CertificateService
    let draft: CertificateDraft
    let onFinish: (String?) -> Void

    @State private var caID: UUID
    @State private var name: String
    @State private var purpose: CertificatePurpose
    @State private var commonName: String
    @State private var organization: String
    @State private var organizationalUnit: String
    @State private var country: String
    @State private var emailAddress: String
    @State private var sanDNSText: String
    @State private var sanIPText: String
    @State private var sanEmailText: String
    @State private var validityDaysText: String
    @State private var renewBeforeDaysText: String
    @State private var autoRenew: Bool
    @State private var issues: [String] = []
    @State private var isWorking = false

    init(service: CertificateService, draft: CertificateDraft, onFinish: @escaping (String?) -> Void) {
        self.service = service
        self.draft = draft
        self.onFinish = onFinish
        _caID = State(initialValue: draft.caID)
        _name = State(initialValue: draft.name)
        _purpose = State(initialValue: draft.purpose)
        _commonName = State(initialValue: draft.commonName)
        _organization = State(initialValue: draft.organization)
        _organizationalUnit = State(initialValue: draft.organizationalUnit)
        _country = State(initialValue: draft.country)
        _emailAddress = State(initialValue: draft.emailAddress)
        _sanDNSText = State(initialValue: draft.sanDNSText)
        _sanIPText = State(initialValue: draft.sanIPText)
        _sanEmailText = State(initialValue: draft.sanEmailText)
        _validityDaysText = State(initialValue: draft.validityDays)
        _renewBeforeDaysText = State(initialValue: draft.renewBeforeDays)
        _autoRenew = State(initialValue: draft.autoRenew)
    }

    private var isEditing: Bool { draft.editingID != nil }

    private var validAuthorities: [CertificateAuthority] {
        service.authorities.filter { service.signingUnavailableReason(for: $0) == nil }
    }

    private var pickerAuthorities: [CertificateAuthority] {
        isEditing ? service.authorities : validAuthorities
    }

    private var selectedAuthority: CertificateAuthority? {
        service.authorities.first { $0.id == caID }
    }

    private var selectedAuthorityReason: String? {
        guard let selectedAuthority else { return L10n.t("请选择一张有效的 CA") }
        return service.signingUnavailableReason(for: selectedAuthority)
    }

    private var caValidityDisplay: String? {
        guard let ca = selectedAuthority else { return nil }
        let now = Date()
        if ca.notAfter <= now {
            return L10n.f("已于 {0} 过期", certificateDateText(ca.notAfter))
        }
        return L10n.f("有效期至 {0}（剩余 {1} 天）",
                      certificateDateText(ca.notAfter),
                      max(0, ca.daysRemaining(now: now)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(isEditing ? L10n.t("编辑证书设置") : L10n.t("签发新证书"))
                .font(.headline)

            if isEditing {
                Text(L10n.t("这里只修改名称、有效期与续期设置。证书的用途、主体与主题备用名称保持不变；主题需要变更时请删除后重新签发。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !isEditing && validAuthorities.isEmpty {
                Label(L10n.t("没有可用于签发的有效 CA：需要一张未过期、已生效且持有私钥的 CA。请先生成、续期 CA 或重新导入带私钥的 CA。"),
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.critical)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Grid(alignment: .leading, horizontalSpacing: DS.Space.md, verticalSpacing: DS.Space.sm) {
                GridRow {
                    label(L10n.t("签发 CA"))
                    Picker("", selection: $caID) {
                        ForEach(pickerAuthorities) { authority in
                            Text(authority.displayName).tag(authority.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 360)
                    .disabled(isEditing || pickerAuthorities.count < 2)
                }
                if let ca = selectedAuthority {
                    GridRow {
                        label(L10n.t("CA 有效期"))
                        VStack(alignment: .leading, spacing: 2) {
                            if let validity = caValidityDisplay {
                                Text(validity)
                                    .font(.caption)
                                    .foregroundStyle(ca.notAfter <= Date() ? DS.Tone.critical : Color.secondary)
                            }
                            if let reason = selectedAuthorityReason {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(isEditing ? Color.secondary : DS.Tone.critical)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                if !isEditing {
                    GridRow {
                        label(L10n.t("用途"))
                        Picker("", selection: $purpose) {
                            ForEach(CertificatePurpose.allCases) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 260)
                    }
                }
                GridRow {
                    label(L10n.t("名称"))
                    TextField(L10n.t("显示在证书列表里的名称"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                }
                GridRow {
                    label(L10n.t("通用名称 CN"))
                    TextField(L10n.t("example.com 或姓名"), text: $commonName)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("组织 O"))
                    TextField("Deep Sleep", text: $organization)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("部门 OU"))
                    TextField("Certificates", text: $organizationalUnit)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("国家 C"))
                    TextField("CN", text: $country)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 120)
                        .disabled(isEditing)
                }
                GridRow {
                    label(L10n.t("邮箱"))
                    TextField("alice@example.com", text: $emailAddress)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 360)
                        .disabled(isEditing)
                }
                if !isEditing {
                    switch purpose {
                    case .tlsServer:
                        GridRow {
                            label(L10n.t("DNS 备用名称"))
                            VStack(alignment: .leading, spacing: 2) {
                                TextEditor(text: $sanDNSText)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 360, height: 70)
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
                                Text(L10n.t("每行一个域名，支持通配符 *.example.com；HTTPS 证书必填。"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        GridRow {
                            label(L10n.t("IP 备用名称"))
                            VStack(alignment: .leading, spacing: 2) {
                                TextEditor(text: $sanIPText)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 360, height: 50)
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
                                Text(L10n.t("每行一个 IPv4 或 IPv6 地址；可留空，由上方 DNS 名称承担。"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    case .email:
                        GridRow {
                            label(L10n.t("邮箱备用名称"))
                            VStack(alignment: .leading, spacing: 2) {
                                TextEditor(text: $sanEmailText)
                                    .font(.system(size: 12, design: .monospaced))
                                    .frame(width: 360, height: 70)
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.15)))
                                Text(L10n.t("每行一个邮箱地址；上方主题邮箱会自动包含。至少需要一个邮箱地址。"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    case .document, .codeSigning:
                        GridRow {
                            label(L10n.t("备用名称"))
                            Text(L10n.t("此用途不需要主题备用名称。"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                GridRow {
                    label(L10n.t("有效期（天）"))
                    TextField("365", text: $validityDaysText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    Text(L10n.t("不能超过签发 CA 的剩余有效期"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                GridRow {
                    label(L10n.t("续期提前（天）"))
                    TextField("30", text: $renewBeforeDaysText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 140)
                    Text(L10n.t("到期前多少天开始自动续期"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                GridRow {
                    label(L10n.t("续期方式"))
                    Toggle(L10n.t("启用自动续期"), isOn: $autoRenew)
                }
            }

            if !isEditing {
                Text(purpose.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(issues, id: \.self) { issue in
                        Label(issue, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onFinish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button(isWorking ? L10n.t("正在处理…") : (isEditing ? L10n.t("保存") : L10n.t("签发"))) { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(isWorking || (!isEditing && selectedAuthorityReason != nil))
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 680)
        .onAppear { ensureSigningAuthoritySelected() }
        .onChange(of: service.authorities.count) { _, _ in ensureSigningAuthoritySelected() }
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 120, alignment: .trailing)
    }

    private func ensureSigningAuthoritySelected() {
        guard !isEditing else { return }
        if let current = selectedAuthority, service.signingUnavailableReason(for: current) == nil { return }
        if let first = validAuthorities.first { caID = first.id }
    }

    private func save() {
        guard !isWorking else { return }
        issues = []
        if !isEditing, let reason = selectedAuthorityReason {
            issues = [reason]
            return
        }
        let validityDays = Int(validityDaysText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        let renewBeforeDays = Int(renewBeforeDaysText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        if let editingID = draft.editingID {
            do {
                let updated = try service.updateCertificateSettings(id: editingID,
                                                                    name: name,
                                                                    validityDays: validityDays,
                                                                    renewBeforeDays: renewBeforeDays,
                                                                    autoRenew: autoRenew)
                onFinish(L10n.f("已保存证书「{0}」的设置。", updated.displayName))
            } catch {
                issues = describeCertificateError(error).components(separatedBy: "\n")
            }
            return
        }

        let subject = CertificateSubject(commonName: commonName,
                                         organization: organization,
                                         organizationalUnit: organizationalUnit,
                                         country: country,
                                         emailAddress: emailAddress)
        let dns = CertificateValidator.splitInputList(sanDNSText)
        let ips = CertificateValidator.splitInputList(sanIPText)
        let emails = CertificateValidator.splitInputList(sanEmailText)

        isWorking = true
        Task {
            do {
                let certificate = try await service.issueCertificate(caID: caID,
                                                                     name: name,
                                                                     purpose: purpose,
                                                                     subject: subject,
                                                                     sanDNS: dns,
                                                                     sanIP: ips,
                                                                     sanEmails: emails,
                                                                     validityDays: validityDays,
                                                                     renewBeforeDays: renewBeforeDays,
                                                                     autoRenew: autoRenew)
                onFinish(L10n.f("已签发证书「{0}」。", certificate.displayName))
            } catch {
                issues = describeCertificateError(error).components(separatedBy: "\n")
            }
            isWorking = false
        }
    }
}
