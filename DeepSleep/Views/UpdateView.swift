//
//  UpdateView.swift
//  Deep Sleep
//
//  「更新」页：应用自身的自动更新，以及特权助手的版本与更新。
//
//  界面约定：
//    - 版本信息用 MetricTile + StatusPill：数字一眼可见，状态另有文字。
//    - 「立即检查」是次要操作；真正要点的「立即更新并重启」才用主按钮。
//    - 校验细节不写在页面上：更新走的是「下载 → 校验 → 替换」这条固定流程，
//      用户要知道的只是「装之前先问我一句」那个开关与结果。
//

import SwiftUI

struct UpdateView: View {

    @ObservedObject private var updates = UpdateManager.shared
    @ObservedObject private var helper = HelperVersionManager.shared

    /// 检测到的助手差异，等待用户决定要不要更新。
    @State private var helperDifference: HelperVersionManager.State?
    @State private var showHelperDifference = false

    /// 操作结束后的回话。每一个分支都必须有话说 ——
    /// 用户点了按钮却什么都没弹，会被理解成「功能坏了」。
    @State private var helperReply: HelperReply?
    @State private var showHelperReply = false

    private struct HelperReply {
        let title: String
        let message: String
        let isError: Bool
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            applicationCard
            helperCard
            donationCard
        }
    }

    // MARK: - 赞助

    /// 页面底部的赞助入口：二维码与链接共用同一个地址常量。
    private var donationCard: some View {
        SectionCard(
            title: L10n.t("支持 Deep Sleep"),
            symbol: "heart.fill",
            accent: .pink
        ) {
            HStack(alignment: .center, spacing: DS.Space.lg) {
                if let qr = DonationQRCode.image {
                    Image(nsImage: qr)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: DS.Metric.donationQRCodeSize,
                               height: DS.Metric.donationQRCodeSize)
                        .padding(DS.Space.sm)
                        .background(
                            Color.white,
                            in: RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.Radius.chip, style: .continuous)
                                .strokeBorder(DS.Tone.hairline)
                        )
                        .accessibilityLabel(L10n.t("爱发电赞助二维码"))
                }

                VStack(alignment: .leading, spacing: DS.Space.sm) {
                    Text(L10n.t("如果觉得 DeepSleep 帮到你的话，能否赞助一下？"))
                        .font(.body.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Text(L10n.t("请我喝一杯咖啡，支持我继续创作。"))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    if let url = URL(string: DonationQRCode.urlString) {
                        HStack(spacing: DS.Space.sm) {
                            Link(destination: url) {
                                Label(L10n.t("在爱发电赞助"), systemImage: "arrow.up.right.square")
                            }
                            .buttonStyle(.bordered)

                            Text(DonationQRCode.urlString)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                        }
                    }
                }

                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - 应用更新

    private var applicationCard: some View {
        SectionCard(
            title: L10n.t("应用更新"),
            subtitle: L10n.t("校验通过后替换本应用并重新启动。"),
            symbol: "arrow.down.circle",
            accent: .accentColor
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.md) {
                    MetricTile(
                        title: L10n.t("当前版本"),
                        value: updates.currentVersionDisplay,
                        status: L10n.t("已安装"),
                        tint: .primary
                    )
                    MetricTile(
                        title: L10n.t("最新版本"),
                        value: latestVersion,
                        status: latestVersionStatus,
                        tint: latestVersionTint
                    )
                }

                HStack(spacing: DS.Space.sm) {
                    StatusPill(text: updates.phase.text, isActive: updates.phase.isBusy, color: phaseColor)
                    Spacer(minLength: 0)
                }

                Toggle(isOn: Binding(
                    get: { updates.automaticallyChecks },
                    set: { updates.automaticallyChecks = $0 }
                )) {
                    Text("定期自动检查更新").font(.body.weight(.medium))
                }
                .toggleStyle(.switch)

                Text(updates.automaticallyChecks
                     ? L10n.t("每天检查一次。发现新版本时不会自动下载，只在左侧「更新」旁显示一个红点，点进这一页再手动下载。")
                     : L10n.t("关掉之后只有你在下面点「立即检查」才会去看有没有新版本。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle(isOn: Binding(
                    get: { updates.asksBeforeInstalling },
                    set: { updates.asksBeforeInstalling = $0 }
                )) {
                    Text("装之前先问我一句").font(.body.weight(.medium))
                }
                .toggleStyle(.switch)

                Text(updates.asksBeforeInstalling
                     ? L10n.t("新版本下载并校验完之后会停在这里，等你点「立即更新并重启」再换。")
                     : L10n.t("新版本下载并校验完之后直接换掉并重启，中途不问你。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    Text(L10n.t("更新渠道")).font(.body.weight(.medium))
                    Picker("", selection: Binding(
                        get: { updates.updateChannel },
                        set: { updates.updateChannel = $0 }
                    )) {
                        ForEach(UpdateChannel.allCases) { channel in
                            Text(channel.title).tag(channel)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(updates.phase.isBusy)
                    Text(updates.updateChannel.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                // 下载进度：phase 是 downloading 时显示；其它阶段不显示。
                if case .downloading(_, let progress) = updates.phase {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                    Text(String(format: "%.0f%%", progress * 100))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                // 需要管理员权限时把话说在前面 —— 别让用户点了按钮才知道要输密码。
                if updates.installNeedsAdministrator {
                    Label {
                        Text("应用装在当前用户写不进去的目录里"
                             + L10n.t("（通常是 /Applications），更新时需要一次管理员授权。"))
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "lock.trianglebadge.exclamationmark")
                    }
                    .foregroundStyle(DS.Tone.caution)
                }

                lastResultRow

                HStack(spacing: DS.Space.sm) {
                    // 检查是次要操作：不做主按钮样式。
                    Button {
                        Task { await updates.checkForUpdates() }
                    } label: {
                        Label("立即检查", systemImage: "arrow.clockwise")
                    }
                    .disabled(updates.phase.isBusy)

                    if updates.canDownloadAvailableUpdate {
                        Button {
                            Task { await updates.downloadAvailableUpdate() }
                        } label: {
                            Label(downloadButtonTitle, systemImage: "arrow.down.circle")
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if updates.phase.readyVersion != nil {
                        Button {
                            Task { await updates.installAndRelaunch() }
                        } label: {
                            Label("立即更新并重启", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(.borderedProminent)

                        Button("稍后") { updates.discardPreparedUpdate() }
                    }

                    Spacer(minLength: 0)
                }
            }
        }
    }

    private var downloadButtonTitle: String {
        if case .failed = updates.phase { return L10n.t("重试下载") }
        return L10n.t("下载更新")
    }

    /// 上一次更新的结果。
    ///
    /// 应用是在退出之后才被替换的，所以「成没成」只有下次启动才知道 ——
    /// 这一块就是给用户看那个结果的。
    private var lastResultRow: some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            StatusPill(
                text: L10n.f("上次更新：{0}", updates.lastUpdateOutcome.statusText),
                isActive: updates.lastUpdateOutcome.statusText != "未装过",
                color: lastResultColor
            )
            Text(updates.lastUpdateOutcome.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(DS.Space.sm)
        .insetPanel()
    }

    private var lastResultColor: Color {
        switch updates.lastUpdateOutcome {
        case .never:        return DS.Tone.idle
        case .success:      return DS.Tone.good
        case .failure:      return DS.Tone.critical
        }
    }

    /// 最新可用版本。还没查过就是「—」，不拿当前版本冒充。
    private var latestVersion: String {
        switch updates.phase {
        case .upToDate(let current):   return current
        case .available(let version):  return version
        case .downloading(let version, _): return version
        case .verifying(let version):  return version
        case .ready(let version):      return version
        case .installing(let version): return version
        case .awaitingAuthorization(let version): return version
        case .relaunching(let version): return version
        case .installFailed(let version, _): return version
        default:                       return "—"
        }
    }

    private var latestVersionStatus: String {
        switch updates.phase {
        case .upToDate:                return L10n.t("已是最新")
        case .available:               return L10n.t("可更新")
        case .downloading:             return L10n.t("下载中")
        case .verifying:               return L10n.t("校验中")
        case .ready:                  return L10n.t("已就绪")
        case .installing:              return L10n.t("安装中")
        case .awaitingAuthorization:   return L10n.t("等待授权")
        case .relaunching:             return L10n.t("重启中")
        case .installFailed:           return L10n.t("安装失败")
        case .checking:                return L10n.t("正在检查")
        case .failed:                  return L10n.t("失败")
        default:                       return L10n.t("尚未检查")
        }
    }

    private var latestVersionTint: Color {
        switch updates.phase {
        case .upToDate:  return DS.Tone.good
        case .available, .ready: return DS.Tone.caution
        case .installFailed, .failed: return DS.Tone.critical
        case .checking, .downloading, .verifying, .installing,
             .awaitingAuthorization, .relaunching:
            return DS.Tone.info
        default:         return DS.Tone.idle
        }
    }

    private var phaseColor: Color {
        switch updates.phase {
        case .upToDate:   return DS.Tone.good
        case .ready:      return DS.Tone.caution
        case .installFailed, .failed: return DS.Tone.critical
        case .available:  return DS.Tone.info
        case .checking, .downloading, .verifying, .installing,
             .awaitingAuthorization, .relaunching:
            return DS.Tone.info
        default:          return DS.Tone.idle
        }
    }

    // MARK: - 助手版本

    private var helperCard: some View {
        SectionCard(
            title: L10n.t("特权助手版本"),
            subtitle: L10n.t("助手代码没变就不会重装。这种更新不需要再输密码。"),
            symbol: "lock.shield",
            accent: helper.state.needsAttention ? DS.Tone.caution : DS.Tone.good
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.md) {
                    MetricTile(
                        title: L10n.t("助手状态"),
                        value: helperShortVersion,
                        status: helper.state.needsAttention ? L10n.t("需要处理") : L10n.t("正常"),
                        tint: helper.state.needsAttention ? DS.Tone.caution : DS.Tone.good
                    )
                }

                HStack(spacing: DS.Space.sm) {
                    StatusPill(
                        text: helper.state.needsAttention ? L10n.t("需要处理") : L10n.t("正常"),
                        isActive: !helper.state.needsAttention,
                        color: helper.state.needsAttention ? DS.Tone.caution : DS.Tone.good
                    )
                    Spacer(minLength: 0)
                }

                Text(helper.state.text)
                    .font(.caption)
                    .foregroundStyle(helper.state.needsAttention ? Color.primary : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: DS.Space.sm) {
                    Button {
                        Task { await checkHelper() }
                    } label: {
                        Label(helper.isUpdating ? L10n.t("正在更新…") : L10n.t("立即检查并更新"),
                              systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(helper.isUpdating)

                    if helper.isUpdating {
                        ProgressView().controlSize(.small)
                    }

                    Spacer(minLength: 0)
                }
            }
        }
        // 发现差异时先问一句再动手：替换的是 root 二进制，
        // 闷头替换会让用户不知道刚才发生了什么 —— 那正是这次要修的问题。
        .alert("助手版本与内置的不同", isPresented: $showHelperDifference,
               presenting: helperDifference) { _ in
            Button("现在更新") { Task { await applyHelperUpdate() } }
            Button("暂不更新", role: .cancel) { }
        } message: { difference in
            Text(differenceMessage(difference))
        }
        // 结果一律回话：成功、已是最新、需要重装、失败，各有各的说法。
        .alert(helperReply.map { $0.isError ? "⚠︎ \($0.title)" : $0.title } ?? "",
               isPresented: $showHelperReply, presenting: helperReply) { _ in
            Button("好", role: .cancel) { }
        } message: { reply in
            Text(reply.message)
        }
        // 打开这一页就先探一次：状态是上一次探测的快照，
        // 不刷新的话刚启动那几秒会显示成「未安装」。
        .task { _ = await helper.refresh() }
    }

    /// 助手的版本标识：装好的那份与内置的那份的摘要前缀。
    private var helperShortVersion: String {
        switch helper.state {
        case .upToDate(let installed):
            return HelperVersionManager.State.short(installed)
        case .outdated(let installed, let target):
            return "\(HelperVersionManager.State.short(installed)) → \(HelperVersionManager.State.short(target))"
        case .notInstalled:
            return L10n.t("未安装")
        case .unreachable:
            return L10n.t("无响应")
        case .needsReinstall:
            return L10n.t("旧版")
        case .updateFailed:
            return L10n.t("更新失败")
        }
    }

    // MARK: - 助手版本：检查与更新

    /// 先只看不动，再根据看到的结果决定下一步说什么、做什么。
    private func checkHelper() async {
        switch await helper.refresh() {
        case .outdated:
            // 有差异：交给确认对话框，用户点了才更新。
            helperDifference = helper.state
            showHelperDifference = true
        case .upToDate(let digest):
            reply(title: L10n.t("已经是最新"),
                  message: L10n.t("已安装的助手与内置的那一份内容一致")
                      + L10n.f("（摘要 {0}），不需要更新。", HelperVersionManager.State.short(digest)),
                  isError: false)
        case .notInstalled:
            reply(title: L10n.t("尚未启用完全控制"),
                  message: L10n.t("没有检测到已安装的特权助手。到「完全控制」页启用之后会把它装上。"),
                  isError: false)
        case .needsReinstall:
            reply(title: L10n.t("需要重新授权安装一次"),
                  message: L10n.t("装着的助手是旧版本，不认识自动更新命令，无法就地替换。")
                      + L10n.t("请到「完全控制」页先「停用并卸载」，再点「启用完全控制」——")
                      + L10n.t("只需一次管理员授权。"),
                  isError: true)
        case .unreachable:
            reply(title: L10n.t("助手没有响应"),
                  message: L10n.t("助手装上了但没回应，卡在 launchd 那一层，")
                      + L10n.t("发更新命令也不会有结果。到「完全控制」页停用再启用一次试试。"),
                  isError: true)
        case .updateFailed(let reason):
            reply(title: L10n.t("上一次更新没成功"), message: reason, isError: true)
        }
    }

    /// 用户确认后的真正更新。
    private func applyHelperUpdate() async {
        switch await helper.updateNow() {
        case .updated(let digest):
            reply(title: L10n.t("助手已更新"),
                  message: L10n.t("助手已替换为内置的那一份")
                      + L10n.f("（摘要 {0}）并重新启动，", HelperVersionManager.State.short(digest))
                      + L10n.t("原有的断言与设置会自动重建。"),
                  isError: false)
        case .noChange(let digest):
            reply(title: L10n.t("不需要更新"),
                  message: L10n.t("再确认时两边已经一致")
                      + L10n.f("（摘要 {0}）。", HelperVersionManager.State.short(digest)),
                  isError: false)
        case .needsReinstall:
            reply(title: L10n.t("需要重新授权安装一次"),
                  message: L10n.t("这个助手是旧版本，不认识自动更新命令。")
                      + L10n.t("请到「完全控制」页先「停用并卸载」，再点「启用完全控制」。"),
                  isError: true)
        case .notInstalled:
            reply(title: L10n.t("尚未启用完全控制"),
                  message: L10n.t("没有检测到已安装的特权助手，无需更新。"), isError: false)
        case .unreachable:
            reply(title: L10n.t("助手没有响应"),
                  message: L10n.t("助手没有回应，更新没有开始。")
                      + L10n.t("可尝试在「完全控制」页停用再启用一次。"),
                  isError: true)
        case .failed(let reason):
            reply(title: L10n.t("更新失败"), message: reason, isError: true)
        }
    }

    private func reply(title: String, message: String, isError: Bool) {
        helperReply = HelperReply(title: title, message: message, isError: isError)
        showHelperReply = true
    }

    private func differenceMessage(_ state: HelperVersionManager.State) -> String {
        guard case .outdated(let installed, let target) = state else { return "" }
        return L10n.f("已安装的助手摘要 {0}，", HelperVersionManager.State.short(installed))
            + L10n.f("应用内置的是 {0}。\n\n", HelperVersionManager.State.short(target))
            + L10n.t("更新由助手就地替换自己的二进制完成（它已经是 root，不需要再输密码），")
            + L10n.t("替换期间它会重启一次，随后自动恢复原有的断言与设置。\n\n")
            + L10n.t("通常出现在刚升级过应用、或应用与助手的版本错开的时候。")
    }

    }

