//
//  CertificateDetailSheet.swift
//  Deep Sleep
//
//  证书 / 签名身份的详细信息面板：把证书里容易混淆的字段（主体、签发者、序列号、
//  有效期、指纹、密钥、用途…）全部摊开，并支持逐项复制，避免选错证书。
//

import SwiftUI
import AppKit

struct CertificateDetailExtra: Identifiable {
    let id = UUID()
    let label: String
    let value: String
}

struct CertificateDetailSheet: View {

    let title: String
    let subtitle: String?
    let info: CertificateDetailedInfo?
    let extras: [CertificateDetailExtra]
    let fallbackPEM: String?

    @Environment(\.dismiss) private var dismiss

    init(title: String,
         subtitle: String? = nil,
         info: CertificateDetailedInfo?,
         extras: [CertificateDetailExtra] = [],
         fallbackPEM: String? = nil) {
        self.title = title
        self.subtitle = subtitle
        self.info = info
        self.extras = extras
        self.fallbackPEM = fallbackPEM
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.headline)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button(L10n.t("关闭")) { dismiss() }
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if info == nil {
                        Text(L10n.t("无法解析这张证书的内容；下面保留原始 PEM 文本以便核对。"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if let info {
                        detailSection(L10n.t("主体与签发者"), rows: [
                            (L10n.t("主体"), info.subject),
                            (L10n.t("签发者"), info.issuer),
                            (L10n.t("序列号"), info.serial),
                            (L10n.t("版本"), info.version),
                        ])
                        detailSection(L10n.t("有效期"), rows: [
                            (L10n.t("生效时间"), info.notBefore.map { CertificateDateFormatter.string($0) } ?? "—"),
                            (L10n.t("到期时间"), info.notAfter.map { CertificateDateFormatter.string($0) } ?? "—"),
                            (L10n.t("签名算法"), info.signatureAlgorithm),
                        ])
                        detailSection(L10n.t("密钥与用途"), rows: [
                            (L10n.t("公钥"), info.publicKey),
                            (L10n.t("密钥用途"), info.keyUsage.isEmpty ? "—" : info.keyUsage),
                            (L10n.t("扩展密钥用途"), info.extendedKeyUsage.isEmpty ? "—" : info.extendedKeyUsage),
                            (L10n.t("基本约束"), info.basicConstraints.isEmpty ? "—" : info.basicConstraints),
                        ])
                        detailSection(L10n.t("标识与其他"), rows: [
                            (L10n.t("主题备用名称"), info.subjectAltName.isEmpty ? "—" : info.subjectAltName),
                            (L10n.t("主体密钥标识"), info.subjectKeyIdentifier.isEmpty ? "—" : info.subjectKeyIdentifier),
                            (L10n.t("颁发者密钥标识"), info.authorityKeyIdentifier.isEmpty ? "—" : info.authorityKeyIdentifier),
                            ("SHA-256", info.sha256),
                            ("SHA-1", info.sha1),
                        ])
                    }
                    if !extras.isEmpty {
                        detailSection(L10n.t("当前状态"), rows: extras.map { ($0.label, $0.value) })
                    }
                    if info == nil, let fallbackPEM {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(L10n.t("证书 PEM"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(fallbackPEM)
                                .font(.system(size: 10, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                        }
                    }
                }
                .padding(16)
            }
        }
        .frame(minWidth: 620, minHeight: 520)
    }

    private func detailSection(_ heading: String,
                               rows: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(heading)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    HStack(alignment: .top, spacing: 8) {
                        Text(row.0)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 110, alignment: .leading)
                        Text(row.1.isEmpty ? "—" : row.1)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !row.1.isEmpty && row.1 != "—" {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(row.1, forType: .string)
                            } label: {
                                Image(systemName: "doc.on.doc")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .help(L10n.t("复制"))
                        }
                    }
                    .padding(.vertical, 4)
                    Divider()
                }
            }
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.03)))
        }
    }
}
