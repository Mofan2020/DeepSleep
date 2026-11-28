//
//  MonitoringView.swift
//  Deep Sleep
//
//  系统监控页：实时总览 + 60 秒趋势 + 每核心 CPU + 内存明细 + 磁盘卷 +
//  进程排行，下面才是阈值与告警设置。
//
//  数据来源分两条，节奏不同：
//   - 每秒一次：SystemMetricsCollector（本机内核读，1 秒）。
//     CPU 曲线 / 内存曲线 / 每核心占用 / 内存明细 / 卷 / 网络速率 / 负载 / 开机时长。
//   - 三秒一次：SystemMonitor.liveSnapshot()（走特权助手拿进程快照）。
//     进程排行与整机累计口径来自这里；助手不可用时这些项显示「不可用」。
//   - 三秒一次：GPU / NPU 使用率（本机 IOKit 的 IOAccelerator 性能计数器，
//     不需要特权助手）。NPU 在 macOS 上没有公开的使用率计数器，那一格显示
//     「不可用」并说明原因。
//
//  为什么曲线用本机采样而不是助手：助手一次快照要 3~5 秒，拿来喂
//  每秒一个点的曲线会变成台阶。曲线的目的是看趋势，1 秒粒度才有意义；
//  进程排行仍然只认助手的数据（那需要 root 才能读别人的进程）。
//
//  2026-11 界面换新（只改怎么显示，不改显示什么数据）：
//   - 四个指标块换成 MetricTile，自带状态词 + 进度条（颜色不能是唯一区分手段）。
//   - 进程排行换成原生 Table，可按名称 / PID / RSS / CPU 排序。
//   - 阈值行换成 LabeledContent + Slider。
//   - 采样间隔、刷新节流、数据来源一个字没动。
//

import SwiftUI
import Charts

/// 进程表的一行。
///
/// `ProcessStats.Record` 在 Shared 里且不是 Identifiable（那边不能改），
/// 所以这里包一层：pid 就是它天然的主键。
struct MoProcessRow: Identifiable {

    let record: ProcessStats.Record
    /// 行状态词（颜色 + 文字双编码用）。
    let statusText: String
    /// 状态是不是「需要注意」。
    let statusIsWarning: Bool

    var id: pid_t { record.pid }
    var name: String { record.name }
    var pid: pid_t { record.pid }
    var rssBytes: UInt64 { record.rssBytes }
    var cpuPercent: Double { record.cpuPercent }
}

struct MonitoringView: View {

    @EnvironmentObject private var sleep: SleepController
    @State private var config: MonitorConfig = .default
    /// 面板自己的显示阈值（独立 UserDefaults 键，不进 MonitorConfig）。
    @State private var metricThresholds: SystemMetrics.MetricThresholds = .default
    @State private var helperStatus: String = L10n.t("未探测")
    @State private var lastEventDescription: String = L10n.t("无")
    @State private var lastEventAt: Date?

    /// 每秒 Tick 会刷新这张快照。
    @State private var snapshot: SystemMonitor.LiveSnapshot = .init(
        ramPercent: 0, cpuPercent: 0, cpuTempC: nil, topThree: [], updatedAt: .distantPast
    )
    /// 最近 60 秒的采样点，每秒追加一个，满了丢最旧的。
    @State private var history = SystemMetrics.MetricHistory(capacity: 60)
    @State private var refreshTick: Int = 0

    /// 进程排行的排序口径（原生 Table 的列排序）。
    @State private var processSortOrder: [KeyPathComparator<MoProcessRow>] = [
        KeyPathComparator(\MoProcessRow.cpuPercent, order: .reverse)
    ]
    /// 监控总开关关着时，面板自己向助手要一份进程排行（5 秒一次）。
    @State private var fetchedTopByCPU: [ProcessStats.Record] = []
    @State private var fetchedTopByMemory: [ProcessStats.Record] = []
    @State private var lastProcessFetchAt: Date = .distantPast
    @State private var isFetchingProcesses = false

