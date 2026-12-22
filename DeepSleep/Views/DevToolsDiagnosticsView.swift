//
//  DevToolsDiagnosticsView.swift
//  Deep Sleep
//
//  开发者工具「诊断与修复」页：先检查目录权限、软件包、服务配置与端口、站点证书、
//  hosts 同步状态，再给出问题清单。修复按钮不会直接执行：它会先弹出一张清单，
//  把每一项要做的操作（哪个文件改什么权限、结束哪个端口的哪个进程、重启哪些服务）
//  逐条列给用户，确认后才动手。
//

import SwiftUI
import AppKit

private let diagnosticsPanelBackground = Color(nsColor: .controlBackgroundColor).opacity(0.55)

struct DevToolsDiagnosticsView: View {

    @ObservedObject var service: DevToolsService

    @State private var report: DevDiagnosticReport?
    @State private var isScanning = false
    @State private var isRepairing = false
    @State private var showConfirmation = false
    @State private var results: [DevRepairResult]?
    @State private var scanError: String?

    init(service: DevToolsService = .shared) {
        self.service = service
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header

                if let scanError {
                    HStack(spacing: 8) {
                        Image(systemName: "xmark.octagon")
                            .foregroundStyle(.red)
                        Text(scanError)
                            .font(.callout)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
                }

                if isScanning && report == nil {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("正在检查开发者工具的状态…"))
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(diagnosticsPanelBackground))
                }

                if let report {
                    summaryCard(report)

                    if let results {
                        resultsSection(results)
                    }

                    if report.issues.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                                .font(.title2)
                            Text(L10n.t("目录权限、软件包、服务配置、端口、站点证书与 hosts 同步均未发现问题。"))
                                .font(.callout)
                        }
                        .padding(16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.green.opacity(0.08)))
                    } else {
                        ForEach(DevDiagnosticCategory.allCases, id: \.self) { category in
                            let issues = report.issues.filter { $0.category == category }
                            if !issues.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 6) {
                                        Image(systemName: category.symbolName)
                                            .foregroundStyle(.secondary)
                                        Text(category.title)
                                            .font(.headline)
                                        Text("\(issues.count)")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    ForEach(issues) { issue in
                                        issueCard(issue, report: report)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .task {
            if report == nil { await scan() }
        }
        .sheet(isPresented: $showConfirmation) {
            if let report {
                DevDiagnosticsConfirmationSheet(
                    report: report,
                    onCancel: { showConfirmation = false },
                    onConfirm: { selected in
                        showConfirmation = false
                        Task { await executeRepairs(selected) }
                    })
                .id(report.generatedAt)
            }
        }
    }

    // MARK: 头部

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("诊断与修复"))
                    .font(.title2.bold())
                Text(L10n.t("检查开发者工具的权限、软件包、服务配置、端口占用、站点证书与 hosts 同步状态。修复前会先列出全部操作，确认后才执行。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 8) {
                Button {
                    Task { await scan() }
                } label: {
                    Label(isScanning ? L10n.t("正在检查…") : L10n.t("重新诊断"), systemImage: "stethoscope")
                }
                .disabled(isScanning || isRepairing)

                if let report, !report.repairs.isEmpty {
                    Button {
                        showConfirmation = true
                    } label: {
                        Label(L10n.f("一键修复（{0} 项）", report.repairs.count), systemImage: "wrench.and.screwdriver")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isScanning || isRepairing)
                }
            }
        }
    }

    // MARK: 摘要

    private func summaryCard(_ report: DevDiagnosticReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: report.issues.isEmpty ? "checkmark.circle.fill" : "info.circle.fill")
                    .foregroundStyle(report.issues.isEmpty ? .green : (report.criticalCount > 0 ? .red : .orange))
                Text(report.summary)
                    .font(.callout.weight(.medium))
                Spacer()
                Text(report.generatedAt.formatted(date: .omitted, time: .standard))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            if isRepairing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(L10n.t("正在执行修复操作，并把每一步写入日志…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if report.issues.contains(where: { $0.repairIDs.isEmpty }) {
                Text(L10n.t("没有修复按钮的问题需要你按提示手动处理，自动修复不会碰它们。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(diagnosticsPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
    }

    // MARK: 问题卡片

    private func issueCard(_ issue: DevDiagnosticIssue, report: DevDiagnosticReport) -> some View {
        let tint = severityColor(issue.severity)
        let repairTitles = issue.repairIDs.compactMap { id in
            report.repairs.first(where: { $0.id == id })?.title
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: severitySymbol(issue.severity))
                    .foregroundStyle(tint)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 4) {
                    Text(issue.title)
                        .font(.callout.weight(.semibold))
                    if !issue.detail.isEmpty {
                        Text(issue.detail)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let suggestion = issue.suggestion, !suggestion.isEmpty {
                        Text(suggestion)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !repairTitles.isEmpty {
                        Text(L10n.f("将执行：{0}", repairTitles.joined(separator: "、")))
                            .font(.caption)
                            .foregroundStyle(Color.accentColor)
                    } else {
                        Text(L10n.t("需要手动处理"))
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 0)
                Text(severityTitle(issue.severity))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(tint.opacity(0.14)))
                    .foregroundStyle(tint)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(diagnosticsPanelBackground))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(tint.opacity(0.22)))
    }

    // MARK: 执行结果

    private func resultsSection(_ results: [DevRepairResult]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("上次修复结果"))
                .font(.headline)
            ForEach(results) { result in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: result.succeeded ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundStyle(result.succeeded ? .green : .red)
                        .frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.title)
                            .font(.callout.weight(.medium))
                        Text(result.message)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(diagnosticsPanelBackground))
            }
        }
    }

    // MARK: 行为

    private func scan() async {
        guard !isScanning, !isRepairing else { return }
        isScanning = true
        scanError = nil
        report = await service.runDevDiagnostics()
        isScanning = false
    }

    private func executeRepairs(_ actions: [DevRepairAction]) async {
        guard !isRepairing, !isScanning, !actions.isEmpty else { return }
        isRepairing = true
        scanError = nil
        results = await service.applyDiagnosticRepairs(actions)
        isRepairing = false
        // 修完立刻复诊一遍，界面上的问题清单与修复清单跟着刷新；
        // 上次执行结果单独保留，用户可以对照复诊结果看哪一项没修好。
        await scan()
    }

    private func severityTitle(_ severity: DevDiagnosticSeverity) -> String {
        switch severity {
        case .critical: return L10n.t("严重")
        case .warning:  return L10n.t("注意")
        case .info:     return L10n.t("信息")
        }
    }

    private func severitySymbol(_ severity: DevDiagnosticSeverity) -> String {
        switch severity {
        case .critical: return "exclamationmark.octagon.fill"
        case .warning:  return "exclamationmark.triangle.fill"
        case .info:     return "info.circle"
        }
    }

    private func severityColor(_ severity: DevDiagnosticSeverity) -> Color {
        switch severity {
        case .critical: return .red
        case .warning:  return .orange
        case .info:     return .secondary
        }
    }
}

