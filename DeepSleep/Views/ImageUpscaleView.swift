//
//  ImageUpscaleView.swift
//  Deep Sleep
//
//  「图片超分」页面：批量放大图片，算法可选。
//
//  四种算法的差别写在界面上，因为它们的**用途**不一样：
//    - 神经网络超分：系统自带 ML 模型，放大后保留更多细节。但只支持 4 倍，
//      且输入边长不超过 1920 像素（系统限制，超了会明确报错）。
//    - Lanczos / 双三次 / 最近邻：纯插值，倍数任意。
//      最近邻不插值，只复制像素 —— 适合看像素放大后的原始结构。
//
//  交互上的三个决定：
//    - 放大是**本地计算**，不需要联网、不需要额外权限；
//    - 结果默认存成 PNG（无损）。存 JPEG 会让已经有损压缩过的图片
//      再糊一代，那不是用户想要的；
//    - 一次可以加多张图，队列按算法自动分配同时跑几张 —— 见 UpscaleQueueRunner。
//
//  2026-11 界面换新：
//    - 间距、圆角走 DS.Space / DS.Radius。
//    - 倍数用原生 Stepper，算法用原生 Picker(.segmented)。
//    - 批次进行中时每个任务有自己的状态与取消入口；取消只放弃本次结果，
//      不假装已经算完（底层计算不感知取消，只能等它自己结束）。
//

import SwiftUI
import AppKit

struct ImageUpscaleView: View {

    @StateObject private var runner = UpscaleQueueRunner()

    @State private var method: UpscaleMethod = .lanczos
    @State private var factor: Int = 2

    /// 手动改过并发数之后，就不再跟随算法自动调整。
    @State private var concurrencyManual = false
    @State private var manualConcurrency = 2

