//
//  BackupView.swift
//  Deep Sleep
//
//  「备份」页：可自定义的备份内容、手动备份、定时备份、自动清理旧备份，
//  以及备份列表、导入 / 导出与恢复。
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct BackupView: View {

    @ObservedObject private var service = BackupCenter.shared

    @State private var restoreCandidate: BackupRecord?
    @State private var deleteCandidate: BackupRecord?
    @State private var showDeleteAlert = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            actionCard
            if let error = service.lastError {
                errorBanner(error)
            }
            contentCard
            scheduleCard
            recordsCard
            if let summary = service.lastRestoreSummary {
                restoreResultCard(summary)
            }
        }
        .onAppear { service.reload() }
        .alert(L10n.t("恢复这个备份？"),
               isPresented: Binding(get: { restoreCandidate != nil },
                                    set: { if !$0 { restoreCandidate = nil } }),
               presenting: restoreCandidate) { record in
            Button(L10n.t("取消"), role: .cancel) { restoreCandidate = nil }
            Button(L10n.t("恢复"), role: .destructive) {
                restoreCandidate = nil
                Task { await service.restoreBackup(record) }
            }
        } message: { record in
            Text(L10n.f("将用这份备份覆盖对应的应用设置、数据与开发者工具文件：{0}。当前内容不会自动保留，确定要恢复吗？", record.fileName))
        }
        .alert(L10n.t("删除这个备份？"),
               isPresented: $showDeleteAlert,
               presenting: deleteCandidate) { record in
            Button(L10n.t("取消"), role: .cancel) { deleteCandidate = nil }
            Button(L10n.t("删除"), role: .destructive) {
                service.deleteBackup(record)
                deleteCandidate = nil
            }
        } message: { record in
            Text(L10n.f("会从备份目录删除「{0}」，删除后不能找回。", record.fileName))
        }
    }

    // MARK: - 操作

    private var actionCard: some View {
        SectionCard(
            title: L10n.t("备份与恢复"),
            subtitle: L10n.t("手动创建一份备份，或导入以前导出的备份文件。"),
            symbol: "archivebox",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task { _ = await service.createBackup() }
                    } label: {
                        Label(L10n.t("立即备份"), systemImage: "plus.circle.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(service.isWorking)

                    Button {
                        importBackup()
                    } label: {
                        Label(L10n.t("导入备份…"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(service.isWorking)

                    Spacer(minLength: 0)

                    if service.isWorking {
                        ProgressView().controlSize(.small)
                    }
                }

                if let message = service.statusMessage {
                    HStack(spacing: 6) {
                        if service.isWorking {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                        Text(message)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }

                Text(L10n.f("备份保存在：{0}", BackupPaths.default().backupDirectory.path))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(L10n.t("关闭")) { service.lastError = nil }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
        }
        .padding(DS.Space.md)
        .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: DS.Radius.control))
    }

    // MARK: - 备份内容

    private var contentCard: some View {
        SectionCard(
            title: L10n.t("备份内容"),
            subtitle: L10n.t("勾选要包含的内容；手动备份与定时备份都使用这里的设置。"),
            symbol: "checklist",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(BackupCategory.allCases.enumerated()), id: \.element.id) { index, category in
                    if index > 0 { Divider() }
                    categoryRow(category)
                }
            }
            .padding(.vertical, 2)

            Text(L10n.t("证书中心、开发者工具配置里可能包含私钥；保存在 macOS 钥匙串里的 DDNS API 凭据不会随备份导出。导出的备份文件请妥善保管。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func categoryRow(_ category: BackupCategory) -> some View {
        Toggle(isOn: Binding(
            get: { service.settings.selectedCategories.contains(category) },
            set: { service.setCategory(category, enabled: $0) }
        )) {
            HStack(alignment: .top, spacing: DS.Space.sm) {
                Image(systemName: category.symbol)
                    .frame(width: 20)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(category.title).font(.body.weight(.medium))
                        if category.isLarge {
                            Text(L10n.t("体积较大"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                    Text(category.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 8)
    }

    // MARK: - 定时与清理

    private var scheduleCard: some View {
        SectionCard(
            title: L10n.t("定时备份与自动清理"),
            subtitle: L10n.t("Deep Sleep 在运行时按计划自动备份所选内容。"),
            symbol: "clock.arrow.circlepath",
            accent: .blue
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Toggle(isOn: Binding(
                    get: { service.settings.scheduleEnabled },
                    set: { service.setScheduleEnabled($0) }
                )) {
                    Text(L10n.t("开启定时备份")).font(.body.weight(.medium))
                }
                .toggleStyle(.switch)

                if service.settings.scheduleEnabled {
                    HStack(spacing: DS.Space.md) {
                        Text(L10n.t("频率")).foregroundStyle(.secondary)
                        Picker("", selection: Binding(
                            get: { service.settings.frequency },
                            set: { service.setFrequency($0) }
                        )) {
                            ForEach(BackupFrequency.allCases) { frequency in
                                Text(frequency.title).tag(frequency)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 180)

                        if service.settings.frequency == .weekly {
                            Picker(L10n.t("星期"), selection: Binding(
                                get: { service.settings.weekday },
                                set: { service.setWeekday($0) }
                            )) {
                                ForEach(1...7, id: \.self) { day in
                                    Text(weekdayName(day)).tag(day)
                                }
                            }
                            .frame(width: 130)
                        }

                        Spacer(minLength: 0)
                    }

                    HStack(spacing: DS.Space.md) {
                        Text(L10n.t("备份时间")).foregroundStyle(.secondary)
                        DatePicker("", selection: timeBinding, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                        Spacer(minLength: 0)
                    }

                    if let next = service.nextScheduledDate {
                        Text(L10n.f("下次自动备份：{0}", formattedDate(next)))
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(L10n.t("未开启定时备份；仍可随时点「立即备份」。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Toggle(isOn: Binding(
                    get: { service.settings.autoCleanup },
                    set: { service.setAutoCleanup($0) }
                )) {
                    Text(L10n.t("自动清理旧备份")).font(.body.weight(.medium))
                }
                .toggleStyle(.switch)

                if service.settings.autoCleanup {
                    Stepper(value: Binding(
                        get: { service.settings.retentionCount },
                        set: { service.setRetentionCount($0) }
                    ), in: 1...365) {
                        Text(L10n.f("保留最近 {0} 份备份，更早的自动删除", service.settings.retentionCount))
                            .font(.callout)
                    }
                    .disabled(service.isWorking)
                }

                Text(L10n.t("数据库类服务在备份和恢复前会自动暂停运行中的 PostgreSQL、MySQL 与 Redis，完成后备份会自动恢复它们。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: service.settings.hour,
                                      minute: service.settings.minute,
                                      second: 0,
                                      of: Date()) ?? Date()
            },
            set: { date in
                let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
                service.setTime(hour: comps.hour ?? 0, minute: comps.minute ?? 0)
            }
        )
    }

    // MARK: - 备份记录

    private var recordsCard: some View {
        SectionCard(
            title: L10n.t("备份记录"),
            subtitle: L10n.t("可恢复、导出到其他位置，或删除不再需要的备份。"),
            symbol: "clock.arrow.circlepath",
            accent: .purple,
            accessory: AnyView(
                Button {
                    importBackup()
                } label: {
                    Label(L10n.t("导入备份…"), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(service.isWorking)
            )
        ) {
            if service.records.isEmpty {
                emptyRecords
            } else {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    ForEach(service.records) { record in
                        backupRow(record)
                        if record.id != service.records.last?.id { Divider() }
                    }
                }
            }
        }
    }

    private var emptyRecords: some View {
        VStack(spacing: DS.Space.sm) {
            Image(systemName: "archivebox")
                .font(.system(size: 30))
                .foregroundStyle(.tertiary)
            Text(L10n.t("还没有备份"))
                .font(.body.weight(.medium))
                .foregroundStyle(.secondary)
            Text(L10n.t("点上方「立即备份」创建第一份备份，或导入以前导出的备份文件。"))
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DS.Space.lg)
    }

    private func backupRow(_ record: BackupRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Text(record.fileName)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: DS.Space.sm)
                Text(ByteCountFormatter.string(fromByteCount: record.sizeBytes, countStyle: .file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            HStack(spacing: 8) {
                Text(formattedDate(record.createdAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !record.categories.isEmpty {
                    Text("·").foregroundStyle(.tertiary)
                    Text(record.categories.map(\.title).joined(separator: L10n.t("、")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: DS.Space.sm) {
                Button {
                    restoreCandidate = record
                } label: {
                    Label(L10n.t("恢复"), systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(service.isWorking)

                Button {
                    exportBackup(record)
                } label: {
                    Label(L10n.t("导出…"), systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(service.isWorking)

                Spacer(minLength: 0)

                Button(role: .destructive) {
                    deleteCandidate = record
                    showDeleteAlert = true
                } label: {
                    Label(L10n.t("删除"), systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(service.isWorking)
            }
        }
        .padding(.vertical, 4)
    }

    private func restoreResultCard(_ summary: BackupRestoreSummary) -> some View {
        SectionCard(
            title: L10n.t("上次恢复结果"),
            subtitle: L10n.f("恢复了 {0} 类内容、{1} 个文件。", summary.categories.count, summary.fileCount),
            symbol: "checkmark.circle",
            accent: .green
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(summary.categories.map(\.title).joined(separator: L10n.t("、")))
                    .font(.callout)
                ForEach(Array(summary.notes.enumerated()), id: \.offset) { _, note in
                    Text("• " + note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if summary.requiresRestart {
                    Text(L10n.t("部分恢复内容需要重新启动 Deep Sleep 后完全生效。"))
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    // MARK: - 面板与格式化

    private func importBackup() {
        let panel = NSOpenPanel()
        panel.title = L10n.t("导入备份")
        panel.allowedContentTypes = [.zip]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let record = try service.importBackup(from: url)
                service.lastError = nil
                service.note(L10n.f("已导入备份：{0}", record.fileName))
            } catch {
                service.lastError = error.localizedDescription
            }
        }
    }

    private func exportBackup(_ record: BackupRecord) {
        let panel = NSSavePanel()
        panel.title = L10n.t("导出备份")
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = record.fileName
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try service.exportBackup(record, to: url)
                service.lastError = nil
                service.note(L10n.f("已导出备份到：{0}", url.path))
            } catch {
                service.lastError = error.localizedDescription
            }
        }
    }

    private func weekdayName(_ weekday: Int) -> String {
        let symbols = Calendar.current.weekdaySymbols
        let index = min(max(weekday - 1, 0), symbols.count - 1)
        return symbols[index]
    }

    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
