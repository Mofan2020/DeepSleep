//
//  ProcessSchedulingView.swift
//  Deep Sleep
//
//  「智能进程调度」页：三层规则的开关、用户规则编辑、裁决结果。
//
//  界面上的信息层次（与引擎的算法一致，别打乱）：
//
//    1. 顶部总开关 + 间隔 + 「立即评估一次」
//    2. 本轮的裁决结果（改了什么、为什么）
//    3. 用户规则（最高优先级，用户说了算）
//    4. 内置安全规则（中优先级，参数可调）
//    5. 智能调度规则（最低优先级，无配置，只展示它会做什么）
//
//  三条硬约定：
//
//   - 助手未就绪时**页面照常进**，只有「立即评估 / 恢复」这类真正需要
//     特权的按钮置灰，并在顶部说明原因。这是 NiceView / HostsView 的既有约定。
//   - 评估本身要抓进程快照（4~5 秒），所以**不在 onAppear 里自动跑**。
//     用户点按钮才跑，跑的时候有进度提示。
//   - 阈值输入必须带单位（「%」「档」「个」），并且能选就别让手打。
//     用户明确要求过「任何时间 / 数量输入框旁边都要写单位」。
//

import SwiftUI

struct ProcessSchedulingView: View {

    @EnvironmentObject private var controller: SleepController
    @ObservedObject private var store = SchedulingStore.shared
    @ObservedObject private var scheduler = ProcessScheduler.shared

