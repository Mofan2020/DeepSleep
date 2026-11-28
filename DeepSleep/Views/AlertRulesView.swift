//
//  AlertRulesView.swift
//  Deep Sleep
//
//  自定义告警规则页：用户自己定义「什么条件下告警、告警到哪去」。
//
//  与「系统监控」页的分工：监控页是固定的几组阈值，改不动；这一页是用户
//  自己加的规则列表，可任意增删改。两者用同一套底层采样数据，互不覆盖。
//
//  持续时间不是装饰：温度短暂冲高、CPU 偶发峰值都不该报警。规则必须连续
//  满足条件超过这个秒数才触发，掉回条件内就重新计时。
//
//  AlertRuleEngine 是普通类（不是 ObservableObject），规则读不到变化通知，
//  所以这里用本地副本 —— 每次改动后从引擎重新读一次，界面才会跟着变。
//
//  界面约定（2026 换新）：
//  - 一条规则一行，不再一行规则堆成一张小卡片 —— 规则多起来以后，
//    竖着摞的卡片比表格难扫得多。
//  - 新建与编辑都用 sheet。详情列没有 NavigationStack，推栈会无处可推。
//  - 空列表用 EmptyStateView，不要自己画图标加一行字。
//

import SwiftUI

struct AlertRulesView: View {

    @ObservedObject var engine: AlertRuleEngine

    @State private var editingRule: AlertRule?
    @State private var isCreating: Bool = false
    @State private var firings: [AlertTrigger] = []
    @State private var observerToken: UUID?

