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
                Text(L10n.t("把 Deep Sleep 用到的签名证书加进系统信任，一次性检查并补齐 Deep Sleep 钥匙串条目（含证书私钥与代码签名身份私钥）的访问权限。"))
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
            subtitle: L10n.t("扫描只读条目的 ACL 元数据（包括证书私钥与 CN=Skyc8266 的代码签名身份私钥），不读取密文、不会弹窗。点击「一键授权」后系统会只对缺失权限的条目逐个询问；弹窗时选「始终允许」即可。"),
            symbol: "key"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    StatusPill(text: L10n.f("共 {0} 条", items.count), isActive: false)
                    StatusPill(text: L10n.f("已授权 {0} 条", granted),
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
                Text(item.service == TrustMePolicy.signingIdentityService ? L10n.t("代码签名身份私钥") : item.service)
                    .font(.callout.monospaced())
                HStack(spacing: 6) {
                    Text(item.account)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(aclDetail(item))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                if let note = item.note {
                    Text(note)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DS.Space.sm)
            StatusPill(text: item.authorized ? L10n.t("已授权") : L10n.t("待确认"),
                       isActive: item.authorized,
                       color: item.authorized ? .green : .orange)
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
    }

    private func aclDetail(_ item: TrustMeKeychainItem) -> String {
        L10n.f("ACL {0} 条 · 命中 {1} · 不限应用 {2}",
               item.acl.aclCount, item.acl.matchedACLCount, item.acl.openACLCount)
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
