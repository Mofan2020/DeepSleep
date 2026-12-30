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
    @State private var recordPage = 0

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
            for path in service.folderPaths {
                service.checkFolder(path: path)
            }
        }
        .onChange(of: service.records.count) { _, _ in
            let pages = max(1, Int(ceil(Double(service.records.count) / Double(PhotoImportArchive.recordsPageSize))))
            if recordPage >= pages { recordPage = max(0, pages - 1) }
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
                Text(L10n.t("监听一个或多个文件夹（含子文件夹），把新放入的图片与视频静默导入系统「照片」的默认图库；导入成功后按设置把源文件移到废纸篓。"))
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
            subtitle: L10n.t("可以同时监听多个文件夹。添加文件夹后会立即检查它的访问权限并做基线：文件夹里已有的图片与视频不会导入，之后新放入的才会。"),
            symbol: "folder"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        pickFolder()
                    } label: {
                        Label(L10n.t("添加文件夹…"), systemImage: "folder.badge.plus")
                    }
                    .controlSize(.small)

                    if service.isWatching {
                        Button {
                            Task { await service.scanAndProcess() }
                        } label: {
                            if service.isScanning {
                                ProgressView().controlSize(.small)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .controlSize(.small)
                        .disabled(service.isScanning)
                        .help(L10n.t("立即扫描"))

                        Button {
                            service.stopWatching()
                        } label: {
                            Image(systemName: "stop.circle")
                        }
                        .controlSize(.small)
                        .help(L10n.t("停止监听"))
                    } else if !service.folderPaths.isEmpty {
                        Button {
                            service.resumeWatching()
                        } label: {
                            Label(L10n.t("开始监听"), systemImage: "play.circle")
                        }
                        .controlSize(.small)
                        .help(L10n.t("重新开始监听这些文件夹"))
                    }
                    Spacer()
                }

                if service.folderPaths.isEmpty {
                    Text(L10n.t("还没有选择监听文件夹。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(spacing: 0) {
                        ForEach(service.folderPaths, id: \.self) { path in
                            folderRow(path)
                            Divider()
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                        .fill(Color.primary.opacity(0.03)))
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

    private func folderRow(_ path: String) -> some View {
        let access = service.folderAccesses[path]
        return HStack(alignment: .top, spacing: DS.Space.sm) {
            Image(systemName: "folder.fill")
                .font(.system(size: 11))
                .foregroundStyle(DS.Tone.info)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(path)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                if let access {
                    HStack(spacing: 6) {
                        StatusPill(
                            text: access.isUsable ? L10n.t("可读写") : L10n.t("权限不足"),
                            isActive: access.isUsable,
                            color: access.isUsable ? DS.Tone.good : DS.Tone.critical
                        )
                        if !access.isUsable && access.exists && access.isDirectory {
                            Text(access.readable ? L10n.t("可读") : L10n.t("不可读"))
                                .font(.caption2)
                                .foregroundStyle(access.readable ? .secondary : DS.Tone.critical)
                            Text(access.writable ? L10n.t("可写") : L10n.t("不可写"))
                                .font(.caption2)
                                .foregroundStyle(access.writable ? .secondary : DS.Tone.critical)
                        }
                    }
                    if let message = access.message {
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(DS.Tone.critical)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: DS.Space.sm)
            Button {
                service.removeFolder(path: path)
            } label: {
                Image(systemName: "minus.circle")
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help(L10n.t("移除"))
        }
        .padding(.horizontal, DS.Space.md)
        .padding(.vertical, DS.Space.sm)
    }

    private func pickFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = true
        panel.prompt = L10n.t("选择")
        panel.message = L10n.t("选择要被监听的文件夹（可多选）")
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        guard !paths.isEmpty else { return }
        Task {
            for path in paths {
                _ = await service.startWatching(folderPath: path)
            }
        }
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
                    ForEach(pageRecords) { record in
                        recordRow(record)
                        Divider()
                    }
                    recordsPagination
                    HStack {
                        Spacer()
                        Button(L10n.t("清空记录")) {
                            service.clearRecords()
                            recordPage = 0
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var pageCount: Int {
        max(1, Int(ceil(Double(service.records.count) / Double(PhotoImportArchive.recordsPageSize))))
    }

    private var pageRecords: ArraySlice<PhotoImportRecord> {
        let size = PhotoImportArchive.recordsPageSize
        let start = min(recordPage * size, service.records.count)
        let end = min(start + size, service.records.count)
        return service.records[start..<end]
    }

    private var recordsPagination: some View {
        HStack(spacing: DS.Space.sm) {
            Button {
                recordPage = max(0, recordPage - 1)
            } label: {
                Image(systemName: "chevron.left")
            }
            .controlSize(.small)
            .disabled(recordPage <= 0)
            .help(L10n.t("上一页"))

            Text(L10n.f("第 {0} / {1} 页 · 共 {2} 条", recordPage + 1, pageCount, service.records.count))
                .font(.caption)
                .foregroundStyle(.secondary)

            Button {
                recordPage = min(pageCount - 1, recordPage + 1)
            } label: {
                Image(systemName: "chevron.right")
            }
            .controlSize(.small)
            .disabled(recordPage >= pageCount - 1)
            .help(L10n.t("下一页"))

            Spacer()
        }
        .padding(.vertical, 4)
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
