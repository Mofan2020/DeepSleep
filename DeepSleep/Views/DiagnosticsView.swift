//
//  DiagnosticsView.swift
//  Deep Sleep
//
//  设备诊断页：跑一次全面体检，按分组展示结论与处理建议。
//
//  界面约定：
//    - 顶部一句话结论 + 严重度配色；有问题的问题排在最前面。
//    - 正常项默认折叠 —— 一屏全是「正常」等于没信息量。
//    - 检测要跑几秒（几十条命令），必须有明确的运行中状态，不能像卡死。
//    - 每条检查项给三样东西：检查项 / 结果 / 说明（怎么办 + 原始细节）。
//
//  数据流：
//    DeviceDiagnostics.collectReport()  →  Shared/DiagnosticModel.swift 判定
//    → DiagnosticReport（分组 + 每项的严重度 / 建议）→ 本页渲染。
//
//  只读诊断：不改任何系统设置，不请求管理员权限.
//

import SwiftUI
// NSPasteboard 在 AppKit 里。SwiftUI 不保证把它带进来，显式导入。
import AppKit

struct DiagnosticsView: View {

    /// 上一次的报告存在 UserDefaults 里：工具箱的页面是靠切 selection 进入的，
    /// 切走再切回来整个 View 会重建，不存的话每次都要重跑几秒。
    private static let storageKey = "diagnostics.lastReport.v1"

    @State private var report: DiagnosticReport?
    @State private var isRunning = false
    @State private var showHealthyItems = false
    @State private var copiedAt: Date?
    @State private var lastError: String?

    // 问题导向排查（D3）。
    //
    // 与全量体检是两条路：全量体检把 `report` 换成新报告；针对性排查走
    // `DiagnosticFocusRunner`，结果放在 `focusOutcome` 里，有结果时页面进入
    // 「聚焦模式」，只显示相关条目。两条路用的是同一次「完整采集」——
    // 聚焦不重新采集，也不按症状拆采集。
    @State private var symptom: DiagnosticSymptom = .slow
    @State private var focusOutcome: DiagnosticFocusRunOutcome?
    @State private var isFocusRunning = false
    /// 正在跑的那次排查。用户点「取消排查」时取消它。
    @State private var focusTask: Task<Void, Never>?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            headerCard
            focusCard

            if let focus = focusOutcome?.result {
                focusedResults(focus)
            } else {
                if isRunning {
                    runningCard
                }

                if let report {
                    ForEach(report.sections) { section in
                        sectionCard(section)
                    }
                }
            }

