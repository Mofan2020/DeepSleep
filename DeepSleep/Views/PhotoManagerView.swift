//
//  PhotoManagerView.swift
//  Deep Sleep
//
//  照片管理：监听文件夹 → 新图片 / 视频静默导入系统「照片」→
//  导入成功的源文件按设置移入废纸篓。
//
//  界面分四块：警告与免责声明、监听文件夹与权限、导入后处理、最近记录。
//

import SwiftUI
import AppKit

struct PhotoManagerView: View {

    @StateObject private var service = PhotoImportService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            header
            warningCard
            folderCard
            optionsCard
            recordsCard
        }
        .pageLayout()
        .task {
            service.loadIfNeeded()
            service.refreshPhotosPermission()
            if let path = service.folderPath {
                service.checkFolder(path: path)
            }
        }
    }

    // MARK: - 标题

    private var header: some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40)
                .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12)))
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(L10n.t("照片管理"))
                    .font(.title2.bold())
                Text(L10n.t("监听一个文件夹（含子文件夹），把新放入的图片与视频静默导入系统「照片」的默认图库；导入成功后按设置把源文件移到废纸篓。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            StatusPill(
                text: service.isWatching ? L10n.t("监听中") : L10n.t("未监听"),
                isActive: service.isWatching,
                color: service.isWatching ? DS.Tone.good : DS.Tone.idle
            )
        }
    }

    // MARK: - 数据丢失警告与免责声明

    private var warningCard: some View {
        SectionCard(
            title: L10n.t("数据丢失警告与免责声明"),
            subtitle: L10n.t("开启监听前请完整阅读以下内容。"),
            symbol: "exclamationmark.triangle.fill",
            accent: DS.Tone.caution
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                warningLine(L10n.t("开启监听后，本工具会持续监听所选文件夹及其子文件夹，新放入的图片和视频会被自动、静默导入系统「照片」，不会再逐张询问确认。"))
                warningLine(L10n.t("导入成功后，默认会把源文件移到废纸篓，且导入的照片与视频不会保留原来的文件夹结构（全部进入「照片」的默认图库）。清空废纸篓后，被移走的文件无法恢复。"))
                warningLine(L10n.t("建议把要导入的照片和视频复制到被监听的文件夹，不要直接移动唯一的一份原文件，以免导入失败或误操作时丢失数据；重要资料请另行备份。"))
                warningLine(L10n.t("本工具按现状提供，不保证每个文件都能成功导入，也不对因使用本工具造成的数据丢失、重复导入、导入失败或其他损失承担责任。"))
            }
        }
    }

    private func warningLine(_ text: String) -> some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Circle()
                .fill(DS.Tone.caution)
                .frame(width: 5, height: 5)
                .padding(.top, 6)
            Text(text)
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 监听文件夹

    private var folderCard: some View {
        SectionCard(
            title: L10n.t("监听文件夹"),
            subtitle: L10n.t("选择文件夹后会立即检查访问权限并开始监听。文件夹里已有的图片与视频不会导入，之后新放入的才会。"),
            symbol: "folder"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        pickFolder()
                    } label: {
                        Label(L10n.t("选择文件夹…"), systemImage: "folder")
                    }
                    .controlSize(.small)

                    if service.isWatching {
                        Button {
                            Task { await service.scanAndProcess() }
                        } label: {
                            if service.isScanning {
                                ProgressView().controlSize(.small)
                            } else {
                                Label(L10n.t("立即扫描"), systemImage: "arrow.clockwise")
                            }
                        }
                        .controlSize(.small)
                        .disabled(service.isScanning)

                        Button {
                            service.stopWatching()
                        } label: {
                            Label(L10n.t("停止监听"), systemImage: "stop.circle")
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }

                if let path = service.folderPath {
                    Text(path)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                } else {
                    Text(L10n.t("还没有选择监听文件夹。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                if let access = service.folderAccess {
                    HStack(spacing: DS.Space.sm) {
                        StatusPill(
                            text: access.isUsable ? L10n.t("文件夹可读写") : L10n.t("文件夹权限不足"),
                            isActive: access.isUsable,
                            color: access.isUsable ? DS.Tone.good : DS.Tone.critical
                        )
                        if access.exists && access.isDirectory {
                            StatusPill(text: access.readable ? L10n.t("可读") : L10n.t("不可读"),
                                       isActive: access.readable,
                                       color: access.readable ? DS.Tone.good : DS.Tone.critical)
                            StatusPill(text: access.writable ? L10n.t("可写") : L10n.t("不可写"),
                                       isActive: access.writable,
                                       color: access.writable ? DS.Tone.good : DS.Tone.critical)
                        }
                    }
                    if let message = access.message {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: DS.Space.sm) {
                    StatusPill(
                        text: service.photosPermission.label,
                        isActive: service.photosPermission.canImport,
                        color: service.photosPermission.canImport ? DS.Tone.good : DS.Tone.caution
                    )
                    if !service.photosPermission.canImport {
                        Button {
                            Task { await service.requestPhotosAuthorization() }
                        } label: {
                            Label(L10n.t("请求照片图库权限"), systemImage: "photo.badge.plus")
                        }
                        .controlSize(.small)
                    }
                    Spacer()
                }

                if let error = service.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !service.statusMessage.isEmpty {
                    Text(service.statusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("选择")
        panel.message = L10n.t("选择要被监听的文件夹")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await service.startWatching(folderPath: url.path) }
    }

    // MARK: - 导入后处理

    private var optionsCard: some View {
        SectionCard(
            title: L10n.t("导入后处理"),
            subtitle: L10n.t("这个选择只影响之后导入成功的文件，不会处理已经在废纸篓里的文件。"),
            symbol: "gearshape"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Toggle(isOn: Binding(
                    get: { service.moveToTrash },
                    set: { service.setMoveToTrash($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t("导入成功后把源文件移到废纸篓"))
                            .font(.callout)
                        Text(L10n.t("关闭后，导入成功的文件会留在原文件夹里，不会再次导入。"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                HStack(spacing: DS.Space.sm) {
                    StatusPill(text: L10n.f("已导入 {0} 个文件", service.totalImported),
                               isActive: service.totalImported > 0,
                               color: service.totalImported > 0 ? DS.Tone.good : DS.Tone.idle)
                    if service.ledgerCount > 0 {
                        Text(L10n.f("已记录 {0} 个文件", service.ledgerCount))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
            }
        }
    }

    // MARK: - 最近记录

    private var recordsCard: some View {
        SectionCard(
            title: L10n.t("最近记录"),
            subtitle: L10n.t("导入成功与失败的结果都会记在这里，也写入运行日志。"),
            symbol: "clock.arrow.circlepath"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if service.records.isEmpty {
                    EmptyStateView(
                        title: L10n.t("还没有导入记录"),
                        message: L10n.t("在监听的文件夹里放入图片或视频后，这里会显示每次导入的结果。"),
                        systemImage: "photo.on.rectangle"
                    )
                    .frame(minHeight: 160)
                } else {
                    ForEach(Array(service.records.prefix(50))) { record in
                        recordRow(record)
                        Divider()
                    }
                    HStack {
                        Spacer()
                        Button(L10n.t("清空记录")) {
                            service.clearRecords()
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private func recordRow(_ record: PhotoImportRecord) -> some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Circle()
                .fill(record.imported ? DS.Tone.good : DS.Tone.critical)
                .frame(width: 7, height: 7)
                .padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.fileName)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(record.summary)
                    .font(.caption)
                    .foregroundStyle(record.imported ? Color.secondary : DS.Tone.critical)
                    .fixedSize(horizontal: false, vertical: true)
                Text(record.path)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: DS.Space.sm)
            VStack(alignment: .trailing, spacing: 2) {
                Text(PhotoImportFormat.fileSize(record.size))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(Self.timeFormatter.string(from: record.finishedAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 2)
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
}