    /// 正在跑一轮评估。
    @State private var isEvaluating = false
    /// 用户规则的编辑 sheet。
    @State private var editingRule: SchedulingRule?
    /// 是不是新建（决定 sheet 标题）。
    @State private var isCreatingRule = false
    /// 删除确认。
    @State private var pendingDelete: SchedulingRule?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            introCard
            statusCard
            capabilityCard
            mechanicsCard
            userRulesCard
            safetyRulesCard
            smartRulesCard
        }
        .sheet(item: $editingRule) { rule in
            SchedulingRuleEditor(
                rule: rule,
                isNew: isCreatingRule,
                onSave: { saved in
                    if isCreatingRule {
                        store.addUserRule(saved)
                    } else {
                        store.updateUserRule(saved)
                    }
                    editingRule = nil
                },
                onCancel: { editingRule = nil }
            )
        }
        .alert(
            "删除这条规则？",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            presenting: pendingDelete
        ) { rule in
            Button("删除", role: .destructive) {
                store.removeUserRule(id: rule.id)
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { rule in
            Text(L10n.f("「{0}」删除后不再参与调度。已经改过的 nice 值不会自动恢复。", rule.name))
        }
    }

    // MARK: - 顶部说明

    private var introCard: some View {
        SectionCard(
            title: L10n.t("智能进程调度"),
            subtitle: L10n.t("调整的是每个进程的 POSIX nice 值（让出 CPU 的程度），不是 Windows 的优先级类。规则层级：用户规则 > 内置安全规则 > 智能调度规则，低层不覆盖高层。"),
            symbol: "slider.horizontal.3"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                Toggle(isOn: Binding(
                    get: { store.isEnabled },
                    set: { newValue in
                        store.setEnabled(newValue)
                        if newValue {
                            scheduler.setInterval(store.intervalSeconds)
                            scheduler.start()
                        } else {
                            scheduler.stop()
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: DS.Space.xxs) {
                        Text("启用自动调度")
                        Text("关掉之后不会开始新一轮，已经改过的 nice 值保持现状。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)

                Divider()

                HStack(alignment: .firstTextBaseline, spacing: DS.Space.md) {
                    VStack(alignment: .leading, spacing: DS.Space.xxs) {
                        Text("评估间隔")
                        Text("每这么多秒看一次当前的 CPU、内存与进程。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: DS.Space.sm)
                    // 有现成候选就别让手打，这是本项目界面的一贯做法。
                    Picker("", selection: Binding(
                        get: { store.intervalSeconds },
                        set: { seconds in
                            store.setInterval(seconds)
                            scheduler.setInterval(seconds)
                        }
                    )) {
                        Text("15 秒").tag(15)
                        Text("30 秒").tag(30)
                        Text("1 分钟").tag(60)
                        Text("2 分钟").tag(120)
                        Text("5 分钟").tag(300)
                        Text("10 分钟").tag(600)
                    }
                    .labelsHidden()
                    .frame(width: 120)
                    .disabled(!store.isEnabled)
                }

                Divider()

                HStack(spacing: DS.Space.md) {
                    Button {
                        Task { await evaluateOnce() }
                    } label: {
                        Label(isEvaluating ? "正在评估…" : "立即评估一次", systemImage: "play.circle")
                    }
                    .disabled(isEvaluating || !controller.helperState.isReady)

                    Button {
                        Task { await scheduler.restoreBaselines() }
                    } label: {
                        Label("恢复被调整的进程", systemImage: "arrow.uturn.backward")
                    }
                    .disabled(!controller.helperState.isReady || scheduler.adjustedProcessCount == 0)

                    Spacer(minLength: DS.Space.sm)

                    if !controller.helperState.isReady {
                        Text("助手未就绪，无法改优先级")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.caution)
                    }
                }
            }
        }
    }

    // MARK: - 运行状态

    private var statusCard: some View {
        SectionCard(
            title: L10n.t("最近一次评估"),
            symbol: "chart.bar.doc.horizontal"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                HStack(spacing: DS.Space.md) {
                    StatusPill(
                        text: store.isEnabled ? L10n.t("自动调度运行中") : L10n.t("自动调度已关闭"),
                        isActive: store.isEnabled,
                        color: store.isEnabled ? DS.Tone.good : DS.Tone.idle
                    )
                    if scheduler.adjustedProcessCount > 0 {
                        Tag(text: L10n.f("已调整 {0} 个进程", scheduler.adjustedProcessCount), color: DS.Tone.info)
                    }
                    Spacer(minLength: DS.Space.sm)
                    if let lastRunAt = scheduler.lastRunAt {
                        Text(lastRunAt.formatted(date: .omitted, time: .standard))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if scheduler.lastRunSummary.isEmpty {
                    Text("还没有跑过。点上面的「立即评估一次」试一下。")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    Text(scheduler.lastRunSummary)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !scheduler.lastDecisions.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        ForEach(scheduler.lastDecisions) { decision in
                            decisionRow(decision)
                        }
                    }
                }
            }
        }
    }

    private func decisionRow(_ decision: SchedulingDecision) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
            Tag(text: decision.source.displayName, color: tone(for: decision.source))
            Text(decision.processName)
                .font(.callout.weight(.medium))
            Text("nice \(NiceLevel.format(decision.currentNice)) → \(NiceLevel.format(decision.targetNice))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Space.sm)
        }
        .help(decision.reason)
    }

    private func tone(for source: SchedulingDecision.Source) -> Color {
        switch source {
        case .userRule:   return DS.Tone.info
        case .safetyRule: return DS.Tone.caution
        case .smartRule:  return DS.Tone.idle
        case .restore:    return DS.Tone.good
        }
    }

    // MARK: - 能力对照

    /// 一条能力在 macOS 上的可用程度。
    private enum CapabilityLevel {
        /// 可用：行为与说明一致。
        case available
        /// 有限支持：能做一部分，语义与 Windows 不同。
        case partial
        /// macOS 不支持：没有公开通用接口，不提供开关。
        case unsupported

        var label: String {
            switch self {
            case .available:   return L10n.t("可用")
            case .partial:     return L10n.t("有限支持")
            case .unsupported: return L10n.t("macOS 不支持")
            }
        }

        var color: Color {
            switch self {
            case .available:   return DS.Tone.good
            case .partial:     return DS.Tone.caution
            case .unsupported: return DS.Tone.idle
            }
        }
    }

    private var capabilityCard: some View {
        SectionCard(
            title: L10n.t("能力对照（对齐 Process Lasso）"),
            subtitle: L10n.t("macOS 只开放了其中一部分能力。做不到的项只说明原因，不提供开关。"),
            symbol: "checklist",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                capabilityRow(
                    .available,
                    L10n.t("ProBalance 式负载感知降权"),
                    L10n.f("整机 CPU、内存或负载均值连续 {0} 轮越线才降一档；恢复也要求连续 {1} 轮没有触发条件。",
                           SchedulingEngine.sustainedSamplesRequired,
                           SchedulingEngine.sustainedSamplesRequired)
                )
                Divider()
                capabilityRow(
                    .available,
                    L10n.t("持续占用 CPU 的进程管理"),
                    L10n.t("进程连续排在 CPU 占用首位、且整机确实忙时降一档；单次尖峰不动作。")
                )
                Divider()
                capabilityRow(
                    .partial,
                    L10n.t("每进程 CPU 优先级"),
                    L10n.f("调整 nice（{0} 到 {1}，数字越大越让出 CPU）。不提供 Windows 的 priority class 选择，也不承诺线程级或实时优先级。",
                           NiceLevel.minValue, NiceLevel.maxValue)
                )
                Divider()
                capabilityRow(
                    .available,
                    L10n.t("前台保护"),
                    L10n.t("可开关。自动层不改动前台应用；用户规则与手动恢复不受这条限制。")
                )
                Divider()
                capabilityRow(
                    .unsupported,
                    L10n.t("I/O 优先级"),
                    L10n.t("macOS 没有与 Windows I/O priority class 对应的公开通用接口，因此不做这个设置项。")
                )
                Divider()
                capabilityRow(
                    .unsupported,
                    L10n.t("CPU 亲和性（强制绑定核心）"),
                    L10n.t("macOS 没有 Windows 式把进程强制绑定到指定核心的公开接口，因此不提供这个开关。")
                )
                Divider()
                capabilityRow(
                    .available,
                    L10n.t("进程保护与助手复核"),
                    L10n.t("保护名单、系统路径前缀与 pid 小于等于 1 是硬边界，任何规则都改不了；助手在执行前用自己的快照再算一遍。")
                )
            }
        }
    }

    private func capabilityRow(_ level: CapabilityLevel,
                               _ title: String,
                               _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Tag(text: level.label, color: level.color)
                Text(title)
                    .font(.callout.weight(.medium))
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, DS.Space.xxs)
    }

    // MARK: - 规则怎么生效

    private var mechanicsCard: some View {
        SectionCard(
            title: L10n.t("调度规则怎么生效"),
            subtitle: L10n.t("自动调度每次只动一点点，而且随时可以撤销。"),
            symbol: "gearshape.2",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                mechanicsRow(
                    L10n.t("基准值"),
                    L10n.t("每个进程第一次被调度改动前的 nice。降权幅度按基准值算，不会因为反复评估越降越深。")
                )
                Divider()
                mechanicsRow(
                    L10n.t("单轮上限"),
                    L10n.t("一次评估最多改动设定数量的进程；安全规则、智能调度与自动恢复共用这一份名额。")
                )
                Divider()
                mechanicsRow(
                    L10n.t("恢复"),
                    L10n.t("手动恢复会把记着基准值的进程全部改回去；自动恢复只处理被安全规则或智能调度改过的进程，连续空闲后回到基准值。")
                )
                Divider()
                mechanicsRow(
                    L10n.t("助手复核"),
                    L10n.t("界面算出的只是目标值。特权助手执行前会用自己的进程快照重算保护名单，被保护的进程一律跳过。")
                )
            }
        }
    }

    private func mechanicsRow(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            Text(title)
                .font(.callout.weight(.medium))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, DS.Space.xxs)
    }

    // MARK: - 用户规则

    private var userRulesCard: some View {
        SectionCard(
            title: L10n.t("用户规则"),
            subtitle: L10n.t("最高优先级。命中同一个进程时按具体程度取胜：Bundle ID > 可执行文件路径 > 进程名。"),
            symbol: "person.fill.checkmark",
            accent: DS.Tone.info,
            accessory: AnyView(
                Button {
                    isCreatingRule = true
                    editingRule = SchedulingRule(name: "", pattern: "", targetNice: 10)
                } label: {
                    Label("新建规则", systemImage: "plus")
                }
                .controlSize(.small)
            )
        ) {
            if store.userRules.isEmpty {
                Text("还没有用户规则。没有规则时，只有内置安全规则和智能调度会动手。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    ForEach(store.userRules) { rule in
                        userRuleRow(rule)
                        if rule.id != store.userRules.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func userRuleRow(_ rule: SchedulingRule) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.md) {
            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { newValue in
                    var updated = rule
                    updated.isEnabled = newValue
                    store.updateUserRule(updated)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(rule.name.isEmpty ? "（未命名规则）" : rule.name)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                Text(L10n.f("{0} 含「{1}」→ nice {2}{3}", rule.match.displayName, rule.pattern, NiceLevel.format(rule.targetNice), rule.lowersOnly ? "，只让出 CPU" : "，双向调整"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DS.Space.sm)

            Button("编辑") {
                isCreatingRule = false
                editingRule = rule
            }
            .controlSize(.small)

            Button {
                pendingDelete = rule
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("删除这条规则")
        }
        .padding(.vertical, DS.Space.xxs)
    }

    // MARK: - 安全规则

    private var safetyRulesCard: some View {
        SectionCard(
            title: L10n.t("内置安全规则"),
            subtitle: L10n.f("中优先级。阈值是触发线，要连续 {0} 轮越线才动作；「哪些进程根本不能碰」由系统保护名单决定，不在这里放开。",
                             SchedulingEngine.sustainedSamplesRequired),
            symbol: "checkmark.shield",
            accent: DS.Tone.caution,
            accessory: AnyView(
                Button("恢复默认值") {
                    store.resetSafetyRules()
                }
                .controlSize(.small)
            )
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                ForEach(store.safetyRules) { rule in
                    safetyRuleRow(rule)
                    if rule.id != store.safetyRules.last?.id {
                        Divider()
                    }
                }
            }
        }
    }

    private func safetyRuleRow(_ rule: SafetyRule) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.md) {
            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { newValue in
                    store.updateSafetyRule(kind: rule.kind, isEnabled: newValue)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(rule.kind.displayName)
                    .font(.callout.weight(.medium))
                    .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                Text(rule.kind.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: DS.Space.sm)

            if rule.kind.hasThreshold {
                HStack(spacing: DS.Space.xs) {
                    TextField("", value: Binding(
                        get: { rule.threshold },
                        set: { newValue in
                            store.updateSafetyRule(kind: rule.kind, threshold: newValue)
                        }
                    ), format: .number.precision(.fractionLength(0)))
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                    .disabled(!rule.isEnabled)

                    Text(rule.thresholdMeaning)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 130, alignment: .leading)
                }
            }
        }
        .padding(.vertical, DS.Space.xxs)
    }

    // MARK: - 智能规则

    private var smartRulesCard: some View {
        SectionCard(
            title: L10n.t("智能调度规则"),
            subtitle: L10n.t("最低优先级。只在前两层都没说话时生效，没有可调参数；触发与恢复都要求连续多轮成立。"),
            symbol: "brain",
            accent: DS.Tone.idle
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                ForEach(SmartSchedulingPolicy.allCases, id: \.self) { policy in
                    VStack(alignment: .leading, spacing: DS.Space.xxs) {
                        Text(policy.displayName)
                            .font(.callout.weight(.medium))
                        Text(policy.explanation)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if policy != SmartSchedulingPolicy.allCases.last {
                        Divider()
                    }
                }
            }
        }
    }

    // MARK: - 动作

    private func evaluateOnce() async {
        isEvaluating = true
        defer { isEvaluating = false }
        await scheduler.runOnce()
    }
}

// MARK: - 规则编辑

/// 用户规则的编辑 sheet。
struct SchedulingRuleEditor: View {

    @State private var draft: SchedulingRule
    private let isNew: Bool
    private let onSave: (SchedulingRule) -> Void
    private let onCancel: () -> Void

    init(rule: SchedulingRule,
         isNew: Bool,
         onSave: @escaping (SchedulingRule) -> Void,
         onCancel: @escaping () -> Void) {
        _draft = State(initialValue: rule)
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
    }

    /// 保存按钮能不能点：名字和匹配值都不能空。
    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty &&
        !draft.pattern.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            HStack {
                Text(isNew ? "新建用户规则" : "编辑用户规则")
                    .font(.title3.weight(.semibold))
                Spacer()
            }

            SectionCard(title: L10n.t("规则内容"), symbol: "pencil") {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    labeledField(L10n.t("规则名称")) {
                        TextField("例如：后台同步让出 CPU", text: $draft.name)
                            .textFieldStyle(.roundedBorder)
                    }

                    labeledField(L10n.t("匹配方式")) {
                        Picker("", selection: $draft.match) {
                            ForEach(SchedulingRule.Match.allCases, id: \.self) { match in
                                Text(match.displayName).tag(match)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 180)
                    }

                    labeledField(L10n.t("匹配值")) {
                        TextField(placeholderForMatch, text: $draft.pattern)
                            .textFieldStyle(.roundedBorder)
                    }

                    Text(matchHint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Divider()

                    labeledField(L10n.t("目标 nice 值")) {
                        HStack(spacing: DS.Space.md) {
                            Stepper(
                                value: $draft.targetNice,
                                in: NiceLevel.minValue...NiceLevel.maxValue
                            ) {
                                Text(NiceLevel.format(draft.targetNice))
                                    .font(.body.monospacedDigit())
                                    .frame(width: 44, alignment: .trailing)
                            }
                            Text(L10n.f("范围 {0} 到 {1}；数字越大越让出 CPU", NiceLevel.minValue, NiceLevel.maxValue))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle(isOn: $draft.lowersOnly) {
                        VStack(alignment: .leading, spacing: DS.Space.xxs) {
                            Text("只让出 CPU")
                            Text("开启时，已经比目标更温和的进程不会被反向拉回。关掉则严格设成目标值。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.switch)
                }
            }

            HStack {
                Spacer()
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(isNew ? "添加" : "保存") { onSave(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(DS.Space.xl)
        .frame(width: 560)
    }

    private var placeholderForMatch: String {
        switch draft.match {
        case .processName:      return L10n.t("例如：Dropbox")
        case .executablePath:   return L10n.t("例如：/Applications/SomeApp.app/Contents/MacOS/")
        case .bundleIdentifier: return L10n.t("例如：com.example.app")
        }
    }

    private var matchHint: String {
        switch draft.match {
        case .processName:
            return L10n.t("进程名最多 16 个字符，按「包含」匹配。写 chrome 会同时命中所有 Chrome 相关进程。")
        case .executablePath:
            return L10n.t("按「包含」匹配。写一个目录前缀就能命中这一类进程。")
        case .bundleIdentifier:
            return L10n.t("按「包含」匹配，最精确。可以从「进程优先级」页选中某个应用后看到它的 bundle id。")
        }
    }

    @ViewBuilder
    private func labeledField<Content: View>(
        _ label: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(label)
                .font(.callout.weight(.medium))
            content()
        }
    }
}
