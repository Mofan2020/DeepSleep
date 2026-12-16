//
//  DDNSView.swift
//  Deep Sleep
//
//  「DDNS」工具页：DNS 服务商账户（凭据只入 Keychain）、已有 DNS 条目列表、
//  自动同步规则（IPv4 / IPv6 可选）与最近同步结果。
//
//  视图这一层不碰网络：按钮只是 await `DDNSService` 的方法。
//  已保存的 API Key 永不回显；编辑时输入框留空表示保留原凭据。
//

import SwiftUI

// MARK: - 草稿类型

struct DDNSAccountDraft: Identifiable {
    let id = UUID()
    var accountID: UUID
    var isNew: Bool
    var name: String
    var provider: DDNSProviderKind
}

struct DDNSRuleDraft: Identifiable {
    let id = UUID()
    var ruleID: UUID
    var isNew: Bool
    var rule: DDNSRule
}

// MARK: - 页面

struct DDNSView: View {

    @ObservedObject private var service = DDNSService.shared

    @State private var accountDraft: DDNSAccountDraft?
    @State private var ruleDraft: DDNSRuleDraft?
    @State private var pendingAccountDelete: TlDeleteRequest?
    @State private var pendingRuleDelete: TlDeleteRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            overviewCard
            accountsCard
            recordsCard
            rulesCard
            Spacer(minLength: 0)
        }
        .pageLayout(maxWidth: 980)
        .task {
            service.start()
            if service.accounts.isEmpty || !service.records.isEmpty { return }
            if !service.isRefreshingRecords {
                await service.refreshRecords()
            }
        }
        .sheet(item: $accountDraft) { draft in
            DDNSAccountEditorView(
                draft: draft,
                onCancel: { self.accountDraft = nil },
                onSave: { name, provider, credential in
                    let issues: [DDNSValidationError]
                    if draft.isNew {
                        issues = service.addAccount(name: name,
                                                    provider: provider,
                                                    credential: credential ?? DDNSCredential(primary: ""))
                        if issues.isEmpty, let account = service.accounts.last {
                            Task { await service.refreshRecords(accountID: account.id) }
                        }
                    } else {
                        issues = service.updateAccount(id: draft.accountID,
                                                       name: name,
                                                       credential: credential)
                    }
                    if issues.isEmpty { self.accountDraft = nil }
                    return issues
                })
        }
        .sheet(item: $ruleDraft) { draft in
            DDNSRuleEditorView(
                draft: draft,
                accounts: service.accounts,
                zones: service.zones,
                records: service.records,
                onCancel: { self.ruleDraft = nil },
                onSave: { rule in
                    let issues = draft.isNew
                        ? service.addRule(rule)
                        : service.updateRule(rule)
                    if issues.isEmpty {
                        self.ruleDraft = nil
                        Task { await service.syncRule(id: rule.id) }
                    }
                    return issues
                })
        }
    }

    // MARK: 概览

    private var overviewCard: some View {
        SectionCard(
            title: "DDNS",
            subtitle: L10n.t("自动把域名记录指向本机当前公网 IPv4 / IPv6 地址"),
            symbol: "arrow.triangle.2.circlepath",
            accent: DS.Tone.info,
            accessory: AnyView(overviewAccessory)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.md) {
                    StatusPill(text: service.isRunning ? L10n.t("自动同步中") : L10n.t("未运行"),
                               isActive: service.isRunning,
                               color: service.isRunning ? DS.Tone.good : DS.Tone.idle)
                    Text(L10n.f("共 {0} 个服务商 · {1} 条规则",
                                service.accounts.count, service.rules.count))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: DS.Space.sm)
                }

                if let error = service.lastError {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(DS.Tone.critical)
                }
            }
        }
    }

    private var overviewAccessory: some View {
        HStack(spacing: DS.Space.sm) {
            Button {
                Task { await service.syncAllRules() }
            } label: {
                Label(L10n.t("立即同步全部"), systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .disabled(!service.rules.contains(where: \.isEnabled)
                      || service.syncingRuleIDs.count > 0)

            Button {
                accountDraft = DDNSAccountDraft(accountID: UUID(),
                                                 isNew: true,
                                                 name: "",
                                                 provider: .cloudflare)
            } label: {
                Label(L10n.t("添加服务商"), systemImage: "plus")
                    .font(.caption)
            }
        }
    }

    // MARK: 服务商账户

    private var accountsCard: some View {
        SectionCard(
            title: L10n.t("DNS 服务商"),
            subtitle: L10n.t("API Key 只保存在 macOS 钥匙串，不写入配置文件"),
            symbol: "key.horizontal",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if service.accounts.isEmpty {
                    Text(L10n.t("还没有 DNS 服务商账户。添加一个账户并填入具有 DNS 编辑能力的 API Key，随后即可列出已有 DNS 条目并配置自动同步规则。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(service.accounts) { account in
                        accountRow(account)
                        if account.id != service.accounts.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
        .deleteConfirmation($pendingAccountDelete)
    }

    private func accountRow(_ account: DDNSAccount) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: DS.Space.sm) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(DS.Tone.good)
                Text(account.name)
                    .font(.system(size: 13, weight: .semibold))
                Text(account.provider.displayName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: DS.Space.sm)
                Button(L10n.t("编辑")) {
                    accountDraft = DDNSAccountDraft(accountID: account.id,
                                                     isNew: false,
                                                     name: account.name,
                                                     provider: account.provider)
                }
                .controlSize(.small)
                Button(L10n.t("删除")) {
                    let ruleCount = service.rules.filter { $0.accountID == account.id }.count
                    pendingAccountDelete = TlDeleteRequest(
                        title: L10n.t("删除 DNS 服务商账户？"),
                        message: ruleCount > 0
                            ? L10n.f("将删除「{0}」保存在钥匙串里的 API Key，以及属于它的 {1} 条自动同步规则。", account.name, ruleCount)
                            : L10n.f("将删除「{0}」保存在钥匙串里的 API Key。", account.name),
                        confirmTitle: L10n.t("删除"),
                        perform: {
                            _ = service.removeAccount(id: account.id)
                        })
                }
                .controlSize(.small)
            }
            if let error = service.accountErrors[account.id] {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.critical)
            }
        }
        .padding(.vertical, 2)
    }

    // MARK: DNS 条目

    private var recordsCard: some View {
        SectionCard(
            title: L10n.t("DNS 条目"),
            subtitle: L10n.t("列出每个服务商账户下所有区域的已有记录"),
            symbol: "list.bullet.rectangle",
            accent: DS.Tone.info,
            accessory: AnyView(recordsAccessory)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if service.isRefreshingRecords {
                    HStack(spacing: DS.Space.sm) {
                        ProgressView().controlSize(.small)
                        Text(L10n.t("正在读取域名与 DNS 记录…"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if service.records.isEmpty {
                    Text(service.accounts.isEmpty
                         ? L10n.t("先添加一个 DNS 服务商账户，再刷新 DNS 条目。")
                         : L10n.t("还没有列出 DNS 条目。点「刷新条目」列出服务商账户里已有的 DNS 记录。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Table(service.records) {
                        TableColumn(L10n.t("服务商")) { record in
                            Text(accountLabel(for: record))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        TableColumn(L10n.t("域名")) { record in
                            Text(record.fqdn)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        TableColumn(L10n.t("类型")) { record in
                            Text(record.type)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        }
                        TableColumn(L10n.t("值")) { record in
                            Text(record.value)
                                .font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        TableColumn(L10n.t("TTL")) { record in
                            Text("\(record.ttl)")
                                .font(.system(size: 12, design: .monospaced))
                        }
                    }
                    .frame(minHeight: 120, maxHeight: 300)
                    .accessibilityIdentifier("ddns.records.table")
                }
            }
        }
    }

    private func accountLabel(for record: DDNSRecord) -> String {
        guard let account = service.accounts.first(where: { $0.id == record.accountID }) else {
            return L10n.t("服务商账户已删除")
        }
        return "\(account.name) · \(account.provider.displayName)"
    }

    private var recordsAccessory: some View {
        HStack(spacing: DS.Space.sm) {
            Text(L10n.f("{0} 条记录", service.records.count))
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task { await service.refreshRecords() }
            } label: {
                Label(L10n.t("刷新条目"), systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .disabled(service.accounts.isEmpty || service.isRefreshingRecords)
        }
    }

    // MARK: 规则

    private var rulesCard: some View {
        SectionCard(
            title: L10n.t("自动同步规则"),
            subtitle: L10n.t("自动获取本机公网地址并保持域名的 A / AAAA 记录有效"),
            symbol: "globe",
            accent: DS.Tone.info,
            accessory: AnyView(rulesAccessory)
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                if service.rules.isEmpty {
                    Text(L10n.t("还没有自动同步规则。添加规则后，程序会按同步间隔查询本机公网 IPv4 / IPv6 地址，并自动创建或更新指定域名的 A / AAAA 记录；记录被外部改动后也会在下一轮校正回来。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(service.rules) { rule in
                        ruleRow(rule)
                        if rule.id != service.rules.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
        .deleteConfirmation($pendingRuleDelete)
    }

    private var rulesAccessory: some View {
        Button {
            let accountID = service.accounts.first?.id ?? UUID()
            ruleDraft = DDNSRuleDraft(
                ruleID: UUID(),
                isNew: true,
                rule: DDNSRule(accountID: accountID,
                               zone: "",
                               name: "@",
                               ipv4Enabled: true,
                               ipv6Enabled: false))
        } label: {
            Label(L10n.t("添加规则"), systemImage: "plus")
                .font(.caption)
        }
        .disabled(service.accounts.isEmpty)
    }

    private func ruleRow(_ rule: DDNSRule) -> some View {
        let state = service.state(for: rule.id)
        let account = service.accounts.first(where: { $0.id == rule.accountID })
        let syncing = service.syncingRuleIDs.contains(rule.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: DS.Space.sm) {
                Toggle("", isOn: Binding(
                    get: {
                        service.rules.first(where: { $0.id == rule.id })?.isEnabled
                            ?? rule.isEnabled
                    },
                    set: { service.setRuleEnabled(id: rule.id, enabled: $0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)

                Text(rule.fqdn)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)

                if rule.ipv4Enabled {
                    Tag(text: "IPv4 · A", color: DS.Tone.good)
                }
                if rule.ipv6Enabled {
                    Tag(text: "IPv6 · AAAA", color: DS.Tone.info)
                }

                Spacer(minLength: DS.Space.sm)

                Button {
                    Task { await service.syncRule(id: rule.id) }
                } label: {
                    if syncing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(L10n.t("立即同步"))
                    }
                }
                .controlSize(.small)
                .disabled(syncing)

                Button(L10n.t("编辑")) {
                    ruleDraft = DDNSRuleDraft(ruleID: rule.id, isNew: false, rule: rule)
                }
                .controlSize(.small)

                Button(L10n.t("删除")) {
                    pendingRuleDelete = TlDeleteRequest(
                        title: L10n.t("删除自动同步规则？"),
                        message: L10n.f("将删除「{0}」的自动同步规则，不会删除 DNS 服务商里已经存在的记录。", rule.fqdn),
                        confirmTitle: L10n.t("删除"),
                        perform: { service.removeRule(id: rule.id) })
                }
                .controlSize(.small)
            }

            HStack(spacing: DS.Space.sm) {
                Text(account.map { "\($0.name) · \($0.provider.displayName)" }
                    ?? L10n.t("服务商账户已删除"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(L10n.f("TTL {0} 秒", rule.ttl))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(L10n.f("间隔 {0} 秒", rule.intervalSeconds))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if !rule.isEnabled {
                    Text(L10n.t("已暂停"))
                        .font(.caption2)
                        .foregroundStyle(DS.Tone.caution)
                }
            }

            if let lastAction = state.lastAction, !lastAction.isEmpty {
                Text(lastAction)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = state.lastError, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(DS.Tone.critical)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(stateSummary(state))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func stateSummary(_ state: DDNSRuleState) -> String {
        var parts: [String] = []
        if let checked = state.lastCheckedAt {
            parts.append(L10n.f("上次检查：{0}", Self.timeFormatter.string(from: checked)))
        } else {
            parts.append(L10n.t("还没有同步过"))
        }
        if let success = state.lastSuccessAt {
            parts.append(L10n.f("最近成功：{0}", Self.timeFormatter.string(from: success)))
        }
        if let ipv4 = state.lastIPv4 {
            parts.append("IPv4 \(ipv4)")
        }
        if let ipv6 = state.lastIPv6 {
            parts.append("IPv6 \(ipv6)")
        }
        return parts.joined(separator: " · ")
    }

    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter
    }()
}

// MARK: - 服务商账户编辑

struct DDNSAccountEditorView: View {

    let draft: DDNSAccountDraft
    let onCancel: () -> Void
    let onSave: (String, DDNSProviderKind, DDNSCredential?) -> [DDNSValidationError]

    @State private var name: String
    @State private var provider: DDNSProviderKind
    @State private var primaryText: String = ""
    @State private var secondaryText: String = ""
    @State private var issues: [DDNSValidationError] = []

    init(draft: DDNSAccountDraft,
         onCancel: @escaping () -> Void,
         onSave: @escaping (String, DDNSProviderKind, DDNSCredential?) -> [DDNSValidationError]) {
        self.draft = draft
        self.onCancel = onCancel
        self.onSave = onSave
        _name = State(initialValue: draft.name)
        _provider = State(initialValue: draft.provider)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(draft.isNew ? L10n.t("添加 DNS 服务商") : L10n.t("编辑 DNS 服务商"))
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: DS.Space.md,
                 verticalSpacing: DS.Space.sm) {
                GridRow {
                    label(L10n.t("名称"))
                    TextField(L10n.t("例如：我的域名"), text: $name)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 320)
                }
                GridRow {
                    label(L10n.t("服务商"))
                    Picker("", selection: $provider) {
                        ForEach(DDNSProviderKind.allCases) { kind in
                            Text(kind.displayName).tag(kind)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 200)
                    .disabled(!draft.isNew)
                }
                ForEach(provider.credentialFields) { field in
                    GridRow {
                        label(field.label)
                        credentialInput(field)
                    }
                }
            }

            Text(draft.isNew
                 ? L10n.t("凭据只保存在 macOS 钥匙串中，不会写入配置文件或日志。")
                 : L10n.t("已保存的凭据不会显示。留空表示保持不变，填写则覆盖保存。"))
                .font(.caption)
                .foregroundStyle(.secondary)

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(issues, id: \.message) { issue in
                        Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                    }
                }
            }

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.isNew ? L10n.t("保存并连接") : L10n.t("保存")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 560)
    }

    @ViewBuilder
    private func credentialInput(_ field: DDNSCredentialField) -> some View {
        let binding = field.slot == .primary ? $primaryText : $secondaryText
        let placeholder = draft.isNew
            ? field.placeholder
            : L10n.t("留空表示保留已保存的凭据")
        Group {
            if field.isSecret {
                SecureField(placeholder, text: binding)
            } else {
                TextField(placeholder, text: binding)
            }
        }
        .textFieldStyle(.roundedBorder)
        .frame(width: 320)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 110, alignment: .trailing)
    }

    private func save() {
        issues = []
        let trimmedPrimary = primaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecondary = secondaryText.trimmingCharacters(in: .whitespacesAndNewlines)
        var credential: DDNSCredential?
        if draft.isNew {
            credential = DDNSCredential(primary: trimmedPrimary,
                                        secondary: trimmedSecondary.isEmpty ? nil : trimmedSecondary)
        } else if !trimmedPrimary.isEmpty || !trimmedSecondary.isEmpty {
            credential = DDNSCredential(
                primary: trimmedPrimary,
                secondary: provider.needsSecondaryCredential && !trimmedSecondary.isEmpty
                    ? trimmedSecondary : nil)
        }
        issues = onSave(name, provider, credential)
    }
}

// MARK: - 规则编辑

struct DDNSRuleEditorView: View {

    let draft: DDNSRuleDraft
    let accounts: [DDNSAccount]
    let zones: [DDNSZone]
    let records: [DDNSRecord]
    let onCancel: () -> Void
    let onSave: (DDNSRule) -> [DDNSValidationError]

    @State private var accountID: UUID
    @State private var zone: String
    @State private var name: String
    @State private var ipv4Enabled: Bool
    @State private var ipv6Enabled: Bool
    @State private var ttlText: String
    @State private var intervalText: String
    @State private var isEnabled: Bool
    @State private var selectedRecordID: String = ""
    @State private var issues: [DDNSValidationError] = []

    init(draft: DDNSRuleDraft,
         accounts: [DDNSAccount],
         zones: [DDNSZone],
         records: [DDNSRecord],
         onCancel: @escaping () -> Void,
         onSave: @escaping (DDNSRule) -> [DDNSValidationError]) {
        self.draft = draft
        self.accounts = accounts
        self.zones = zones
        self.records = records
        self.onCancel = onCancel
        self.onSave = onSave
        let rule = draft.rule
        _accountID = State(initialValue: rule.accountID)
        _zone = State(initialValue: rule.zone)
        _name = State(initialValue: rule.name)
        _ipv4Enabled = State(initialValue: rule.ipv4Enabled)
        _ipv6Enabled = State(initialValue: rule.ipv6Enabled)
        _ttlText = State(initialValue: "\(rule.ttl)")
        _intervalText = State(initialValue: "\(rule.intervalSeconds)")
        _isEnabled = State(initialValue: rule.isEnabled)
    }

    private var availableRecords: [DDNSRecord] {
        records.filter {
            $0.accountID == accountID
                && ($0.type == "A" || $0.type == "AAAA")
        }
    }

    private var availableZones: [DDNSZone] {
        zones.filter { $0.accountID == accountID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            Text(draft.isNew ? L10n.t("添加自动同步规则") : L10n.t("编辑自动同步规则"))
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: DS.Space.md,
                 verticalSpacing: DS.Space.sm) {
                GridRow {
                    label(L10n.t("服务商账户"))
                    Picker("", selection: $accountID) {
                        ForEach(accounts) { account in
                            Text("\(account.name) · \(account.provider.displayName)")
                                .tag(account.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 300)
                    .disabled(!draft.isNew)
                }
                GridRow {
                    label(L10n.t("现有条目"))
                    Picker("", selection: $selectedRecordID) {
                        Text(L10n.t("手动填写")).tag("")
                        ForEach(availableRecords) { record in
                            Text("\(record.fqdn)  \(record.type)  \(record.value)")
                                .tag(record.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 420)
                    .onChange(of: selectedRecordID) { _, newValue in
                        guard !newValue.isEmpty,
                              let record = availableRecords.first(where: { $0.id == newValue }) else {
                            return
                        }
                        zone = record.zone
                        name = record.name
                    }
                }
                GridRow {
                    label(L10n.t("域名区域"))
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("example.com", text: $zone)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 320)
                        if !availableZones.isEmpty {
                            Text(L10n.f("该账户已有区域：{0}",
                                        availableZones.map(\.name).joined(separator: "、")))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text(L10n.t("根域名，例如 example.com。刷新 DNS 条目后会列出账户里的区域。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                GridRow {
                    label(L10n.t("主机记录"))
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("@ 或 www", text: $name)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 320)
                        Text(L10n.t("@ 表示根域名本身，www 表示 www.域名。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    label(L10n.t("地址类型"))
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(L10n.t("IPv4：自动获取公网 IPv4，更新 A 记录"), isOn: $ipv4Enabled)
                        Toggle(L10n.t("IPv6：自动获取公网 IPv6，更新 AAAA 记录"), isOn: $ipv6Enabled)
                    }
                }
                GridRow {
                    label(L10n.t("TTL（秒）"))
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("600", text: $ttlText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        Text(L10n.t("范围 60 到 86400 秒"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    label(L10n.t("同步间隔（秒）"))
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("300", text: $intervalText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                        Text(L10n.t("范围 30 到 86400 秒"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                GridRow {
                    label(L10n.t("状态"))
                    Toggle(L10n.t("启用这条规则"), isOn: $isEnabled)
                }
            }

            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(issues, id: \.message) { issue in
                        Label(issue.message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(DS.Tone.critical)
                    }
                }
            }

            Text(L10n.t("保存后会立即同步一次；之后每隔同步间隔检查公网地址与 DNS 记录，发现不一致或记录缺失时自动更新或创建。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(L10n.t("取消")) { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button(draft.isNew ? L10n.t("添加并同步") : L10n.t("保存")) { save() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(DS.Space.xl)
        .frame(minWidth: 620)
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(width: 120, alignment: .trailing)
    }

    private func save() {
        var rule = draft.rule
        rule.id = draft.ruleID
        rule.accountID = accountID
        rule.zone = zone
        rule.name = name
        rule.ipv4Enabled = ipv4Enabled
        rule.ipv6Enabled = ipv6Enabled
        rule.ttl = Int(ttlText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        rule.intervalSeconds = Int(intervalText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        rule.isEnabled = isEnabled
        issues = onSave(rule)
    }
}