    /// 待确认的删除。`nil` 表示没有删除在等确认。
    @State private var pendingDelete: TlDeleteRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            rulesCard
            if !firings.isEmpty {
                recentCard
            }
            Spacer(minLength: 0)
        }
        .pageLayout()
        .deleteConfirmation($pendingDelete)
        .onAppear {
            // 用观察者而不是 `engine.onTrigger` —— 那个闭包归监控协调器管，
            // 负责派发系统通知与邮件。界面这里只需要记一条历史。
            if observerToken == nil {
                observerToken = engine.addTriggerObserver { trigger in
                    firings.insert(trigger, at: 0)
                    if firings.count > 20 { firings.removeLast() }
                }
            }
        }
        .onDisappear {
            if let token = observerToken {
                engine.removeTriggerObserver(token)
                observerToken = nil
            }
        }
        .sheet(item: $editingRule) { rule in
            AlertRuleEditorSheet(rule: rule) { updated in
                engine.update(updated)
                editingRule = nil
            } onCancel: {
                editingRule = nil
            }
        }
        .sheet(isPresented: $isCreating) {
            AlertRuleEditorSheet(rule: nil) { created in
                engine.add(created)
                isCreating = false
            } onCancel: {
                isCreating = false
            }
        }
    }

    // MARK: - 规则列表

    private var rulesCard: some View {
        SectionCard(
            title: L10n.t("告警规则"),
            subtitle: engine.rules.isEmpty ? nil : L10n.f("共 {0} 条 · 与「系统监控」页的阈值互不影响，两边都生效", engine.rules.count),
            symbol: "bell.badge",
            accent: DS.Tone.info,
            accessory: AnyView(
                Button {
                    isCreating = true
                } label: {
                    Label("新建规则", systemImage: "plus")
                }
                .controlSize(.small)
            )
        ) {
            if engine.rules.isEmpty {
                EmptyStateView(
                    title: L10n.t("还没有规则"),
                    message: L10n.t("例如：CPU 温度高于 85°C 持续 30 秒就通知。"),
                    systemImage: "bell.badge",
                    actionTitle: L10n.t("新建规则"),
                    action: { isCreating = true }
                )
                .frame(minHeight: 140)
            } else {
                VStack(spacing: 0) {
                    ForEach(engine.rules) { rule in
                        ruleRow(rule)
                        if rule.id != engine.rules.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    /// 一条规则一行：标题 + 条件摘要 + 阈值 + 开关。
    ///
    /// 全在一行上，不堆成小卡片 —— 规则多起来以后，竖着摞的卡片比一行行
    /// 扫过去难找得多。阈值单独一列，不挤进条件摘要里：条件摘要会随指标
    /// 变长（「单进程内存 大于 · 持续 60 秒」），而阈值是最常被扫的一眼
    /// 信息，挤在句子末尾就找不到了。
    private func ruleRow(_ rule: AlertRule) -> some View {
        HStack(spacing: DS.Space.md) {
            Text(rule.name)
                .font(.callout.weight(.medium))
                .foregroundStyle(rule.isEnabled ? .primary : .secondary)
                .lineLimit(1)
                .frame(width: 130, alignment: .leading)

            Text(conditionText(rule))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Text(thresholdText(rule))
                .font(.system(.callout, design: .monospaced).weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(rule.isEnabled ? DS.Tone.info : DS.Tone.idle)

            Tag(text: rule.action.displayName, color: rule.isEnabled ? DS.Tone.info : DS.Tone.idle)

            Spacer(minLength: DS.Space.sm)

            Toggle("", isOn: Binding(
                get: { rule.isEnabled },
                set: { newValue in
                    engine.setEnabled(newValue, for: rule.id)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            Button {
                editingRule = rule
            } label: {
                Image(systemName: "pencil")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("编辑")

            Button {
                pendingDelete = TlDeleteRequest(
                    title: L10n.t("删除告警规则？"),
                    message: L10n.f("「{0}」会被删掉，之后这条条件不再触发告警。", rule.name),
                    perform: { engine.remove(id: rule.id) }
                )
            } label: {
                Image(systemName: "trash")
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("删除")
        }
        .padding(.vertical, DS.Space.xs)
    }

    /// 条件摘要：指标 + 持续时长（阈值单独一列）。
    private func conditionText(_ rule: AlertRule) -> String {
        L10n.f("{0} · 持续 {1} 秒", rule.metric.displayName, rule.durationSeconds)
    }

    /// 阈值单独显示：比较方式 + 数值 + 单位。
    private func thresholdText(_ rule: AlertRule) -> String {
        let threshold = rule.metric == .singleProcessRAMGB
            ? String(format: "%.1f", rule.threshold)
            : String(format: "%.0f", rule.threshold)
        return "\(rule.operator.displayName) \(threshold)\(rule.metric.unit)"
    }

    // MARK: - 触发记录

    private var recentCard: some View {
        SectionCard(
            title: L10n.t("最近的触发"),
            subtitle: nil,
            symbol: "clock.arrow.circlepath",
            accent: DS.Tone.caution
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                ForEach(Array(firings.prefix(8).enumerated()), id: \.offset) { _, firing in
                    HStack(spacing: DS.Space.sm) {
                        Image(systemName: "bell.fill")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.caution)
                        Text(firing.rule.name)
                            .font(.callout)
                        Text(String(format: "%.1f", firing.observedValue) + firing.rule.metric.unit)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(firing.timestamp.formatted(date: .omitted, time: .standard))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - 规则编辑

struct AlertRuleEditorSheet: View {
    @State private var draft: AlertRule
    @Environment(\.dismiss) private var dismiss
    let isNew: Bool
    let onSave: (AlertRule) -> Void
    let onCancel: () -> Void

    init(rule: AlertRule?, onSave: @escaping (AlertRule) -> Void, onCancel: @escaping () -> Void) {
        let initial = rule ?? AlertRule(
            name: "",
            metric: .cpuTemperature,
            comparison: .greaterThan,
            threshold: 85,
            durationSeconds: 30,
            action: .notification
        )
        _draft = State(initialValue: initial)
        isNew = rule == nil
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(isNew ? "新建告警规则" : "编辑告警规则")
                .font(.title3.weight(.semibold))

            VStack(alignment: .leading, spacing: DS.Space.md) {
                LabeledContent("名称") {
                    TextField("例如：CPU 过热", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                }

                LabeledContent("指标") {
                    Picker("", selection: $draft.metric) {
                        ForEach(AlertMetric.allCases, id: \.self) { metric in
                            Text(metric.displayName).tag(metric)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                    .onChange(of: draft.metric) { _, newValue in
                        // 单位不同的指标不能沿用旧阈值。
                        draft.threshold = defaultThreshold(for: newValue)
                    }
                }

                LabeledContent("条件") {
                    HStack(spacing: DS.Space.sm) {
                        Picker("", selection: $draft.operator) {
                            ForEach(AlertOperator.allCases, id: \.self) { op in
                                Text(op.displayName).tag(op)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 90)

                        TextField("", value: $draft.threshold, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 80)

                        Text(draft.metric.unit).foregroundStyle(.secondary)
                    }
                }

                // 温度阈值不受 90°C 兜底限制 —— 兜底管的是风扇转速，不是告警。
                // 这句得留着：用户会以为超过 90°C 就设不上去。
                if draft.metric == .cpuTemperature {
                    Text("温度阈值可以超过 90°C。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("持续") {
                    HStack(spacing: DS.Space.sm) {
                        TextField("", value: $draft.durationSeconds, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 70)
                        Text("秒").foregroundStyle(.secondary)
                        ForEach([0, 30, 60, 300], id: \.self) { preset in
                            Button("\(preset)") { draft.durationSeconds = preset }
                                .buttonStyle(.borderless)
                                .font(.caption)
                        }
                    }
                }

                LabeledContent("动作") {
                    Picker("", selection: $draft.action) {
                        ForEach(AlertAction.allCases, id: \.self) { action in
                            Text(action.displayName).tag(action)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 160)
                }

                if draft.action.wantsEmail {
                    Text("邮件动作需要先配置好发信账号")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let warning = validationWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.caution)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("取消") {
                    onCancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                Button("保存") {
                    onSave(draft)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(validationWarning != nil)
            }
        }
        .padding(DS.Space.xl)
        .frame(width: 480)
    }

    private func defaultThreshold(for metric: AlertMetric) -> Double {
        switch metric {
        case .cpuPercent:         return 90
        case .ramPercent:         return 85
        case .singleProcessRAMGB: return 8
        case .cpuTemperature:     return 85
        case .diskUsagePercent:   return 90
        }
    }

    private var validationWarning: String? {
        // 校验放在模型上（AlertRule.validationError），这里只做展示。
        // 温度阈值不受 90°C 兜底限制 —— 兜底管的是风扇转速，不是告警。
        AlertRule.validationError(for: draft)
    }
}