    /// 结果预览（只预览当前选中的那张）。
    @State private var previewJobID: UUID?
    @State private var previewImage: CGImage?
    @State private var lastError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            sourceCard
            methodCard
            queueCard
        }
        .pageLayout()
        .onAppear {
            runner.setMethod(method)
        }
        .onChange(of: method) { _, newValue in
            runner.setMethod(newValue)
            // 切算法时把倍数拉到该算法支持的范围内 ——
            // 停在不支持的倍数上，按钮会一直报错。
            if !method.supportedFactors.contains(factor) {
                factor = method.supportedFactors.first ?? 2
            }
        }
    }

    // MARK: - 原图

    private var sourceCard: some View {
        SectionCard(
            title: L10n.t("图片"),
            subtitle: L10n.t("可以一次选多张。放大在本机算，不联网、不需要额外权限。"),
            symbol: "photo",
            accessory: AnyView(
                Button {
                    pickSources()
                } label: {
                    Label("添加图片…", systemImage: "plus")
                }
            )
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                LabeledContent(L10n.t("输出位置")) {
                    HStack(spacing: DS.Space.sm) {
                        Text(outputDirectoryText)
                            .font(.callout)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: DS.Space.sm)
                        Button("更改…") { pickOutputDirectory() }
                        if runner.outputDirectory != nil {
                            Button("与原图同放") {
                                runner.outputDirectory = nil
                            }
                        }
                    }
                }
            }
        }
    }

    private var outputDirectoryText: String {
        runner.outputDirectory?.path ?? L10n.t("与原图放在同一目录")
    }

    // MARK: - 算法

    private var methodCard: some View {
        SectionCard(
            title: L10n.t("放大方式"),
            subtitle: method.detail,
            symbol: "wand.and.stars"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Picker(L10n.t("算法"), selection: $method) {
                    ForEach(UpscaleMethod.allCases) { m in
                        Text(m.title).tag(m)
                    }
                }
                .pickerStyle(.segmented)

                LabeledContent(L10n.t("倍数")) {
                    Stepper(value: factorBinding, in: factorRange, step: 1) {
                        Text(L10n.f("{0} 倍", factor))
                            .font(.body)
                            .monospacedDigit()
                    }
                    .controlSize(.small)
                }

                if method.needsModelDownload {
                    Text("第一次用神经网络超分，系统可能要先下载模型。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                concurrencyRow

                HStack(spacing: DS.Space.sm) {
                    Button {
                        addCurrentSources()
                    } label: {
                        Label("加入队列", systemImage: "plus")
                    }
                    .disabled(sourcesToAdd.isEmpty)

                    Button {
                        runner.cancelAll()
                    } label: {
                        Label("取消全部", systemImage: "xmark.circle")
                    }
                    .disabled(!runner.summary.hasUnfinished)

                    Spacer(minLength: DS.Space.sm)

                    StatusPill(text: batchStatusText,
                               isActive: runner.isBatchRunning,
                               color: batchStatusColor)
                }
            }
        }
    }

    /// 并发数一行。默认由算法自动定，用户可以手动改。
    private var concurrencyRow: some View {
        LabeledContent(L10n.t("同时处理")) {
            HStack(spacing: DS.Space.sm) {
                if concurrencyManual {
                    Stepper(value: $manualConcurrency, in: 1...8, step: 1) {
                        Text(L10n.f("{0} 张", manualConcurrency))
                            .font(.body)
                            .monospacedDigit()
                    }
                    .controlSize(.small)
                    .onChange(of: manualConcurrency) { _, newValue in
                        runner.isConcurrencyManual = true
                        runner.maxConcurrent = newValue
                    }
                    Button("自动") {
                        concurrencyManual = false
                        runner.useAutomaticConcurrency()
                    }
                    .controlSize(.small)
                } else {
                    Text(L10n.f("{0} 张（按算法自动）", runner.effectiveConcurrency))
                        .font(.body)
                        .monospacedDigit()
                    Button("手动") {
                        concurrencyManual = true
                        manualConcurrency = runner.effectiveConcurrency
                        runner.isConcurrencyManual = true
                        runner.maxConcurrent = manualConcurrency
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    // MARK: - 队列

    private var queueCard: some View {
        SectionCard(
            title: L10n.t("队列"),
            subtitle: queueSubtitle,
            symbol: "list.bullet.rectangle",
            accessory: AnyView(
                Button {
                    runner.clearFinished()
                } label: {
                    Label("清除已完成", systemImage: "trash")
                }
                .disabled(runner.jobs.allSatisfy { !$0.state.isFinished })
            )
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if let lastError {
                    HStack(alignment: .top, spacing: DS.Space.sm) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(DS.Tone.critical)
                            .font(.system(size: 11, weight: .semibold))
                        Text(lastError)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }

                if runner.jobs.isEmpty {
                    EmptyStateView(
                        title: L10n.t("队列是空的"),
                        message: L10n.t("选几张图片加进来，可以一起跑。"),
                        systemImage: "photo.stack"
                    )
                    .frame(minHeight: 160)
                } else {
                    summaryRow
                    ForEach(runner.jobs) { job in
                        jobRow(job)
                    }
                }

                if let previewJobID,
                   let job = runner.jobs.first(where: { $0.id == previewJobID }),
                   job.state == .succeeded {
                    previewSection(job)
                }
            }
        }
    }

    private var summaryRow: some View {
        let summary = runner.summary
        return HStack(spacing: DS.Space.sm) {
            Text(L10n.f("共 {0} 张", summary.total))
                .font(.callout)
                .monospacedDigit()
            if summary.succeeded > 0 {
                Tag(text: L10n.f("完成 {0}", summary.succeeded), color: DS.Tone.good)
            }
            if summary.failed > 0 {
                Tag(text: L10n.f("失败 {0}", summary.failed), color: DS.Tone.critical)
            }
            if summary.cancelled > 0 {
                Tag(text: L10n.f("取消 {0}", summary.cancelled), color: DS.Tone.idle)
            }
            Spacer(minLength: 0)
        }
    }

    private func jobRow(_ job: UpscaleJob) -> some View {
        HStack(spacing: DS.Space.md) {
            Image(systemName: job.state == .succeeded ? "checkmark.circle.fill" : "photo")
                .foregroundStyle(job.state == .succeeded ? DS.Tone.good : DS.Tone.info)
                .font(.system(size: 13))

            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(job.sourceURL.lastPathComponent)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(jobDetail(job))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: DS.Space.sm)

            StatusPill(text: job.stateLabel,
                       isActive: job.state == .running,
                       color: jobStateColor(job))

            if job.state == .running || job.state == .queued {
                Button(role: .cancel) {
                    runner.cancel(id: job.id)
                } label: {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.plain)
                .help(L10n.t("取消这张"))
            } else if job.state == .succeeded {
                Button {
                    runner.reveal(job)
                } label: {
                    Image(systemName: "folder")
                }
                .buttonStyle(.plain)
                .help(L10n.t("在访达中显示"))
            }

            Button(role: .destructive) {
                runner.remove(id: job.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .help(L10n.t("从队列移除"))
        }
        .padding(.vertical, DS.Space.xs)
        .contentShape(Rectangle())
        .onTapGesture {
            select(job)
        }
    }

    /// 任务下面那行小字。
    private func jobDetail(_ job: UpscaleJob) -> String {
        switch job.state {
        case .failed(let reason):
            return reason
        case .succeeded:
            if let elapsed = job.elapsed {
                return L10n.f("{0} · 耗时 {1} 秒", job.outputURL.lastPathComponent,
                              String(format: "%.2f", elapsed))
            }
            return job.outputURL.lastPathComponent
        case .cancelled:
            return L10n.t("已取消，结果没有写盘")
        case .queued:
            return L10n.f("{0} · {1} 倍", job.outputURL.lastPathComponent, job.factor)
        case .running:
            return L10n.f("{0} · {1} 倍", job.outputURL.lastPathComponent, job.factor)
        }
    }

    private func jobStateColor(_ job: UpscaleJob) -> Color {
        switch job.state {
        case .queued:    return DS.Tone.idle
        case .running:   return DS.Tone.info
        case .succeeded: return DS.Tone.good
        case .failed:    return DS.Tone.critical
        case .cancelled: return DS.Tone.idle
        }
    }

    // MARK: - 预览

    @ViewBuilder
    private func previewSection(_ job: UpscaleJob) -> some View {
        Divider()
        VStack(alignment: .leading, spacing: DS.Space.md) {
            Text(L10n.t("结果"))
                .font(.headline)
            if let previewImage {
                Image(decorative: previewImage, scale: 1, orientation: .up)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 320)
                    .frame(maxWidth: .infinity)
                    .background(Color.primary.opacity(0.04),
                                in: RoundedRectangle(cornerRadius: DS.Radius.control,
                                                     style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                            .strokeBorder(DS.Tone.hairline)
                    )
                HStack(spacing: DS.Space.sm) {
                    Text(L10n.f("输出到 {0}", job.outputURL.path))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: DS.Space.sm)
                    Button {
                        runner.reveal(job)
                    } label: {
                        Label("在访达中显示", systemImage: "folder")
                    }
                }
            } else {
                Text(L10n.t("读不出这张放大后的图。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - 状态文案

    private var queueSubtitle: String {
        guard !runner.jobs.isEmpty else {
            return L10n.t("加进来的图片在这里排队，按算法自动分配同时跑几张。")
        }
        return L10n.f("共 {0} 张，按算法自动分配同时跑几张。",
                      runner.summary.total)
    }

    private var batchStatusText: String {
        let summary = runner.summary
        if !runner.isBatchRunning {
            return summary.succeeded > 0 ? L10n.t("已完成") : L10n.t("待处理")
        }
        if summary.running > 0 {
            return L10n.f("处理中（{0}）", summary.running)
        }
        return L10n.t("排队中")
    }

    private var batchStatusColor: Color {
        let summary = runner.summary
        if runner.isBatchRunning { return DS.Tone.info }
        if summary.failed > 0 { return DS.Tone.caution }
        return summary.succeeded > 0 ? DS.Tone.good : DS.Tone.idle
    }

    // MARK: - 倍数绑定

    /// Stepper 的取值范围。神经网络超分只支持 4 倍，范围就是 4...4。
    private var factorRange: ClosedRange<Int> {
        let factors = method.supportedFactors
        let low = factors.min() ?? 1
        let high = factors.max() ?? low
        return low...high
    }

    /// Stepper 只能给出范围内的整数；不同算法支持的倍数集合可能不是连续的，
    /// 这里落到该算法真正支持的那个倍数上。
    private var factorBinding: Binding<Int> {
        Binding(
            get: { factor },
            set: { newValue in
                let supported = method.supportedFactors
                if supported.contains(newValue) {
                    factor = newValue
                    return
                }
                guard let nearest = supported.min(by: { abs($0 - newValue) < abs($1 - newValue) }) else {
                    return
                }
                factor = nearest
            }
        )
    }

    // MARK: - 动作

    /// 已选但还没进队列的图片。
    @State private var pendingSources: [URL] = []

    private var sourcesToAdd: [URL] { pendingSources }

    private func pickSources() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .bmp, .gif]
        panel.message = L10n.t("选要放大的图片")
        panel.prompt = L10n.t("选择")

        guard panel.runModal() == .OK else { return }
        pendingSources = panel.urls
        addCurrentSources()
    }

    private func addCurrentSources() {
        guard !pendingSources.isEmpty else { return }
        runner.add(urls: pendingSources, method: method, factor: factor)
        pendingSources = []
    }

    private func pickOutputDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = L10n.t("选一个放放大结果的文件夹")
        panel.prompt = L10n.t("选择")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        runner.outputDirectory = url
    }

    /// 点一行看它的结果。
    private func select(_ job: UpscaleJob) {
        previewJobID = job.id
        previewImage = nil
        lastError = nil
        guard job.state == .succeeded else { return }
        do {
            previewImage = try ImageUpscaler.loadImage(at: job.outputURL)
        } catch {
            lastError = error.localizedDescription
        }
    }
}