            if let lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.critical)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .pageLayout()
        .task {
            // 先把手上的旧报告放出来，再决定要不要重跑。
            if report == nil { report = loadArchivedReport() }
            if report == nil { await runDiagnostics() }
        }
        .onDisappear {
            // 切走页面时把还在跑的排查停掉：采集要跑几十条命令，
            // 结果没人看就不该继续。
            focusTask?.cancel()
        }
    }

    // MARK: - 顶部结论

    private var headerCard: some View {
        SectionCard(
            title: L10n.t("设备诊断"),
            subtitle: headerSubtitle,
            symbol: "stethoscope",
            accent: headlineColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if let report {
                    HStack(spacing: DS.Space.sm) {
                        Image(systemName: headlineSymbol)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(headlineColor)
                        Text(report.headline)
                            .font(.system(.headline, design: .rounded).weight(.semibold))
                            .foregroundStyle(headlineColor)
                        Spacer(minLength: DS.Space.sm)
                        if report.problemCount > 0 {
                            Tag(text: L10n.f("严重 {0}", report.criticalCount), color: DS.Tone.critical)
                            Tag(text: L10n.f("注意 {0}", report.warningCount), color: DS.Tone.caution)
                        } else {
                            Tag(text: L10n.t("全部正常"), color: DS.Tone.good)
                        }
                    }

                    Text(report.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: DS.Space.sm) {
                        Button {
                            Task { await runDiagnostics() }
                        } label: {
                            Label("重新检测", systemImage: "arrow.clockwise")
                        }
                        .controlSize(.regular)
                        .disabled(isRunning)

                        Button {
                            copyReport()
                        } label: {
                            Label(copiedAt == nil ? L10n.t("复制报告全文") : L10n.t("已复制"), systemImage: "doc.on.doc")
                        }
                        .controlSize(.regular)
                        .disabled(isRunning)

                        Spacer(minLength: DS.Space.sm)

                        Toggle("显示正常项", isOn: $showHealthyItems)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                    }
                } else if !isRunning {
                    EmptyStateView(
                        title: L10n.t("还没有检测结果"),
                        message: L10n.t("跑一次只读体检，看看硬件、系统、能耗与配置有没有问题。"),
                        systemImage: "stethoscope",
                        actionTitle: L10n.t("开始检测"),
                        action: { Task { await runDiagnostics() } }
                    )
                }
            }
        }
    }

    private var headerSubtitle: String {
        if isRunning { return L10n.t("正在采集本机状态，请稍候……") }
        guard let report else { return L10n.t("只读检查硬件、系统、能耗与配置，不会改动任何设置。") }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return L10n.f("检测完成于 {0} · 共 {1} 项检查 · 只读，不会改动任何设置。", f.string(from: report.generatedAt), report.allItems.count)
    }

    private var headlineColor: Color {
        guard let report else { return .accentColor }
        if report.criticalCount > 0 { return DS.Tone.critical }
        if report.warningCount > 0 { return DS.Tone.caution }
        return DS.Tone.good
    }

    private var headlineSymbol: String {
        guard let report else { return "stethoscope" }
        if report.criticalCount > 0 { return "xmark.octagon.fill" }
        if report.warningCount > 0 { return "exclamationmark.triangle.fill" }
        return "checkmark.seal.fill"
    }

    // MARK: - 针对性排查

    private var focusCard: some View {
        SectionCard(
            title: L10n.t("针对性排查"),
            subtitle: L10n.t("选一个现在遇到的问题，只显示相关的检查结论。"),
            symbol: "magnifyingglass",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Text(L10n.t("问题类型"))
                        .font(.callout)
                        .foregroundStyle(.secondary)

                    Picker("", selection: $symptom) {
                        ForEach(DiagnosticSymptom.allCases) { option in
                            Text(option.title).tag(option)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 260, alignment: .leading)
                    .disabled(isFocusRunning)

                    Button {
                        startFocusRun()
                    } label: {
                        Label(L10n.t("开始针对性排查"), systemImage: "play.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                    .disabled(isFocusRunning)

                    if isFocusRunning {
                        Button(L10n.t("取消排查")) { focusTask?.cancel() }
                            .controlSize(.regular)
                    }

                    Spacer(minLength: DS.Space.sm)

                    if focusOutcome?.result != nil {
                        Button {
                            withAnimation(reduceMotion ? nil : DS.Animation.quick) {
                                focusOutcome = nil
                            }
                        } label: {
                            Label(L10n.t("返回全量报告"), systemImage: "arrow.uturn.backward")
                        }
                        .controlSize(.regular)
                    }
                }

                // 告诉用户这次会看哪些东西 —— 选「内存紧张」却冒出交换空间与进程排行，
                // 没有这句会以为混进了别的问题。
                Text(symptom.scopeNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if isFocusRunning {
                    HStack(spacing: DS.Space.sm) {
                        ProgressView()
                            .controlSize(.small)
                        Text(L10n.t("正在采集本机状态，并筛选相关的检查项……"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if let outcome = focusOutcome {
                    focusOutcomeBlock(outcome)
                }
            }
        }
    }

    /// 聚焦结果的结论区。失败、取消、空报告各自说清楚，不混成一句「没有结果」。
    @ViewBuilder
    private func focusOutcomeBlock(_ outcome: DiagnosticFocusRunOutcome) -> some View {
        switch outcome {
        case .completed(let result):
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.sm) {
                    Image(systemName: verdictSymbol(result.verdict))
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(verdictColor(result.verdict))
                    Text(result.verdict.headline)
                        .font(.system(.headline, design: .rounded).weight(.semibold))
                        .foregroundStyle(verdictColor(result.verdict))
                    Spacer(minLength: DS.Space.sm)
                    if case .problems(_, let critical, let warning, _) = result.verdict {
                        if critical > 0 {
                            Tag(text: L10n.f("严重 {0}", critical), color: DS.Tone.critical)
                        }
                        if warning > 0 {
                            Tag(text: L10n.f("注意 {0}", warning), color: DS.Tone.caution)
                        }
                    }
                }

                if !result.verdict.detail.isEmpty {
                    Text(result.verdict.detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text(L10n.f("下面只显示与「{0}」相关的 {1} 项检查。",
                            result.symptom.title, result.matchedCount))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                // 建议去重之后单独列一遍：原报告里同一句建议常挂在一组条目上。
                if !result.suggestions.isEmpty {
                    Divider()
                    SubsectionHeader(title: L10n.f("处理建议（{0} 条）", result.suggestions.count),
                                     symbol: "wrench.and.screwdriver")
                    ForEach(result.suggestions.indices, id: \.self) { index in
                        HStack(alignment: .top, spacing: DS.Space.xs) {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(DS.Tone.caution.opacity(0.8))
                                .padding(.top, DS.Space.xxs)
                            Text(result.suggestions[index])
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.leading, DS.Space.xs)
                    }
                }
            }

        case .cancelled:
            Text(L10n.t("已取消这次排查。"))
                .font(.caption)
                .foregroundStyle(.secondary)

        case .emptyReport, .failed:
            if let text = outcome.problemText {
                Label(text, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// 聚焦模式下的正文：只列相关条目，底部再给一个「返回全量报告」。
    @ViewBuilder
    private func focusedResults(_ result: DiagnosticFocusResult) -> some View {
        if result.focusedReport.sections.isEmpty {
            EmptyStateView(
                title: L10n.t("没有相关的检查项"),
                message: result.verdict.detail,
                systemImage: "magnifyingglass"
            )
        } else {
            SubsectionHeader(title: L10n.f("筛选后的检查项（{0} 项）", result.matchedCount),
                             symbol: "line.3.horizontal.decrease.circle")

            ForEach(result.focusedReport.sections) { section in
                focusedSectionCard(section)
            }

            Button {
                withAnimation(reduceMotion ? nil : DS.Animation.quick) { focusOutcome = nil }
            } label: {
                Label(L10n.t("返回全量报告"), systemImage: "arrow.uturn.backward")
            }
            .controlSize(.regular)
        }
    }

    private func verdictColor(_ verdict: DiagnosticFocusVerdict) -> Color {
        switch verdict.severity {
        case .critical?: return DS.Tone.critical
        case .warning?:  return DS.Tone.caution
        case .info?:     return DS.Tone.good
        default:         return DS.Tone.idle
        }
    }

    private func verdictSymbol(_ verdict: DiagnosticFocusVerdict) -> String {
        switch verdict.severity {
        case .critical?: return "xmark.octagon.fill"
        case .warning?:  return "exclamationmark.triangle.fill"
        case .info?:     return "checkmark.seal.fill"
        default:         return "questionmark.circle.fill"
        }
    }

    // MARK: - 运行中

    private var runningCard: some View {
        SectionCard(
            title: L10n.t("检测中"),
            subtitle: L10n.t("正在读取硬件、系统、能耗与安全配置状态……"),
            symbol: "hourglass",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                ProgressView()
                    .controlSize(.small)
                Text("要跑几十条系统命令，通常几秒钟。温度和进程列表要特权助手配合，助手不可用时会标成「无法读取」；需要管理员权限的项目也一样，那是读不到，不是坏了。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 分组

    private func sectionCard(_ section: DiagnosticSection) -> some View {
        let problems = section.problems
        let normal = section.normalItems

        return SectionCard(
            title: section.title,
            subtitle: sectionSubtitle(problems: problems.count, normal: normal.count),
            symbol: section.icon,
            accent: sectionAccent(problems)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if problems.isEmpty && normal.isEmpty {
                    Text("这一组没有采集到任何内容。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(problems) { item in
                    DiagnosticItemRow(item: item)
                }

                if !normal.isEmpty {
                    if showHealthyItems {
                        Divider()
                        SubsectionHeader(title: L10n.t("正常项"), symbol: "checkmark.circle")
                        ForEach(normal) { item in
                            DiagnosticItemRow(item: item)
                        }
                    } else {
                        Button {
                            withAnimation(reduceMotion ? nil : DS.Animation.quick) {
                                showHealthyItems = true
                            }
                        } label: {
                            Label(L10n.f("展开 {0} 项正常检查", normal.count), systemImage: "chevron.down")
                                .font(.caption)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func sectionSubtitle(problems: Int, normal: Int) -> String {
        if problems == 0 {
            return L10n.f("{0} 项检查全部正常。", normal)
        }
        return L10n.f("{0} 项需要处理 · {1} 项正常", problems, normal)
    }

    private func sectionAccent(_ problems: [DiagnosticItem]) -> Color {
        if problems.contains(where: { $0.severity == .critical }) { return DS.Tone.critical }
        if problems.contains(where: { $0.severity == .warning }) { return DS.Tone.caution }
        return DS.Tone.good
    }

    // MARK: - 聚焦分组

    /// 聚焦模式下的分组卡。
    ///
    /// 与全量报告的 `sectionCard` 有两处刻意的不同：
    ///
    /// 1. **读不到项单独一组、默认展开。** 全量报告里它们混在「正常项」里，要点开
    ///    折叠才看得见 —— 在聚焦模式里那是错的：这几项恰恰是「没能判断」的部分。
    /// 2. **副标题不写「全部正常」。** 有读不到项时写清楚各有几项，避免把
    ///    「没读到」说成「没问题」。
    private func focusedSectionCard(_ section: DiagnosticSection) -> some View {
        let problems = section.items
            .filter { $0.severity != .info && !DiagnosticFocus.isUnreadable($0) }
            .sorted { $0.severity > $1.severity }
        let unreadable = section.items.filter { DiagnosticFocus.isUnreadable($0) }
        let normal = section.items.filter { $0.severity == .info && !DiagnosticFocus.isUnreadable($0) }

        return SectionCard(
            title: section.title,
            subtitle: focusedSectionSubtitle(problems: problems.count,
                                             unreadable: unreadable.count,
                                             normal: normal.count),
            symbol: section.icon,
            accent: focusedSectionAccent(problems: problems, unreadable: unreadable)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                ForEach(problems) { item in
                    DiagnosticItemRow(item: item)
                }

                if !unreadable.isEmpty {
                    Divider()
                    SubsectionHeader(title: L10n.f("{0} 项无法读取", unreadable.count),
                                     symbol: "questionmark.circle")
                    Text(L10n.t("这些项这次没读到数据，不算正常，也不代表有问题。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(unreadable) { item in
                        DiagnosticItemRow(item: item, isUnreadable: true)
                    }
                }

                if !normal.isEmpty {
                    Divider()
                    SubsectionHeader(title: L10n.t("正常项"), symbol: "checkmark.circle")
                    ForEach(normal) { item in
                        DiagnosticItemRow(item: item)
                    }
                }
            }
        }
    }

    private func focusedSectionSubtitle(problems: Int, unreadable: Int, normal: Int) -> String {
        var parts: [String] = []
        if problems > 0 { parts.append(L10n.f("{0} 项需要处理", problems)) }
        if unreadable > 0 { parts.append(L10n.f("{0} 项无法读取", unreadable)) }
        if normal > 0 { parts.append(L10n.f("{0} 项正常", normal)) }
        return parts.isEmpty ? L10n.t("这一组没有内容") : parts.joined(separator: " · ")
    }

    private func focusedSectionAccent(problems: [DiagnosticItem],
                                      unreadable: [DiagnosticItem]) -> Color {
        if problems.contains(where: { $0.severity == .critical }) { return DS.Tone.critical }
        if problems.contains(where: { $0.severity == .warning }) { return DS.Tone.caution }
        if !unreadable.isEmpty { return DS.Tone.idle }
        return DS.Tone.good
    }

    // MARK: - 动作

    private func runDiagnostics() async {
        guard !isRunning else { return }
        isRunning = true
        lastError = nil
        copiedAt = nil
        defer { isRunning = false }
        // `collectReport()` 不抛错 —— 采集失败时它自己降级（拿不到的项标成
        // 不可用）。所以这里没有 do/catch：写了反而是编译器警告里的
        // 「catch 块永远不会执行」。
        let result = await DeviceDiagnostics.collectReport()
        report = result
        saveArchivedReport(result)
    }

    /// 读上次的报告。存档损坏或格式对不上时返回 nil —— 直接重跑一次，
    /// 不要让一份读不出来的旧存档把界面卡在错误状态。
    private func loadArchivedReport() -> DiagnosticReport? {
        guard let data = UserDefaults.standard.data(forKey: Self.storageKey) else { return nil }
        return DiagnosticReportArchive.decode(data)
    }

    private func saveArchivedReport(_ report: DiagnosticReport) {
        guard let data = DiagnosticReportArchive.encode(report) else { return }
        UserDefaults.standard.set(data, forKey: Self.storageKey)
    }

    private func copyReport() {
        guard let report else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(report.plainText, forType: .string)
        copiedAt = Date()
        // 2 秒后把「已复制」变回「复制报告全文」。
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if copiedAt != nil { copiedAt = nil }
        }
    }

    // MARK: - 针对性排查的动作

    private func startFocusRun() {
        guard !isFocusRunning else { return }
        isFocusRunning = true
        lastError = nil
        // 先把上一次的结果收起来：新选的问题和旧结论摆在一起会被误读。
        focusOutcome = nil
        let target = symptom
        focusTask = Task { await runFocus(target) }
    }

    private func runFocus(_ target: DiagnosticSymptom) async {
        let provider = LiveDiagnosticReportProvider()
        let outcome = await DiagnosticFocusRunner().run(symptom: target, provider: provider)
        focusOutcome = outcome

        // 针对性排查跑的就是一次完整采集，所以页面顶部的全量报告也要跟着刷新 ——
        // 不刷新的话，「返回全量报告」看到的是上一次的旧报告，和刚给出的结论对不上。
        if let fresh = provider.lastReport {
            report = fresh
            saveArchivedReport(fresh)
        }

        isFocusRunning = false
        focusTask = nil
    }
}

// MARK: - 单条检查项

/// 一条检查项：检查项 + 结果 + 说明（怎么处理 / 原始细节）。
///
/// 正常项用次要色弱化，问题项用严重度色突出 —— 一屏里「正常」不该跟
/// 「需要处理」抢注意力。严重度同时写成文字（正常 / 注意 / 严重），
/// 不能只靠颜色区分。
private struct DiagnosticItemRow: View {

    let item: DiagnosticItem
    /// 「读不到」的条目。
    ///
    /// 采集层把读不到的条目写成 `无法读取（原因）`、严重度留在 info。直接按严重度
    /// 显示会在这条右边印出「正常」两个字 —— 那是把「不知道」说成「没问题」。
    /// 标成「无法读取」并配中性色。
    var isUnreadable: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Image(systemName: isUnreadable ? "questionmark.circle" : item.severity.symbolName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                Text(item.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(item.severity == .info ? Color.secondary : Color.primary)
                Spacer(minLength: DS.Space.sm)
                Text(isUnreadable ? L10n.t("无法读取") : item.severity.label)
                    .font(.caption2)
                    .foregroundStyle(accent)
                Text(item.value)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(item.severity == .info ? Color.secondary : accent)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let suggestion = item.suggestion, !suggestion.isEmpty {
                HStack(alignment: .top, spacing: DS.Space.xs) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(accent.opacity(0.8))
                        .padding(.top, DS.Space.xxs)
                    Text(suggestion)
                        .font(.callout)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.leading, DS.Space.xl)
            }

            if let detail = item.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, DS.Space.xl)
            }
        }
        .padding(DS.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .insetPanel()
    }

    private var accent: Color {
        switch item.severity {
        case .info:     return DS.Tone.idle
        case .warning:  return DS.Tone.caution
        case .critical: return DS.Tone.critical
        }
    }
}

// MARK: - 报告提供器

/// 生产环境的报告提供器：调既有的全量采集，并把报告留给页面。
///
/// 为什么不直接在页面里 `await DeviceDiagnostics.collectReport()`：那样绕开了
/// `DiagnosticFocusRunner` 对「错误 / 空报告 / 取消」的区分，三种情况会一起掉进
/// 「没有结果」。放在这里注入，页面只认 outcome。
///
/// 留一份 `lastReport` 是为了让全量报告与聚焦结论来自**同一次采集**：
/// 聚焦结果只带相关条目，页面顶部与「返回全量报告」用的是 `report`。
final class LiveDiagnosticReportProvider: DiagnosticFocusReportProvider {

    private(set) var lastReport: DiagnosticReport?

    func collectReport() async throws -> DiagnosticReport {
        // `collectReport()` 自己不抛错（读不到的项会被降级成「无法读取」），
        // 所以这条路径上不会走 catch；「一条都没采到」由 runner 判成 `.emptyReport`。
        let report = await DeviceDiagnostics.collectReport()
        lastReport = report
        return report
    }
}

// MARK: - 诊断与修复（设备诊断 + 开发者工具诊断）

/// 维护分组下的「诊断与修复」入口：用分段控件在设备体检与开发者工具诊断之间切换，
/// 两个页面都保留各自的数据流与修复确认流程。设备诊断已从工具箱移除，开发者工具里
/// 的旧诊断页签也已移除，统一收到这里。
struct DiagnosticsHubView: View {

    enum DiagnosticsTab: String, CaseIterable, Identifiable {
        case device
        case developer

        var id: String { rawValue }

        var title: String {
            switch self {
            case .device:    return L10n.t("设备诊断")
            case .developer: return L10n.t("开发者工具")
            }
        }

        var symbol: String {
            switch self {
            case .device:    return "stethoscope"
            case .developer: return "wrench.and.screwdriver"
            }
        }
    }

    @State private var tab: DiagnosticsTab = .device

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Picker(L10n.t("诊断类型"), selection: $tab) {
                    ForEach(DiagnosticsTab.allCases) { item in
                        Label(item.title, systemImage: item.symbol).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .padding(.horizontal, DS.Space.xl)
            .padding(.vertical, DS.Space.md)
            .background(.bar)

            Divider()

            switch tab {
            case .device:
                DiagnosticsView()
            case .developer:
                DevToolsDiagnosticsView()
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}