// MARK: - 修复前二次确认

struct DevDiagnosticsConfirmationSheet: View {

    let report: DevDiagnosticReport
    let onCancel: () -> Void
    let onConfirm: ([DevRepairAction]) -> Void

    @State private var selectedIDs: Set<String>

    init(report: DevDiagnosticReport,
         onCancel: @escaping () -> Void,
         onConfirm: @escaping ([DevRepairAction]) -> Void) {
        self.report = report
        self.onCancel = onCancel
        self.onConfirm = onConfirm
        _selectedIDs = State(initialValue: Set(report.repairs.map(\.id)))
    }

    private var selectedActions: [DevRepairAction] {
        report.repairs.filter { selectedIDs.contains($0.id) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.t("确认执行修复"))
                    .font(.title3.bold())
                Text(L10n.t("勾选要执行的操作，不需要的项取消勾选即可；未勾选的操作不会执行。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Text(L10n.f("共 {0} 项，已选择 {1} 项", report.repairs.count, selectedActions.count))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button(L10n.t("全选")) {
                    selectedIDs = Set(report.repairs.map(\.id))
                }
                .disabled(selectedIDs.count == report.repairs.count)
                Button(L10n.t("全不选")) {
                    selectedIDs = []
                }
                .disabled(selectedIDs.isEmpty)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(report.repairs.enumerated()), id: \.element.id) { index, action in
                        let isSelected = selectedIDs.contains(action.id)
                        Button {
                            if isSelected {
                                selectedIDs.remove(action.id)
                            } else {
                                selectedIDs.insert(action.id)
                            }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                Text("\(index + 1)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(Color.accentColor.opacity(isSelected ? 0.15 : 0.05)))
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(action.title)
                                        .font(.callout.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(action.detail)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(Color(nsColor: .controlBackgroundColor).opacity(isSelected ? 0.55 : 0.25)))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(isSelected ? Color.accentColor.opacity(0.35) : Color.clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity(isSelected ? 1 : 0.62)
                    }
                }
                .padding(.trailing, 2)
            }

            Text(L10n.t("只有勾选的操作会修改本机文件、权限或进程（包括结束上面列出的占用端口进程、重启列出的服务）；执行过程与结果会写入应用日志。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(L10n.f("确认执行所选（{0} 项）", selectedActions.count)) {
                    onConfirm(selectedActions)
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(selectedActions.isEmpty)
            }
        }
        .padding(22)
        .frame(width: 640, height: 540)
    }
}
