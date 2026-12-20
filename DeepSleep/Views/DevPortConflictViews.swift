//
//  DevPortConflictViews.swift
//  Deep Sleep
//
//  端口占用错误旁的「强制退出」按钮、二次确认与退出进度弹窗。
//
//  交互顺序：
//    1. 错误旁边点「强制退出」
//    2. 弹确认框，说明占用进程与 5 秒规则，确认后才会动手
//    3. 进度弹窗：前 5 秒请求正常退出（SIGTERM），还没退出就强制 SIGKILL
//

import SwiftUI

// MARK: - 进度模型

@MainActor
final class DevPortTerminationModel: ObservableObject {

    @Published private(set) var phase: DevPortTerminationProgress.Phase = .normalExit
    @Published private(set) var progress: Double = 0
    @Published private(set) var normalRemaining: TimeInterval = DevPortTerminationRunner.normalGraceSeconds
    @Published private(set) var alivePIDs: [Int32] = []
    @Published private(set) var outcome: DevPortTerminationOutcome?
    @Published private(set) var failureText: String?

    let conflict: DevPortConflict
    private var didStart = false

    init(conflict: DevPortConflict) {
        self.conflict = conflict
    }

    var isFinished: Bool { outcome != nil }

    /// 界面用的进度：正常退出阶段占 0...0.85，强制退出阶段跳至 0.92，结束为 1。
    var displayProgress: Double {
        switch phase {
        case .normalExit:
            return min(1, max(0, progress)) * 0.85
        case .forceKill:
            return 0.92
        case .finished, .failed:
            return 1
        }
    }

    var statusTitle: String {
        switch phase {
        case .normalExit: return L10n.t("正在请求正常退出")
        case .forceKill: return L10n.t("正在强制退出")
        case .finished:   return L10n.t("进程已退出")
        case .failed:     return L10n.t("部分进程未能退出")
        }
    }

    var statusDetail: String {
        switch phase {
        case .normalExit:
            let seconds = max(0, Int(ceil(normalRemaining)))
            return L10n.f("已发送正常退出请求，正在等待进程结束；{0} 秒后仍未退出将强制结束。", seconds)
        case .forceKill:
            return L10n.t("5 秒内没有退出，正在发送 SIGKILL 强制结束进程。")
        case .finished:
            if let outcome, !outcome.forcedKilled.isEmpty {
                return L10n.t("进程已强制退出。")
            }
            return L10n.t("进程已正常退出。")
        case .failed:
            return L10n.t("有进程未能退出，端口可能仍被占用。")
        }
    }

    /// 跑退出流程。同一个模型只启动一次。
    func run() async {
        guard !didStart else { return }
        didStart = true
        let runner = DevPortTerminationRunner(driver: .live)
        let result = await runner.run(conflict) { [weak self] progress in
            guard let self else { return }
            self.phase = progress.phase
            self.progress = progress.progress
            self.normalRemaining = progress.normalRemaining
            self.alivePIDs = progress.alivePIDs
        }
        outcome = result
        phase = result.succeeded ? .finished : .failed
        progress = 1
        normalRemaining = 0
        if !result.failed.isEmpty {
            failureText = result.failed.keys.sorted().map { pid in
                let who = conflict.occupants.first { $0.pid == pid }?.name ?? "PID \(pid)"
                return "\(who) (PID \(pid))：\(result.failed[pid] ?? "")"
            }.joined(separator: "\n")
        }
    }
}

// MARK: - 进度弹窗

struct DevPortTerminationProgressSheet: View {

    @StateObject private var model: DevPortTerminationModel
    @Environment(\.dismiss) private var dismiss
    private let onOutcome: (Bool) -> Void

    init(conflict: DevPortConflict, onOutcome: @escaping (Bool) -> Void) {
        _model = StateObject(wrappedValue: DevPortTerminationModel(conflict: conflict))
        self.onOutcome = onOutcome
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(L10n.t("退出占用端口的进程"))
                    .font(.title3.weight(.semibold))
                Text(L10n.f("端口 {0}", model.conflict.port))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: DS.Space.xs) {
                ForEach(model.conflict.occupants) { occupant in
                    HStack(spacing: DS.Space.xs) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(DS.Tone.caution)
                        Text(occupant.summary)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                    }
                }
            }

            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Text(model.statusTitle)
                        .font(.callout.weight(.medium))
                    Spacer()
                    if model.phase == .normalExit {
                        Text(L10n.f("还剩 {0} 秒", max(0, Int(ceil(model.normalRemaining)))))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                ProgressView(value: model.displayProgress, total: 1)
                    .progressViewStyle(.linear)
                    .tint(model.phase == .failed
                          ? DS.Tone.critical
                          : (model.phase == .finished ? DS.Tone.good : DS.Tone.info))

                Text(model.statusDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let failureText = model.failureText {
                    Text(failureText)
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }

            HStack(spacing: DS.Space.sm) {
                if !model.isFinished {
                    ProgressView()
                        .controlSize(.small)
                    Text(L10n.t("请等待退出流程完成"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if model.isFinished {
                    Button(L10n.t("完成")) {
                        onOutcome(model.outcome?.succeeded ?? false)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 520)
        .task { await model.run() }
        .onChange(of: model.outcome) { _, newValue in
            if let newValue { onOutcome(newValue.succeeded) }
        }
        .interactiveDismissDisabled(!model.isFinished)
    }
}

// MARK: - 错误旁边的按钮（含二次确认）

struct DevPortConflictActionButton: View {

    let conflict: DevPortConflict
    @ObservedObject var service: DevToolsService

    @State private var confirming = false
    @State private var terminating = false
    @State private var succeeded = false

    var body: some View {
        Button(L10n.t("强制退出")) {
            confirming = true
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(DS.Tone.critical)
        .fixedSize()
        .help(L10n.t("退出占用该端口的进程"))
        .alert(L10n.t("强制退出占用端口的进程？"), isPresented: $confirming) {
            Button(L10n.t("取消"), role: .cancel) {}
            Button(L10n.t("强制退出"), role: .destructive) {
                succeeded = false
                // 等确认框收起再开进度弹窗，避免同一帧切换两个 presentation。
                Task { @MainActor in
                    terminating = true
                }
            }
        } message: {
            Text(L10n.f("端口 {0} 正被 {1} 占用。会先请求正常退出，5 秒后仍未退出将强制结束进程，未保存的数据可能丢失。",
                        conflict.port, conflict.details))
        }
        .sheet(isPresented: $terminating, onDismiss: {
            if succeeded {
                service.resolvePortConflict(conflict)
            }
        }) {
            DevPortTerminationProgressSheet(conflict: conflict) { ok in
                succeeded = ok
            }
        }
    }
}