    /// 进程表的固定高度。
    ///
    /// 页面本身在 ScrollView 里，Table 必须自己占一个确定的高度，
    /// 否则它会按内容撑开、把外层滚动条顶没。
    private static let processTableHeight: CGFloat = 320

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.lg) {
            liveStatusCard

            insightCard

            trendCard

            if !snapshot.perCoreCPUPercent.isEmpty {
                coreUsageCard
            }

            memoryCard

            diskCard

            processCard

            monitoringControlCard

            thresholdCard

            statusCard

            Spacer(minLength: 0)
        }
        .onAppear {
            config = MonitorConfig.load()
            metricThresholds = .load()
            SystemMonitor.shared.updateConfig(config)
            // 面板的实时数据不依赖「系统监控」总开关 —— 打开页面就开始采。
            // GPU / NPU 跟着监控配置的采样间隔走，不另起一套更快的轮询。
            SystemMetricsCollector.shared.start(
                acceleratorIntervalSeconds: config.sampleIntervalSeconds)
            refreshLastEvent()
            Task {
                await refreshLiveSnapshot()
                appendHistoryPoint()
                await probeAndMaybeShowHint()
                await refreshProcessListIfNeeded(force: true)
            }
        }
        .onDisappear {
            // 离开页面就停采，不给后台留每秒一次的定时器。
            SystemMetricsCollector.shared.stop()
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            refreshTick += 1
            refreshLastEvent()
            Task {
                await refreshLiveSnapshot()
                appendHistoryPoint()
                await refreshProcessListIfNeeded()
            }
        }
    }

    // MARK: - 顶部「系统状态」

    private var liveStatusCard: some View {
        SectionCard(
            title: L10n.t("系统状态"),
            subtitle: liveStatusSubtitle,
            symbol: "gauge.with.dots.needle.50percent",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                // 首屏最要紧的四块（CPU / 内存 / 磁盘 / 网络）排在网格最前。
                // 后面三块（温度 / GPU / NPU）是「看情况才关心」的，
                // 排在后面不碍事。
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: DS.Space.md),
                        GridItem(.flexible(), spacing: DS.Space.md)
                    ],
                    spacing: DS.Space.md
                ) {
                    cpuTile
                    memoryTile
                    rootVolumeTile
                    networkTile
                    temperatureTile
                    gpuTile
                    npuTile
                }

                liveReadoutPanel

                if let note = staleNote {
                    Label(note.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(note.tone)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: 指标块（MetricTile）

    private var cpuTile: some View {
        let value = cpuPercentValue
        return MetricTile(
            title: "CPU",
            value: value.map { String(format: "%.0f", $0) } ?? "—",
            unit: value == nil ? nil : "%",
            status: cpuStatusText,
            tint: cpuColor,
            progress: value.map { $0 / 100 },
            symbol: "cpu"
        )
    }

    private var memoryTile: some View {
        let value = memoryPercentValue
        return MetricTile(
            title: L10n.t("内存"),
            value: value.map { String(format: "%.0f", $0) } ?? "—",
            unit: value == nil ? nil : "%",
            status: memoryStatusText,
            tint: ramColor,
            progress: value.map { $0 / 100 },
            symbol: "memorychip"
        )
    }

    private var temperatureTile: some View {
        let value = snapshot.cpuTempC
        return MetricTile(
            title: L10n.t("CPU 温度"),
            value: value.map { String(format: "%.1f", $0) } ?? "—",
            unit: value == nil ? nil : "°C",
            status: temperatureStatusText,
            tint: cpuTempColor,
            progress: value.map { $0 / 100 },
            symbol: "thermometer.medium"
        )
    }

    private var rootVolumeTile: some View {
        let fraction = rootVolume?.usedFraction
        return MetricTile(
            title: L10n.t("磁盘（根卷）"),
            value: fraction.map { String(format: "%.0f", $0 * 100) } ?? "—",
            unit: fraction == nil ? nil : "%",
            status: rootVolumeStatusText,
            tint: rootVolumeColor,
            progress: fraction,
            symbol: "internaldrive"
        )
    }

    /// 网络速率（下行）。
    ///
    /// 之前网络只在下面的次级读数里以一行文字出现，得滚过指标块才看得到；
    /// 现在提到首屏，和 CPU / 内存 / 磁盘并列 —— 四个最常看的指标一眼能扫完。
    ///
    /// 只放下行：上行留在下面的读数面板里。同一个数在一页里出现两次，
    /// 用户会以为是两个不同的读数。
    private var networkTile: some View {
        let rate = snapshot.networkRate?.downloadBytesPerSecond
        let parts = rate.map { rateParts($0) }
        return MetricTile(
            title: L10n.t("网络（下行）"),
            value: parts?.value ?? L10n.t("不可用"),
            unit: parts?.unit,
            status: networkStatusText,
            tint: networkTone,
            progress: nil,
            symbol: "arrow.down"
        )
    }

    /// 网络的状态词：跟面板上那条高亮线比。
    private var networkStatusText: String {
        guard snapshot.networkRate != nil else { return L10n.t("正在采样") }
        if isNetworkOverThreshold { return L10n.t("超过阈值") }
        return L10n.t("正常")
    }

    private var networkTone: Color {
        guard snapshot.networkRate != nil else { return DS.Tone.idle }
        return isNetworkOverThreshold ? DS.Tone.caution : DS.Tone.good
    }

    private var isNetworkOverThreshold: Bool {
        guard let rate = snapshot.networkRate else { return false }
        return metricThresholds.networkBytesPerSecond > 0
            && rate.downloadBytesPerSecond >= metricThresholds.networkBytesPerSecond
    }

    /// 速率 → (数值, 单位)。跟总览页的口径一致（十进制 1000 进制）。
    private func rateParts(_ bytesPerSecond: Double) -> (value: String, unit: String) {
        let clamped = min(max(bytesPerSecond, 0), Double(UInt64.max))
        let formatted = SystemMetrics.formatBytes(UInt64(clamped.rounded()))
        let parts = formatted.split(separator: " ")
        guard parts.count == 2 else { return (formatted, "/s") }
        return (String(parts[0]), "\(parts[1])/s")
    }

    /// GPU 使用率。数据来自本机 IOKit 的 `IOAccelerator` 性能计数器，
    /// 不需要特权助手 —— 助手没装也能读到。
    private var gpuTile: some View {
        let value = snapshot.accelerator?.gpuDevicePercent
        return MetricTile(
            title: "GPU",
            value: value.map { String(format: "%.0f", $0) } ?? L10n.t("不可用"),
            unit: value == nil ? nil : "%",
            status: gpuStatusText,
            tint: value == nil ? DS.Tone.idle : DS.Tone.info,
            progress: value.map { $0 / 100 },
            symbol: "display.2"
        )
    }

    /// NPU 使用率。macOS 没有把 Apple Neural Engine 的使用率暴露给应用，
    /// 这一格大多数机器上就是「不可用」—— 如实说，别拿 0 冒充。
    private var npuTile: some View {
        let value = snapshot.accelerator?.npuPercent
        return MetricTile(
            title: "NPU",
            value: value.map { String(format: "%.0f", $0) } ?? L10n.t("不可用"),
            unit: value == nil ? nil : "%",
            status: npuStatusText,
            tint: value == nil ? DS.Tone.idle : DS.Tone.info,
            progress: value.map { $0 / 100 },
            symbol: "brain.head.profile"
        )
    }

    /// 次级读数：负载、开机时长、热压力、上行速率。
    ///
    /// 这些不是「百分比型」指标，做不成 MetricTile，用 LabeledContent 排。
    ///
    /// 下行速率已经在上面的指标块里了，这里只留上行 —— 同一个数不出现两次。
    private var liveReadoutPanel: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            LabeledContent("负载均值（1 / 5 / 15 分钟）") {
                Text(loadAverageText)
                    .monospacedDigit()
            }
            LabeledContent("已开机（自上次开机）") {
                Text(uptimeText)
                    .monospacedDigit()
            }
            LabeledContent("热压力（系统热压力等级）") {
                Text(thermalStateText)
            }
            LabeledContent("网络上行（所有物理网卡合计）") {
                Text(uploadRateText)
                    .monospacedDigit()
            }
        }
        .font(.callout)
        .padding(DS.Space.md)
        .insetPanel()
    }

    private var liveStatusSubtitle: String {
        if !config.enabled {
            return L10n.t("监控未启用：CPU / 内存 / 磁盘等本机读数照常刷新，进程排行与告警不采样。")
        }
        if snapshot.updatedAt == .distantPast {
            return L10n.t("已启用，等待第一次采样。")
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return L10n.f("已启用，每 {0} 秒采样一次；", Int(config.sampleIntervalSeconds))
            + L10n.f("当前显示 {0} 的进程快照。", f.string(from: snapshot.updatedAt))
    }

    // MARK: - 趋势曲线

    private var trendCard: some View {
        SectionCard(
            title: L10n.t("最近 60 秒"),
            subtitle: L10n.t("曲线只画趋势，不参与告警。"),
            symbol: "chart.xyaxis.line",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(spacing: DS.Space.sm) {
                    Tag(text: "CPU", color: DS.Tone.info)
                    Tag(text: L10n.t("内存（已用）"), color: .purple)
                    Spacer(minLength: DS.Space.sm)
                    Text("0–100%")
                        .caption2()
                }

                if history.samples.count >= 2 {
                    Chart {
                        // X 轴必须用采集时刻，不能用数组下标。
                        //
                        // 缓冲满了之后每采一个新点就会丢掉最旧的那个，整个数组
                        // 左移一格 —— 下标当 X 轴的话，整条曲线会跟着重新编号，
                        // 看上去就是在往回缩、在乱画。
                        //
                        // 两条线必须各自带 series：同一次循环里画两条 LineMark
                        // 而不区分 series，Charts 会把它们当成同一条线的点，
                        // CPU 的点与内存的点交替相连，画出来的是一条来回折返的
                        // 锯齿 —— 内存那条自然也就"看不见"了。
                        ForEach(history.samples, id: \.timestamp) { point in
                            LineMark(
                                x: .value(L10n.t("时刻"), point.timestamp),
                                y: .value(L10n.t("占用率"), point.cpuPercent),
                                series: .value(L10n.t("指标"), "CPU")
                            )
                            .foregroundStyle(Color.accentColor)
                            .interpolationMethod(.monotone)

                            LineMark(
                                x: .value(L10n.t("时刻"), point.timestamp),
                                y: .value(L10n.t("占用率"), point.memoryPercent),
                                series: .value(L10n.t("指标"), L10n.t("内存"))
                            )
                            .foregroundStyle(Color.purple)
                            .interpolationMethod(.monotone)
                        }
                    }
                    .chartYScale(domain: 0...100)
                    .chartXAxis(.hidden)
                    // 图例是上面手写的那两个 Tag，别再来一份系统图例。
                    .chartLegend(.hidden)
                    .chartYAxis {
                        AxisMarks(values: [0, 50, 100])
                    }
                    .frame(height: 150)
                } else {
                    Text("正在采集，两秒后出曲线。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(height: 60)
                }
            }
        }
    }

    // MARK: - 智能洞察

    /// 当前这一轮算出来的洞察。
    ///
    /// 每次 body 求值都重算 —— 输入就是 `snapshot` + `history`，
    /// 两者变了才可能变，而它们一秒才变一次，这点计算量可以忽略。
    /// **不缓存**：缓存意味着要处理失效，而这里的输入本来每次都是新的。
    private var insights: [SystemInsight] {
        SystemInsightEngine.analyze(InsightInput(
            history: history.samples,
            cpuPercent: currentCPUPercent,
            memoryPercent: currentMemoryPercent,
            memoryDetail: snapshot.memoryDetail,
            perCoreCPU: snapshot.perCoreCPUPercent,
            volumes: snapshot.volumes,
            network: snapshot.networkRate,
            loadAverage: snapshot.loadAverage.first,
            coreCount: ProcessInfo.processInfo.activeProcessorCount,
            cpuTempCelsius: snapshot.cpuTempC,
            uptimeSeconds: snapshot.uptimeSeconds
        ))
    }

    private var currentCPUPercent: Double? {
        if let local = snapshot.localCPUPercent { return local }
        guard !snapshot.isStale else { return nil }
        return snapshot.cpuPercent
    }

    private var currentMemoryPercent: Double? {
        if let detail = snapshot.memoryDetail { return detail.usedPercent }
        guard !snapshot.isStale else { return nil }
        return snapshot.ramPercent
    }

    /// 洞察卡。
    ///
    /// 没有洞察时**不显示这张卡**，而不是显示一个「一切正常」的空框 ——
    /// 一张永远在的空卡会训练用户忽略它，真出问题时也不会看。
    /// 但「读不到数据」与「一切正常」要分开：前者说明采集没跑起来，
    /// 那是一个值得说的问题。
    @ViewBuilder
    private var insightCard: some View {
        let items = insights

        if !items.isEmpty {
            SectionCard(
                title: L10n.t("洞察"),
                subtitle: L10n.t("从最近的采样里看出来的变化，带判断依据。"),
                symbol: "sparkle.magnifyingglass",
                accent: DS.Tone.info,
                accessory: AnyView(
                    Tag(text: L10n.f("{0} 条", items.count), color: DS.Tone.info)
                )
            ) {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    ForEach(items) { insight in
                        insightRow(insight)
                        if insight.id != items.last?.id {
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func insightRow(_ insight: SystemInsight) -> some View {
        HStack(alignment: .top, spacing: DS.Space.md) {
            Image(systemName: symbol(for: insight))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tone(for: insight.severity))
                .frame(width: 18)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text(insight.title)
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)

                // 依据必须有，而且带数字。用户不信的时候这是他能核对的东西。
                Text(insight.evidence)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let suggestion = insight.suggestion {
                    HStack(alignment: .top, spacing: DS.Space.xxs) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 3)
                        Text(suggestion)
                            .font(.caption)
                            .foregroundStyle(DS.Tone.info)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, DS.Space.xxs)
                }
            }

            Spacer(minLength: DS.Space.sm)
        }
        .padding(.vertical, DS.Space.xxs)
    }

    private func symbol(for insight: SystemInsight) -> String {
        switch insight.kind {
        case .fact:    return "info.circle"
        case .trend:   return "chart.line.uptrend.xyaxis"
        case .advice:  return "lightbulb"
        case .warning: return "exclamationmark.triangle"
        }
    }

    private func tone(for severity: SystemInsight.Severity) -> Color {
        switch severity {
        case .info:      return DS.Tone.idle
        case .notice:    return DS.Tone.info
        case .attention: return DS.Tone.caution
        case .critical:  return DS.Tone.critical
        }
    }

    // MARK: - 每核心 CPU

    private var coreUsageCard: some View {
        SectionCard(
            title: L10n.t("每核心 CPU"),
            subtitle: L10n.t("颜色随占用率变化，分档说明见下方图例。"),
            symbol: "cpu",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                HStack(alignment: .bottom, spacing: DS.Space.xs) {
                    ForEach(Array(snapshot.perCoreCPUPercent.enumerated()), id: \.offset) { index, value in
                        VStack(spacing: DS.Space.xs) {
                            ZStack(alignment: .bottom) {
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .fill(Color.secondary.opacity(0.12))
                                RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                                    .fill(coreColor(for: value))
                                    // 至少 2pt：0% 也留一条底线，别让核「消失」。
                                    .frame(height: max(2, 56 * min(max(value, 0), 100) / 100))
                            }
                            .frame(height: 56)
                            // 光靠颜色分不出「这根是哪一档」—— 把百分比写进
                            // 提示里，鼠标一停就能读到具体数值。
                            .help(L10n.f("{0} 号核心 {1}%", index, Int(value)))

                            Text("\(index)")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }

                HStack(spacing: DS.Space.sm) {
                    Tag(text: L10n.f("峰值 {0}", String(format: "%.0f%%", corePeak)), color: coreColor(for: corePeak))
                    Tag(text: L10n.f("均值 {0}", String(format: "%.0f%%", coreAverage)), color: DS.Tone.idle)
                    Tag(text: L10n.f("{0} 核", snapshot.perCoreCPUPercent.count), color: DS.Tone.idle)
                    Spacer(minLength: DS.Space.sm)
                }

                coreUsageLegend
            }
        }
    }

    /// 每核心占用的四档图例。
    ///
    /// 颜色不能是唯一的区分手段（设计规则 4）—— 色条本身没有文字，
    /// 所以这里把四档的档名写出来，颜色与档名一一对应。
    /// 档名与 coreColor(for:) 的分档完全一致，改一处就要改两处。
    private var coreUsageLegend: some View {
        HStack(spacing: DS.Space.md) {
            ForEach(Self.coreBands, id: \.label) { band in
                HStack(spacing: DS.Space.xxs) {
                    Circle()
                        .fill(band.tone)
                        .frame(width: 7, height: 7)
                    Text(band.label)
                        .font(.caption2)
                        .foregroundStyle(band.tone)
                }
            }
            Spacer(minLength: DS.Space.sm)
        }
    }

    /// 每核心占用的分档。文字 + 颜色一起给。
    private struct CoreBand {
        let label: String
        let tone: Color
    }

    /// 四档从低到高：占用率越高越接近 caution。
    ///
    /// 阈值与 coreColor(for:) 一致 —— 30% / 70% / 用户设定的单核高亮线。
    private static let coreBands: [CoreBand] = [
        CoreBand(label: L10n.t("正常"), tone: DS.Tone.good),
        CoreBand(label: L10n.t("偏高"), tone: DS.Tone.info),
        CoreBand(label: L10n.t("高"), tone: DS.Tone.notice),
        CoreBand(label: L10n.t("满载"), tone: DS.Tone.caution)
    ]

    private var corePeak: Double {
        snapshot.perCoreCPUPercent.max() ?? 0
    }

    private var coreAverage: Double {
        guard !snapshot.perCoreCPUPercent.isEmpty else { return 0 }
        return snapshot.perCoreCPUPercent.reduce(0, +) / Double(snapshot.perCoreCPUPercent.count)
    }

    // MARK: - 内存明细

    private var memoryCard: some View {
        SectionCard(
            title: L10n.t("内存明细"),
            subtitle: L10n.t("已用 = 应用 + 联动 + 压缩。"),
            symbol: "memorychip",
            accent: .purple
        ) {
            if let memory = snapshot.memoryDetail {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    HStack(spacing: DS.Space.sm) {
                        Text("已用")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(String(format: "%.1f%%", memory.usedPercent))
                            .font(.system(.callout, design: .monospaced).weight(.semibold))
                            .foregroundStyle(memory.usedPercent >= config.ramHighPercent ? DS.Tone.caution : Color.primary)
                        Spacer(minLength: DS.Space.sm)
                        Text("\(SystemMetrics.formatMemoryBytes(memory.usedBytes))"
                             + " / \(SystemMetrics.formatMemoryBytes(memory.totalBytes))")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }

                    memoryStackedBar(memory)

                    VStack(spacing: DS.Space.sm) {
                        memoryRow(L10n.t("应用占用"), bytes: memory.appBytes, percent: memory.appPercent, color: DS.Tone.info)
                        memoryRow(L10n.t("联动（wired）"), bytes: memory.wiredBytes, percent: memory.wiredPercent, color: DS.Tone.caution)
                        memoryRow(L10n.t("压缩"), bytes: memory.compressedBytes, percent: memory.compressedPercent, color: DS.Tone.info)
                        memoryRow(L10n.t("缓存"), bytes: memory.cachedBytes, percent: memory.cachedPercent, color: DS.Tone.notice)
                        memoryRow(L10n.t("空闲"), bytes: memory.freeBytes, percent: memory.freePercent, color: DS.Tone.idle)
                    }

                    Divider()

                    HStack(spacing: DS.Space.sm) {
                        Text("物理内存合计")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: DS.Space.sm)
                        Text(SystemMetrics.formatMemoryBytes(memory.totalBytes))
                            .font(.system(.caption, design: .monospaced))
                    }
                    HStack(spacing: DS.Space.sm) {
                        Text("交换空间")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: DS.Space.sm)
                        if memory.swapTotalBytes > 0 {
                            Text("\(SystemMetrics.formatMemoryBytes(memory.swapUsedBytes))"
                                 + " / \(SystemMetrics.formatMemoryBytes(memory.swapTotalBytes))"
                                 + "（\(String(format: "%.0f%%", memory.swapPercent))）")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(memory.swapPercent >= 90 ? DS.Tone.caution : Color.secondary)
                        } else {
                            Text("未启用")
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Text("读取不可用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 一条堆叠条：宽度按占物理内存的比例算，没被归类的那部分留成空槽。
    private func memoryStackedBar(_ memory: SystemMetrics.MemoryBreakdown) -> some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                segment(memory.appPercent, total: geo.size.width, color: DS.Tone.info)
                segment(memory.wiredPercent, total: geo.size.width, color: DS.Tone.caution)
                segment(memory.compressedPercent, total: geo.size.width, color: DS.Tone.info)
                segment(memory.cachedPercent, total: geo.size.width, color: DS.Tone.notice)
                segment(memory.freePercent, total: geo.size.width, color: DS.Tone.idle.opacity(0.3))
            }
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous))
        }
        .frame(height: 14)
    }

    private func segment(_ percent: Double, total: CGFloat, color: Color) -> some View {
        Rectangle()
            .fill(color)
            .frame(width: max(0, total * min(max(percent, 0), 100) / 100))
    }

    private func memoryRow(_ title: String, bytes: UInt64, percent: Double, color: Color) -> some View {
        HStack(spacing: DS.Space.sm) {
            RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                .fill(color)
                .frame(width: 9, height: 9)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer(minLength: DS.Space.sm)
            Text(SystemMetrics.formatMemoryBytes(bytes))
                .font(.system(.caption, design: .monospaced))
            Text(String(format: "%.1f%%", percent))
                .font(.system(.caption2, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 52, alignment: .trailing)
        }
    }

    // MARK: - 磁盘卷

    private var diskCard: some View {
        SectionCard(
            title: L10n.t("磁盘"),
            subtitle: snapshot.volumes.isEmpty ? nil : L10n.t("只列用户可见的卷与根卷，系统内部卷不展开。"),
            symbol: "internaldrive",
            accent: DS.Tone.caution
        ) {
            if snapshot.volumes.isEmpty {
                Text("读取不可用。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: DS.Space.md) {
                    ForEach(Array(snapshot.volumes.enumerated()), id: \.offset) { _, volume in
                        volumeRow(volume)
                    }
                }
            }
        }
    }

    private func volumeRow(_ volume: SystemMetrics.DiskVolume) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(spacing: DS.Space.sm) {
                Image(systemName: volume.isRemovable ? "sdcard" : "internaldrive")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(volume.name)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if volume.isRemovable {
                    Tag(text: L10n.t("可移除"), color: DS.Tone.caution)
                }
                Text(volume.mountPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: DS.Space.sm)
                Text(volumeDetailText(volume))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(volumeColor(volume))
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.12))
                    if let fraction = volume.usedFraction {
                        Capsule()
                            .fill(volumeColor(volume))
                            .frame(width: max(2, geo.size.width * min(max(fraction, 0), 1)))
                    }
                }
            }
            .frame(height: 7)
        }
    }

    private func volumeDetailText(_ volume: SystemMetrics.DiskVolume) -> String {
        guard let used = volume.usedBytes, let fraction = volume.usedFraction else {
            return L10n.f("{0} · 可用量不可用", SystemMetrics.formatBytes(volume.totalBytes))
        }
        return "\(SystemMetrics.formatBytes(used)) / \(SystemMetrics.formatBytes(volume.totalBytes))"
            + "（\(String(format: "%.0f%%", fraction * 100))）"
    }

    private func volumeColor(_ volume: SystemMetrics.DiskVolume) -> Color {
        guard let fraction = volume.usedFraction else { return .secondary }
        let percent = fraction * 100
        if percent >= metricThresholds.diskUsagePercent { return DS.Tone.caution }
        if percent >= 75 { return DS.Tone.notice }
        return .primary
    }

    // MARK: - 进程排行

    private var processCard: some View {
        SectionCard(
            title: L10n.t("进程排行"),
            subtitle: L10n.t("点表头可按名称 / PID / RSS / CPU 排序。"),
            symbol: "list.number",
            accent: DS.Tone.good
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                if processRows.isEmpty {
                    EmptyStateView(
                        title: processEmptyTitle,
                        message: processEmptyMessage,
                        systemImage: "list.number"
                    )
                } else {
                    Table(processRows, sortOrder: $processSortOrder) {
                        TableColumn("进程", value: \.name) { row in
                            Text(row.name)
                                .font(.system(.caption, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        TableColumn("PID", value: \.pid) { row in
                            Text("\(row.pid)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        TableColumn("内存 RSS", value: \.rssBytes) { row in
                            Text(SystemMetrics.formatMemoryBytes(row.rssBytes))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Int(row.rssBytes) >= config.singleProcessRAMBytes
                                                 ? DS.Tone.caution : Color.secondary)
                        }
                        TableColumn("CPU", value: \.cpuPercent) { row in
                            Text(String(format: "%.1f%%", row.cpuPercent))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(row.cpuPercent >= config.cpuHighPercent
                                                 ? DS.Tone.caution : Color.secondary)
                        }
                        TableColumn("状态", value: \.statusText) { row in
                            Tag(text: row.statusText,
                                color: row.statusIsWarning ? DS.Tone.caution : DS.Tone.good)
                        }
                    }
                    .frame(height: Self.processTableHeight)
                }
            }
        }
    }

    /// 进程表的数据源。
    ///
    /// 助手一次快照同时给「按 CPU 的 Top 10」和「按内存的 Top 10」，
    /// 这里把两份合成一份去重（同一个 pid 只留一行），
    /// 这样按名称排序时看到的才是同一批进程的全貌，
    /// 而不是「CPU 榜里名字排好序的那 10 个」。
    /// 数据来源没变，还是助手那一份快照，不额外发起扫描。
    private var processRows: [MoProcessRow] {
        let records: [ProcessStats.Record]
        if config.enabled {
            records = snapshot.topByCPU + snapshot.topByMemory
        } else {
            records = fetchedTopByCPU + fetchedTopByMemory
        }
        var seen = Set<pid_t>()
        return records
            .filter { seen.insert($0.pid).inserted }
            .map { record in
                let text = processStatusText(record)
                return MoProcessRow(
                    record: record,
                    statusText: text,
                    statusIsWarning: text != "正常"
                )
            }
    }

    private var processEmptyTitle: String {
        config.enabled ? L10n.t("暂时没有进程快照") : L10n.t("监控未启用，还没有进程数据")
    }

    private var processEmptyMessage: String {
        config.enabled
            ? L10n.t("需要助手返回进程快照（未安装 / 版本过旧 / 刚启动）。")
            : L10n.t("未启用系统监控时不主动抓进程快照；打开下面的「启用系统监控」后这里会出数据。")
    }

    /// 进程行的状态词。颜色 + 文字双编码，不能只靠颜色。
    private func processStatusText(_ record: ProcessStats.Record) -> String {
        if Int(record.rssBytes) >= config.singleProcessRAMBytes { return L10n.t("内存超限") }
        if record.cpuPercent >= config.cpuHighPercent { return L10n.t("CPU 偏高") }
        return L10n.t("正常")
    }

    // MARK: - 「系统监控」开关

    private var monitoringControlCard: some View {
        SectionCard(
            title: L10n.t("系统监控"),
            subtitle: L10n.t("关闭后下面所有阈值都不生效。"),
            symbol: "gauge.with.dots.needle.bottom.50percent",
            accent: DS.Tone.info
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                Toggle("启用系统监控", isOn: $config.enabled)
                    .toggleStyle(.switch)
                    .onChange(of: config) { _, newConfig in
                        newConfig.saveIfNotDefault()
                        SystemMonitor.shared.updateConfig(newConfig)
                        if newConfig.enabled {
                            SystemMonitor.shared.start()
                            Task { await probeAndMaybeShowHint() }
                        }
                    }
                Text(L10n.f("每 {0} 秒抓一次进程快照。", Int(config.sampleIntervalSeconds))
                     + L10n.t("整体 RAM 或 CPU 持续超标时，提示冻结或结束占用最多的 3 个进程；")
                     + L10n.t("单个进程 RAM 超标立刻提示；")
                     + L10n.t("CPU 温度超标只告警，不冻结进程。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 阈值（含 autoSuspend 服务模式禁用）

    private var thresholdCard: some View {
        SectionCard(
            title: L10n.t("阈值"),
            subtitle: nil,
            symbol: "slider.horizontal.below.rectangle",
            accent: DS.Tone.caution
        ) {
            VStack(alignment: .leading, spacing: DS.Space.md) {
                thresholdSlider(
                    title: L10n.t("RAM 使用率阈值"),
                    valueText: "\(Int(config.ramHighPercent))%",
                    slider: { Slider(value: $config.ramHighPercent, in: 50...99) }
                )

                thresholdSlider(
                    title: L10n.t("累计 CPU 阈值"),
                    valueText: "\(Int(config.cpuHighPercent))%",
                    slider: { Slider(value: $config.cpuHighPercent, in: 0...100) }
                )

                LabeledContent("持续超过阈值才告警") {
                    Stepper(value: $config.highDurationSeconds, in: 10...600, step: 10) {
                        Text(L10n.f("{0} 秒", config.highDurationSeconds))
                            .font(.system(.body, design: .monospaced))
                            .monospacedDigit()
                    }
                    .fixedSize()
                }

                thresholdSlider(
                    title: L10n.t("采样间隔"),
                    valueText: String(format: L10n.t("%.0f 秒"), config.sampleIntervalSeconds),
                    slider: { Slider(value: $config.sampleIntervalSeconds, in: 1...10, step: 1) }
                )

                LabeledContent("单进程 RAM 上限（任一进程达到即立刻告警）") {
                    Stepper(value: Binding(
                        get: { Double(config.singleProcessRAMBytes) / 1_073_741_824 },
                        set: { config.singleProcessRAMBytes = Int($0 * 1_073_741_824) }
                    ), in: 0.5...32, step: 0.5) {
                        Text(String(format: "%.2f GB",
                                    Double(config.singleProcessRAMBytes) / 1_073_741_824))
                            .font(.system(.body, design: .monospaced))
                            .monospacedDigit()
                    }
                    .fixedSize()
                }

                Divider()

                autoSuspendToggle

                if sleep.isServerModeActive {
                    Label(
                        "服务器模式期间不冻结进程 —— 冻结后台服务可能造成任务失败。",
                        systemImage: "exclamationmark.triangle"
                    )
                    .font(.caption2)
                    .foregroundStyle(DS.Tone.caution)
                }

                Divider()

                Toggle("CPU 温度告警", isOn: $config.cpuTempEnabled)
                    .toggleStyle(.switch)
                    .help("任一传感器达到阈值就告警。温度读数来自 IOHID 私有温度事件通道，"
                          + L10n.t("与 90°C 风扇兜底同一份数据。\n")
                          + L10n.t("这一档只告警，不冻结进程 —— 温度问题不是杀进程能解决的。"))

                thresholdSlider(
                    title: L10n.t("CPU 温度阈值"),
                    valueText: String(format: "%.0f°C", config.cpuTempHighCelsius),
                    slider: { Slider(value: $config.cpuTempHighCelsius, in: 40...105, step: 1) }
                )
                Text(L10n.f("温度达到 {0}°C 就告警。", Int(config.cpuTempHighCelsius))
                     + L10n.t("告警时只发通知与邮件，不会冻结进程。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()

                panelThresholdSection
            }
            .onChange(of: config) { _, newConfig in
                newConfig.saveIfNotDefault()
            }
        }
    }

    /// 阈值行：左边名字，右边当前值，下面一条原生 Slider。
    ///
    /// Slider 本身是泛型（Label / SliderTrack），这里用 @ViewBuilder 收参数，
    /// 调用点直接写 `Slider(value:...)`。
    private func thresholdSlider<SliderContent: View>(title: String,
                                                     valueText: String,
                                                     @ViewBuilder slider: () -> SliderContent) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            LabeledContent(title) {
                Text(valueText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            slider()
        }
    }

    /// 面板高亮阈值。只改颜色，不触发告警 —— 告警阈值在上面那一组。
    private var panelThresholdSection: some View {
        VStack(alignment: .leading, spacing: DS.Space.md) {
            SubsectionHeader(title: L10n.t("面板高亮线"), symbol: "paintpalette")
            Text("只决定面板上的颜色，不参与告警。改动立刻保存。")
                .caption2()

            thresholdSlider(
                title: L10n.t("磁盘用量"),
                valueText: "\(Int(metricThresholds.diskUsagePercent))%",
                slider: { Slider(value: $metricThresholds.diskUsagePercent, in: 50...99, step: 1) }
            )

            thresholdSlider(
                title: L10n.t("单核 CPU 占用"),
                valueText: "\(Int(metricThresholds.coreCPUPercent))%",
                slider: { Slider(value: $metricThresholds.coreCPUPercent, in: 50...100, step: 1) }
            )

            thresholdSlider(
                title: L10n.t("网络速率"),
                valueText: String(format: "%.0f MB/s", metricThresholds.networkBytesPerSecond / 1_048_576),
                slider: {
                    Slider(
                        value: Binding(
                            get: { metricThresholds.networkBytesPerSecond / 1_048_576 },
                            set: { metricThresholds.networkBytesPerSecond = $0 * 1_048_576 }
                        ),
                        in: 1...100,
                        step: 1
                    )
                }
            )
        }
        .onChange(of: metricThresholds) { _, newValue in
            newValue.saveIfNotDefault()
        }
    }

    /// 「过载时自动冻结 Top 3」toggle。
    ///
    /// v1.7.3 起：服务器模式开启时强制为 false + 灰。
    /// 用户原话：「服务器模式开启时，那个自动处理top3按钮的复选框直接变为未勾选且变灰」。
    /// 与 MonitoringCoordinator.handle 里的 server-mode 跳过冻结逻辑保持一致
    /// （MonitoringCoordinator 是「不弹按钮」，UI 是「不让勾选」—— 双保险）。
    private var autoSuspendToggle: some View {
        let binding = Binding<Bool>(
            get: {
                // 服务器模式期间永远返回 false；存储值还在（关闭服务器模式会恢复）
                if sleep.isServerModeActive { return false }
                return config.autoSuspend
            },
            set: { newValue in
                guard !sleep.isServerModeActive else { return }
                config.autoSuspend = newValue
                config.saveIfNotDefault()
            }
        )

        return Toggle(isOn: binding) {
            VStack(alignment: .leading, spacing: DS.Space.xxs) {
                Text("过载时自动冻结 Top 3")
                    .font(.body)
                Text(sleep.isServerModeActive
                     ? L10n.t("服务器模式已开启：冻结禁用（关闭服务器模式后可恢复）")
                     : L10n.t("必须显式开启；否则只会弹对话框让用户决定"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.switch)
        .disabled(sleep.isServerModeActive)
    }

    // MARK: - 状态卡（助手 / 最近事件）

    private var statusCard: some View {
        SectionCard(
            title: L10n.t("状态"),
            subtitle: nil,
            symbol: "info.circle"
        ) {
            VStack(alignment: .leading, spacing: DS.Space.sm) {
                LabeledContent("助手协议", value: helperStatus)
                LabeledContent("最近事件", value: lastEventDescription)
            }
            .font(.system(.body, design: .monospaced))
        }
    }

    // MARK: - 取值与配色

    private var cpuPercentValue: Double? {
        if let local = snapshot.localCPUPercent { return local }
        if !snapshot.isStale { return snapshot.cpuPercent }
        return nil
    }

    /// CPU 的状态词。颜色只表达语义，判定依据仍然是告警阈值。
    private var cpuStatusText: String {
        guard let value = cpuPercentValue else { return L10n.t("不可用") }
        if value >= config.cpuHighPercent { return L10n.t("超过阈值 · 整机 0–100%（全核合计）") }
        return L10n.t("正常 · 整机 0–100%（全核合计）")
    }

    private var cpuColor: Color {
        guard let value = cpuPercentValue else { return DS.Tone.idle }
        if value >= config.cpuHighPercent { return DS.Tone.caution }
        return DS.Tone.good
    }

    private var memoryPercentValue: Double? {
        if let memory = snapshot.memoryDetail { return memory.usedPercent }
        if !snapshot.isStale { return snapshot.ramPercent }
        return nil
    }

    private var memoryStatusText: String {
        guard let value = memoryPercentValue else { return L10n.t("不可用") }
        let detail: String
        if let memory = snapshot.memoryDetail {
            detail = L10n.f("已用 {0}", SystemMetrics.formatMemoryBytes(memory.usedBytes))
                + " / \(SystemMetrics.formatMemoryBytes(memory.totalBytes))"
        } else {
            detail = L10n.t("已用 / 物理内存")
        }
        if value >= config.ramHighPercent { return L10n.f("超过阈值 · {0}", detail) }
        return L10n.f("正常 · {0}", detail)
    }

    private var ramColor: Color {
        guard let value = memoryPercentValue else { return DS.Tone.idle }
        if value >= config.ramHighPercent { return DS.Tone.caution }
        return DS.Tone.good
    }

    private var cpuTempColor: Color {
        guard let t = snapshot.cpuTempC, config.cpuTempHighCelsius > 0 else {
            return DS.Tone.idle
        }
        if t >= config.cpuTempHighCelsius { return DS.Tone.critical }
        if t >= config.cpuTempHighCelsius * 0.9 { return DS.Tone.caution }
        return DS.Tone.good
    }

    /// 温度的状态词。
    ///
    /// 读不到数时要说清是「没读到」还是「功能关着」—— 两者的处置完全不同：
    /// 前者要去查助手，后者在界面上改开关就行。
    private var temperatureStatusText: String {
        guard config.cpuTempEnabled else { return L10n.t("已关闭") }
        guard let t = snapshot.cpuTempC else { return L10n.t("读不到 · 助手未就绪") }
        if config.cpuTempHighCelsius > 0, t >= config.cpuTempHighCelsius {
            return L10n.f("过高 · 阈值 {0}°C", Int(config.cpuTempHighCelsius))
        }
        if config.cpuTempHighCelsius > 0, t >= config.cpuTempHighCelsius * 0.9 {
            return L10n.f("偏高 · {0}", temperatureCaption)
        }
        return L10n.f("正常 · {0}", temperatureCaption)
    }

    /// 温度那一格的副标题。
    ///
    /// 读不到数时要说清是「没读到」还是「功能关着」—— 两者的处置完全不同：
    /// 前者要去查助手，后者在界面上改开关就行。
    private var temperatureCaption: String {
        if !config.cpuTempEnabled { return L10n.t("已关闭") }
        guard snapshot.cpuTempC != nil else { return L10n.t("助手未就绪时读不到") }
        return L10n.t("最高传感器读数")
    }

    private var rootVolume: SystemMetrics.DiskVolume? {
        snapshot.volumes.first { $0.mountPath == "/" }
    }

    private var rootVolumeCaption: String {
        guard let volume = rootVolume else { return L10n.t("读取失败") }
        guard let used = volume.usedBytes else {
            return L10n.f("{0} · 可用量不可用", SystemMetrics.formatBytes(volume.totalBytes))
        }
        return "\(SystemMetrics.formatBytes(used)) / \(SystemMetrics.formatBytes(volume.totalBytes))"
    }

    private var rootVolumeStatusText: String {
        guard rootVolume != nil else { return L10n.t("读不到 · 读取失败") }
        guard rootVolume?.usedFraction != nil else { return L10n.t("读不到 · 可用量不可用") }
        let detail = rootVolumeCaption
        if let fraction = rootVolume?.usedFraction, fraction * 100 >= metricThresholds.diskUsagePercent {
            return L10n.f("超过阈值 · {0}", detail)
        }
        return L10n.f("正常 · {0}", detail)
    }

    private var rootVolumeColor: Color {
        guard let fraction = rootVolume?.usedFraction else { return DS.Tone.idle }
        let percent = fraction * 100
        if percent >= metricThresholds.diskUsagePercent { return DS.Tone.caution }
        return DS.Tone.good
    }

    /// GPU 那一格的状态词。
    ///
    /// 不设阈值 —— GPU 使用率只做显示，不参与告警（用户明确只要求看数）。
    /// 所以这里不写「正常 / 偏高」，只说读到了什么、读到了多少。
    private var gpuStatusText: String {
        guard let sample = snapshot.accelerator else {
            return L10n.t("不可用 · 还没有采到加速器数据")
        }
        guard sample.hasGPUReading else {
            return L10n.t("不可用 · 这台机器没有 GPU 性能计数器")
        }
        let renderer = sample.gpuRendererPercent.map { String(format: "%.0f", $0) } ?? "—"
        let tiler = sample.gpuTilerPercent.map { String(format: "%.0f", $0) } ?? "—"
        return L10n.f("已读数 · 渲染 {0}% · 分块 {1}%", renderer, tiler)
    }

    /// NPU 那一格的状态词。
    ///
    /// macOS 没有公开 NPU 使用率，所以这一格基本上永远是「不可用」。
    /// 原因要说清楚：是这台机器上根本没有 ANE 硬件，还是有硬件但系统
    /// 没给出使用率计数器 —— 两种情况以后 macOS 补上接口时的表现不一样。
    private var npuStatusText: String {
        guard let sample = snapshot.accelerator else {
            return L10n.t("不可用 · 还没有采到加速器数据")
        }
        switch sample.npuUnavailableReason {
        case .noANEDevice:
            return L10n.t("不可用 · 这台机器没有 NPU 硬件")
        case .noUtilizationCounter:
            return L10n.t("不可用 · 系统没有公开 NPU 使用率")
        case nil:
            if sample.hasNPUReading { return L10n.t("已读数") }
            return L10n.t("不可用 · 系统没有公开 NPU 使用率")
        }
    }

    private var loadAverageText: String {
        guard !snapshot.loadAverage.isEmpty else { return L10n.t("不可用") }
        return snapshot.loadAverage
            .map { String(format: "%.2f", $0) }
            .joined(separator: " / ")
    }

    /// 开机时长。读不到时把原因一起说出来（原来是放在副标题上的）。
    private var uptimeText: String {
        guard let seconds = snapshot.uptimeSeconds else { return L10n.t("不可用（读不到 kern.boottime）") }
        return SystemMetrics.formatDuration(seconds)
    }

    private var thermalStateText: String {
        snapshot.thermalState?.displayName ?? L10n.t("不可用")
    }

    /// 上行速率。上行只在下面这一处出现 —— 下行已经提到首屏的指标块里了。
    private var uploadRateText: String {
        guard let network = snapshot.networkRate else { return L10n.t("正在采样") }
        return SystemMetrics.formatRate(network.uploadBytesPerSecond)
    }

    private func coreColor(for value: Double) -> Color {
        // 四档各占一个语义色，彼此必须可分：
        // 占用率越高越接近「满载」，所以从 good 一路升到 caution。
        if value >= metricThresholds.coreCPUPercent { return DS.Tone.caution }
        if value >= 70 { return DS.Tone.notice }
        if value >= 30 { return DS.Tone.info }
        return DS.Tone.good
    }

    // MARK: - 数据新鲜度

    /// 最近一次采样时刻。
    ///
    /// 本机采样（每秒一次）优先 —— 它决定的是上面那些指标块的读数；
    /// 助手快照只是进程排行与整机累计口径的来源。
    private var lastSampleAt: Date? {
        if let local = snapshot.localSampledAt { return local }
        return snapshot.updatedAt == .distantPast ? nil : snapshot.updatedAt
    }

    /// 超过 10 秒没有新采样，就算「数据未刷新」。
    ///
    /// 静默地显示旧读数会让人以为机器卡住了，其实只是采样停了 ——
    /// 所以这里必须明确说出来。
    private var isDataStale: Bool {
        guard let last = lastSampleAt else { return true }
        return Date().timeIntervalSince(last) > 10
    }

    /// 顶部提示。两种情况不会同时出现 —— 只保留信息量最大的那一处。
    private var staleNote: (text: String, tone: Color)? {
        if isDataStale {
            if let last = lastSampleAt {
                let seconds = Int(Date().timeIntervalSince(last))
                return (L10n.f("数据未刷新：最近一次采样在 {0} 秒前，下面的读数可能已经过时。", seconds),
                        DS.Tone.critical)
            }
            return (L10n.t("数据未刷新：还没有拿到任何采样，下面的读数暂不可用。"), DS.Tone.caution)
        }
        if snapshot.isStale {
            return (L10n.t("进程与整机累计读数还没有新采样（监控未启用或助手未就绪）；")
                    + L10n.t("上面的 CPU / 内存 / 磁盘来自本机实时采样。"), DS.Tone.caution)
        }
        return nil
    }

    // MARK: - 内部

    private func refreshLastEvent() {
        if let pair = SystemMonitor.shared.lastEventDescription() {
            let formatter = DateFormatter()
            formatter.dateStyle = .none
            formatter.timeStyle = .medium
            lastEventDescription = "\(pair.description) @ \(formatter.string(from: pair.date))"
        } else {
            lastEventDescription = L10n.t("无")
        }
    }

    /// 拉 SystemMonitor 的实时快照。SystemMonitor 内部已 tick，
    /// 这里只同步读它的内部状态；不会反向触发起停。
    @MainActor
    private func refreshLiveSnapshot() async {
        snapshot = SystemMonitor.shared.liveSnapshot()
    }

    /// 把当前值追加进 60 点环形缓冲。没有真实读数就不追加 ——
    /// 否则曲线里会出现一段假的 0%。
    @MainActor
    private func appendHistoryPoint() {
        // 同一秒内只留一个点。
        //
        // onAppear 里的第一次追加与定时器的第一拍常常挤在同一帧，
        // 两个点的时间戳会一模一样 —— 曲线的 X 轴与 id 都取时间戳，
        // 重复的键会让这一帧的点被当成同一个，曲线就会抖一下。
        if let last = history.samples.last,
           Date().timeIntervalSince(last.timestamp) < 0.5 {
            return
        }

        let cpu: Double?
        if let local = snapshot.localCPUPercent {
            cpu = local
        } else if !snapshot.isStale {
            cpu = snapshot.cpuPercent
        } else {
            cpu = nil
        }

        let memory: Double?
        if let detail = snapshot.memoryDetail {
            memory = detail.usedPercent
        } else if !snapshot.isStale {
            memory = snapshot.ramPercent
        } else {
            memory = nil
        }

        guard let cpuValue = cpu, let memoryValue = memory else { return }
        history.append(SystemMetrics.HistorySample(
            timestamp: Date(),
            cpuPercent: cpuValue,
            memoryPercent: memoryValue,
            cpuTempCelsius: snapshot.cpuTempC))
    }

    /// 监控总开关关着时，面板自己向助手要一份进程排行（5 秒一次）。
    ///
    /// 开关打开时不走这里 —— SystemMonitor 的 tick 已经在采，
    /// 再采一次等于两倍助手负载，而助手一次快照本身就要 3~5 秒。
    @MainActor
    private func refreshProcessListIfNeeded(force: Bool = false) async {
        guard !config.enabled else { return }
        guard !isFetchingProcesses else { return }
        guard force || Date().timeIntervalSince(lastProcessFetchAt) >= 5 else { return }

        isFetchingProcesses = true
        lastProcessFetchAt = Date()
        defer { isFetchingProcesses = false }

        guard let stats = try? await ProcessStatsProvider.shared.fetchStats(),
              !stats.records.isEmpty else {
            // 失败不清空上一次的结果：助手偶尔一次超时不该让列表整块消失。
            return
        }
        fetchedTopByCPU = Array(stats.records.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(10))
        fetchedTopByMemory = Array(stats.records.sorted { $0.rssBytes > $1.rssBytes }.prefix(10))
    }

    private func probeAndMaybeShowHint() async {
        let probe = await HelperClient.shared.probe()
        if !probe.reachable {
            helperStatus = L10n.t("未安装 / 不可用")
        } else if let v = probe.protocolVersion, v >= 2 {
            helperStatus = L10n.f("v{0}（已就绪）", v)
            ProcessStatsProvider.shared.resetVersionCache()
        } else {
            helperStatus = L10n.f("v{0}（需要更新）", probe.protocolVersion ?? 0)
        }
    }
}
