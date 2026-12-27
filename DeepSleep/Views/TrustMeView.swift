//
//  TrustMeView.swift
//  Deep Sleep
//
//  TrustMe：证书信任 + 钥匙串条目授权的集中入口。
//  页面分成三块：证书与系统信任、Deep Sleep 钥匙串条目授权、最近一次授权结果。
//

import SwiftUI

struct TrustMeView: View {

    @StateObject private var trustMe = TrustMeService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            header
            certCard
            permissionsCard
            keychainCard
            if let report = trustMe.lastReport {
                reportCard(report)
            }
        }
        .pageLayout()
        .task {
            trustMe.refreshAll()
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            Image(systemName: "checkmark.shield.and.arrow.counterclockwise")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(L10n.t("TrustMe 信任修复"))
                    .font(.title2.bold())
                Text(L10n.t("把 Deep Sleep 用到的签名证书加进系统信任；检查钥匙串集中条目是否可读（点一次授权即可永久允许）；并列出系统音频录制、磁盘与文件夹等各类系统权限。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let message = trustMe.statusMessage {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 280, alignment: .trailing)
            }
        }
    }

    // MARK: - 证书信任

    private var certCard: some View {
        SectionCard(
            title: L10n.t("证书与系统信任"),
            subtitle: L10n.t("代码签名证书（CN=Skyc8266）与 Deep Sleep 本地自签 CA。加入系统级信任时由系统弹出管理员密码框。"),
            symbol: "checkmark.seal"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if trustMe.certificates.isEmpty {
                    Text(L10n.t("没有在钥匙串或证书中心里找到 Deep Sleep 的签名证书与本地 CA。如果当前版本是 CI 签名构建、钥匙串里已经导入过证书，请先确认钥匙串已解锁。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(trustMe.certificates) { cert in
                        certRow(cert)
                    }
                }

                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task { await trustMe.addAllTrust(domain: .admin) }
                    } label: {
                        Label(L10n.t("全部加入系统信任"), systemImage: "lock.shield")
                    }
                    .controlSize(.small)
                    .disabled(trustMe.certificates.isEmpty)
                    Button {
                        Task { await trustMe.addAllTrust(domain: .user) }
                    } label: {
                        Label(L10n.t("全部加入当前用户信任"), systemImage: "person.badge.shield.checkmark")
                    }
                    .controlSize(.small)
                    .disabled(trustMe.certificates.isEmpty)
                    Spacer()
                    Button {
                        trustMe.refreshCertificates()
                    } label: {
                        Label(L10n.t("刷新"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                }

                if let error = trustMe.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func certRow(_ cert: TrustMeCertificate) -> some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Image(systemName: cert.kind == L10n.t("代码签名证书") ? "signature" : "building.columns")
                .foregroundStyle(Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: DS.Space.sm) {
                    Text(cert.commonName)
                        .font(.callout.weight(.medium))
                    Text(cert.kind)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        .foregroundStyle(.secondary)
                    StatusPill(text: cert.adminTrusted ? L10n.t("系统级已信任") : L10n.t("系统级未信任"),
                               isActive: cert.adminTrusted,
                               color: cert.adminTrusted ? .green : nil)
                    StatusPill(text: cert.userTrusted ? L10n.t("当前用户已信任") : L10n.t("当前用户未信任"),
                               isActive: cert.userTrusted,
                               color: cert.userTrusted ? .green : nil)
                }
                Text(cert.title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            Spacer(minLength: DS.Space.sm)
            VStack(alignment: .trailing, spacing: 4) {
                if !cert.adminTrusted {
                    Button(L10n.t("加入系统信任")) {
                        Task { await trustMe.addTrust(certificateID: cert.id, domain: .admin) }
                    }
                    .controlSize(.small)
                } else {
                    Button(L10n.t("移除系统信任")) {
                        Task { await trustMe.removeTrust(certificateID: cert.id, domain: .admin) }
                    }
                    .controlSize(.small)
                }
                if !cert.userTrusted {
                    Button(L10n.t("加入当前用户信任")) {
                        Task { await trustMe.addTrust(certificateID: cert.id, domain: .user) }
                    }
                    .controlSize(.small)
                } else {
                    Button(L10n.t("移除当前用户信任")) {
                        Task { await trustMe.removeTrust(certificateID: cert.id, domain: .user) }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 钥匙串授权

    private var keychainCard: some View {
        let items = trustMe.keychainItems
        let granted = items.filter { $0.authorized }.count
        return SectionCard(
            title: L10n.t("钥匙串条目授权"),
            subtitle: L10n.t("所有凭据平时保存在同一个钥匙串条目里（旧版分散的条目会在授权时自动合并进去）。扫描只做不弹窗的读取探测；点「一键授权」后系统只对读不到的条目弹窗，选「始终允许」即可。"),
            symbol: "key"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    StatusPill(text: L10n.f("共 {0} 条", items.count), isActive: false)
                    StatusPill(text: L10n.f("可读取 {0} 条", granted),
                               isActive: granted == items.count && !items.isEmpty,
                               color: granted == items.count && !items.isEmpty ? .green : nil)
                    if items.count - granted > 0 {
                        StatusPill(text: L10n.f("待确认 {0} 条", items.count - granted),
                                   isActive: true, color: .orange)
                    }
                    Spacer()
                    if trustMe.applyingChangesBusy {
                        ProgressView().controlSize(.small)
                    }
                    Button {
                        trustMe.refreshKeychain()
                    } label: {
                        Label(L10n.t("重新扫描"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    Button {
                        Task { await trustMe.authorizeMissing() }
                    } label: {
                        Label(L10n.t("一键授权"), systemImage: "key.fill")
                    }
                    .controlSize(.small)
                    .disabled(trustMe.applyingChangesBusy || items.isEmpty || granted == items.count)
                }

                if items.isEmpty {
                    Text(L10n.t("没有发现 com.skyc8266.deepsleep 命名空间下的钥匙串条目。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(items) { item in
                            keychainRow(item)
                            Divider()
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                        .fill(Color.primary.opacity(0.03)))
                }
            }
        }
    }

    private func keychainRow(_ item: TrustMeKeychainItem) -> some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Circle()
                .fill(item.authorized ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(TrustMeService.serviceLabel(item.service))
                    .font(.callout.weight(.medium))
                Text(item.service == TrustMePolicy.signingIdentityService
                     ? item.account
                     : "\(item.service) · \(item.account == "vault" ? L10n.t("全部凭据") : item.account)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if let note = item.note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DS.Space.sm)
            StatusPill(text: item.authorized ? L10n.t("可读取") : L10n.t("待授权"),
                       isActive: item.authorized,
                       color: item.authorized ? .green : .orange)
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
    }

    // MARK: - 系统权限检查

    private var permissionsCard: some View {
        let items = trustMe.permissions
        let granted = items.filter { $0.state == .granted }.count
        return SectionCard(
            title: L10n.t("系统权限检查"),
            subtitle: L10n.t("检查 Deep Sleep 是否具备系统音频录制、完全磁盘访问、屏幕录制、照片写入、辅助功能等权限。除文件夹访问外均不弹窗；文件夹访问只在点「检查文件夹访问」时读取对应目录。"),
            symbol: "lock.shield"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    StatusPill(text: L10n.f("共 {0} 项", items.count), isActive: false)
                    StatusPill(text: L10n.f("已授权 {0} 项", granted),
                               isActive: granted > 0, color: .green)
                    if let at = trustMe.permissionsCheckedAt {
                        Text(L10n.f("检查于 {0}", TrustMeTimeText.string(at)))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    if trustMe.permissionsBusy { ProgressView().controlSize(.small) }
                    Button {
                        trustMe.refreshPermissions()
                    } label: {
                        Label(L10n.t("重新检查"), systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(trustMe.permissionsBusy)
                    Button {
                        Task { await trustMe.checkFolderPermissions() }
                    } label: {
                        Label(L10n.t("检查文件夹访问"), systemImage: "folder.badge.questionmark")
                    }
                    .controlSize(.small)
                    .disabled(trustMe.permissionsBusy)
                }

                VStack(spacing: 0) {
                    ForEach(items) { item in
                        permissionRow(item)
                        Divider()
                    }
                }
                .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(Color.primary.opacity(0.03)))
            }
        }
    }

    private func permissionRow(_ item: SystemPermissionItem) -> some View {
        let color: Color = item.state == .granted ? .green : (item.state == .unknown ? .secondary : .orange)
        return HStack(alignment: .top, spacing: DS.Space.sm) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.id.title)
                    .font(.callout.weight(.medium))
                Text(item.id.purpose)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(item.detail)
                    .font(.caption2)
                    .foregroundStyle(item.state == .granted ? Color.secondary : Color.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DS.Space.sm)
            HStack(spacing: 6) {
                if canRequest(item.id), item.state != .granted {
                    Button(permissionRequestTitle(item.id)) {
                        Task { await trustMe.requestPermission(item.id) }
                    }
                    .controlSize(.mini)
                    .disabled(trustMe.permissionsBusy)
                }
                if item.state != .granted {
                    Button(L10n.t("打开系统设置")) {
                        trustMe.openPermissionSettings(for: item.id)
                    }
                    .controlSize(.mini)
                }
                StatusPill(text: item.state.title, isActive: item.state == .granted, color: color)
            }
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
    }

    private func canRequest(_ id: PermissionID) -> Bool {
        switch id {
        case .photosAdd, .screenRecording, .inputMonitoring, .accessibility,
             .desktopFolder, .documentsFolder, .downloadsFolder:
            return true
        default:
            return false
        }
    }

    private func permissionRequestTitle(_ id: PermissionID) -> String {
        switch id {
        case .desktopFolder, .documentsFolder, .downloadsFolder:
            return L10n.t("检查访问")
        default:
            return L10n.t("请求授权")
        }
    }

    // MARK: - 结果

    private func reportCard(_ report: TrustMeAuthorizationReport) -> some View {
        SectionCard(
            title: L10n.t("最近一次授权结果"),
            subtitle: L10n.f("尝试 {0} 条 · 读取成功 {1} 条{2}", report.attempted, report.succeeded,
                             report.cancelled ? L10n.t(" · 用户已取消") : ""),
            symbol: "list.bullet.rectangle"
        ) {
            VStack(alignment: .leading, spacing: 4) {
                if report.messages.isEmpty {
                    Text(L10n.t("没有需要处理的条目。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(report.messages.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

private extension TrustMeService {
    var applyingChangesBusy: Bool { authorizing }
}


private enum TrustMeTimeText {
    static func string(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}
