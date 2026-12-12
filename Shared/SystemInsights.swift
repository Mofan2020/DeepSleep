//
//  SystemInsights.swift
//  Shared
//
//  系统监控的智能洞察：从历史采样里看出「正在发生什么」，
//  而不只是把当前值摆出来。
//
//  为什么单独一个纯函数模块：
//
//    洞察的价值全在判据上。判据写错了，界面会给用户错误的建议 ——
//    比如「内存在持续泄漏」其实只是编译器在正常涨落。这种错误
//    在界面上看不出来（数字是真的，结论是错的），只能靠单测盯住。
//    所以这里**不读任何系统状态**，只吃「一串历史采样 + 当前快照」，
//    给定同样的输入必须给出同样的输出。`scripts/test-system-insights.swift`
//    直接编译这个文件跑断言。
//
//  洞察分三类，界面上的措辞也不同：
//
//    - 事实（fact）：数据就是这样的。不需要用户做什么。
//    - 趋势（trend）：在朝一个方向变。用户可能要留意。
//    - 建议（advice）：可以做点什么。必须带具体动作，不能只说「注意一下」。
//
//  「没有洞察」是一种正常状态，不硬凑。硬凑出来的洞察比没有更糟 ——
//  用户看两次都是废话，第三次就不看了，真正有问题那次也不会看。
//

import Foundation

// MARK: - 洞察

/// 一条洞察。
public struct SystemInsight: Identifiable, Equatable, Sendable {

    /// 洞察的类别。决定界面上的图标与颜色。
    public enum Kind: String, Equatable, Sendable {
        /// 陈述事实。
        case fact
        /// 趋势变化。
        case trend
        /// 可以做什么。
        case advice
        /// 需要注意的问题。
        case warning
    }

    /// 严重程度。决定排序 —— 界面上一屏只放得下几条，
    /// 用户应该先看到重要的。
    public enum Severity: Int, Comparable, Equatable, Sendable {
        case info = 0
        case notice = 1
        case attention = 2
        case critical = 3

        public static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let id: String
    public let kind: Kind
    public let severity: Severity
    /// 标题。一句话说清「是什么」。
    public let title: String
    /// 依据。说清「凭什么这么判断」，带具体数字。
    /// 用户不信的时候，这一行是他能核对的证据。
    public let evidence: String
    /// 动作建议。没有可做的就为 nil（不写「无需操作」这种废话）。
    public let suggestion: String?

    public init(id: String,
                kind: Kind,
                severity: Severity,
                title: String,
                evidence: String,
                suggestion: String? = nil) {
        self.id = id
        self.kind = kind
        self.severity = severity
        self.title = title
        self.evidence = evidence
        self.suggestion = suggestion
    }
}

// MARK: - 输入

/// 一次洞察分析需要的输入。
///
/// 全部是可选的 —— 读不到的指标就是 nil，分析时跳过相关判断，
/// 而不是拿 0 冒充「测出来是 0」。
public struct InsightInput: Sendable {

    /// 历史采样（按时间升序）。至少几条才能看出趋势。
    public var history: [SystemMetrics.HistorySample]
    /// 当前 CPU 占用（%）。
    public var cpuPercent: Double?
    /// 当前内存占用（%）。
    public var memoryPercent: Double?
    /// 内存明细。
    public var memoryDetail: SystemMetrics.MemoryBreakdown?
    /// 每核心占用（%）。
    public var perCoreCPU: [Double]
    /// 卷用量。
    public var volumes: [SystemMetrics.DiskVolume]
    /// 网络速率。
    public var network: SystemMetrics.NetworkRate?
    /// 负载均值（1 分钟）。
    public var loadAverage: Double?
    /// CPU 核数。
    public var coreCount: Int
    /// CPU 温度（°C）。
    public var cpuTempCelsius: Double?
    /// 运行时长（秒）。
    public var uptimeSeconds: Double?

    public init(history: [SystemMetrics.HistorySample] = [],
                cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                memoryDetail: SystemMetrics.MemoryBreakdown? = nil,
                perCoreCPU: [Double] = [],
                volumes: [SystemMetrics.DiskVolume] = [],
                network: SystemMetrics.NetworkRate? = nil,
                loadAverage: Double? = nil,
                coreCount: Int = ProcessInfo.processInfo.activeProcessorCount,
                cpuTempCelsius: Double? = nil,
                uptimeSeconds: Double? = nil) {
        self.history = history
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.memoryDetail = memoryDetail
        self.perCoreCPU = perCoreCPU
        self.volumes = volumes
        self.network = network
        self.loadAverage = loadAverage
        self.coreCount = max(1, coreCount)
        self.cpuTempCelsius = cpuTempCelsius
        self.uptimeSeconds = uptimeSeconds
    }
}

// MARK: - 引擎

/// 洞察引擎。纯函数。
public enum SystemInsightEngine {

    /// 算出一批洞察，按严重程度倒序。
    ///
    /// 顺序在返回前就排好，界面不用再排 —— 排序规则只应该有一处。
    public static func analyze(_ input: InsightInput) -> [SystemInsight] {
        var result: [SystemInsight] = []

        result.append(contentsOf: cpuInsights(input))
        result.append(contentsOf: memoryInsights(input))
        result.append(contentsOf: thermalInsights(input))
        result.append(contentsOf: diskInsights(input))
        result.append(contentsOf: loadInsights(input))
        result.append(contentsOf: networkInsights(input))

        return result.sorted {
            if $0.severity != $1.severity { return $0.severity > $1.severity }
            return $0.id < $1.id
        }
    }

    // MARK: - CPU

    private static func cpuInsights(_ input: InsightInput) -> [SystemInsight] {
        var out: [SystemInsight] = []
        guard let cpu = input.cpuPercent else { return out }

        // 单核打满 / 部分核心打满。
        //
        // 这两个判断分开：单核 100% 说明有个任务不能被并行化，
        // 全部核心都高说明整体算力不够。用户能做的事不一样。
        if !input.perCoreCPU.isEmpty {
            let saturated = input.perCoreCPU.filter { $0 >= 90 }.count
            let total = input.perCoreCPU.count

            if saturated == total && total > 1 {
                out.append(SystemInsight(
                    id: "cpu.all-cores-saturated",
                    kind: .warning,
                    severity: .attention,
                    title: L10n.t("所有 CPU 核心都接近满载"),
                    evidence: "\(total) 个核心中 \(saturated) 个超过 90%，整机占用 \(formatPercent(cpu))。",
                    suggestion: "如果有不急着跑的任务，可以先暂停；否则说明当前负载已经超出这台机器的算力。"
                ))
            } else if saturated > 0 && total > 1 {
                out.append(SystemInsight(
                    id: "cpu.some-cores-saturated",
                    kind: .fact,
                    severity: .notice,
                    title: L10n.f("{0} 个核心接近满载", saturated),
                    evidence: "\(total) 个核心里有 \(saturated) 个超过 90%，整机占用 \(formatPercent(cpu))。",
                    suggestion: "整机不高但个别核心打满，通常说明有个任务无法并行化（单线程瓶颈）。"
                ))
            }
        }

        // 持续高占用：看历史，而不是看当前这一秒。
        if let sustained = sustainedHighCPU(input) {
            out.append(sustained)
        }

        // 刚开机那几分钟的 CPU 高是正常的（系统建索引、启动项）。
        // 这时候不报，省得用户以为出问题了。
        return out
    }

    /// 持续高 CPU。
    ///
    /// 判据：最近 10 个采样（约 10 秒）里有 8 个以上超过 80%。
    /// 不看「当前值」是因为用户打开页面的那一秒可能正好是峰值。
    private static func sustainedHighCPU(_ input: InsightInput) -> SystemInsight? {
        let window = Array(input.history.suffix(10))
        guard window.count >= 8 else { return nil }
        let high = window.filter { $0.cpuPercent >= 80 }
        guard high.count >= window.count - 2 else { return nil }

        let average = window.map(\.cpuPercent).reduce(0, +) / Double(window.count)
        let seconds = window.count

        var evidence = "最近 \(seconds) 次采样里有 \(high.count) 次超过 80%，平均 \(formatPercent(average))。"
        // 刚开机那几分钟系统在建索引、跑启动项，这时候的满载是正常的，
        // 把原因写进依据里，省得用户以为机器出了问题。
        if let uptime = input.uptimeSeconds, uptime < 300 {
            evidence += String(format: L10n.t("设备刚启动 %.0f 分钟，系统建索引与启动项也会占用 CPU。"), uptime / 60)
        }

        return SystemInsight(
            id: "cpu.sustained-high",
            kind: .trend,
            severity: .attention,
            title: L10n.t("CPU 已经持续满载"),
            evidence: evidence,
            suggestion: "到下面的进程排行看看谁在占 CPU。如果是长期跑的任务，可以用「智能进程调度」把它降一档。"
        )
    }

    // MARK: - 内存

    private static func memoryInsights(_ input: InsightInput) -> [SystemInsight] {
        var out: [SystemInsight] = []
        guard let memory = input.memoryPercent else { return out }

        // 压缩内存占比高 = 系统已经在挤内存了。
        // 这个信号比「使用率高」更早、更具体：使用率 70% 但压缩占比很低
        // 说明还是缓存占着，不影响性能；压缩占比高说明真的不够用。
        if let detail = input.memoryDetail, detail.totalBytes > 0 {
            let compressed = SystemMetrics.percent(part: detail.compressedBytes, of: detail.totalBytes)
            let swap = detail.swapPercent

            if compressed >= 20 {
                out.append(SystemInsight(
                    id: "memory.compression-high",
                    kind: .warning,
                    severity: .attention,
                    title: L10n.t("系统在用压缩内存腾空间"),
                    evidence: "压缩内存占物理内存的 \(formatPercent(compressed))（\(SystemMetrics.formatMemoryBytes(detail.compressedBytes))），内存总使用率 \(formatPercent(memory))。",
                    suggestion: "压缩内存升高说明物理内存已经开始紧张。关掉几个不用的应用，或者检查有没有应用在持续变大。"
                ))
            }

            if swap >= 25 {
                out.append(SystemInsight(
                    id: "memory.swap-high",
                    kind: .warning,
                    severity: .critical,
                    title: L10n.t("交换分区使用率偏高"),
                    evidence: "swap 已用 \(formatPercent(swap))。走到 swap 说明物理内存不够，读写会明显变慢。",
                    suggestion: "这是性能下降最直接的原因。先关不用的应用；长期如此说明这台机器的内存对当前用法偏小。"
                ))
            }
        }

        // 持续上涨：可能是泄漏。
        if let rising = risingMemory(input) {
            out.append(rising)
        }

        return out
    }

    /// 内存持续上涨。
    ///
    /// 判据：最近 20 个采样里，后 10 个的平均比前 10 个高出 5 个百分点以上，
    /// 且全程**没有向下掉过超过 2 个百分点**。
    ///
    /// 为什么「没有向下掉」这一条不可省：正常的内存使用是锯齿形
    /// （应用分配、用完释放）。只看「涨了多少」会把正常的锯齿判成泄漏。
    ///
    /// 注意判据的方向：要查的是**回落**，不是「波动幅度」。
    /// 单调上涨的序列波动幅度本身就很大（从 40 涨到 70，幅度 30），
    /// 拿幅度当判据会把真正的泄漏排除掉 —— 这条一开始就写错了，
    /// 是「单调上涨」那条用例把它抓出来的。
    private static func risingMemory(_ input: InsightInput) -> SystemInsight? {
        let window = Array(input.history.suffix(20))
        guard window.count >= 16 else { return nil }

        let half = window.count / 2
        let firstHalf = window.prefix(half).map(\.memoryPercent)
        let secondHalf = window.suffix(half).map(\.memoryPercent)

        let firstAverage = firstHalf.reduce(0, +) / Double(firstHalf.count)
        let secondAverage = secondHalf.reduce(0, +) / Double(secondHalf.count)
        let growth = secondAverage - firstAverage

        guard growth >= 5 else { return nil }

        // 有没有向下掉过。逐点看「当前值比此前最高点低多少」，
        // 取最大回落量。锯齿会掉十个点以上，单调上涨几乎不掉。
        var runningPeak = window[0].memoryPercent
        var maxDrop = 0.0
        for sample in window {
            runningPeak = max(runningPeak, sample.memoryPercent)
            maxDrop = max(maxDrop, runningPeak - sample.memoryPercent)
        }
        guard maxDrop <= 2 else { return nil }

        let seconds = window.count
        return SystemInsight(
            id: "memory.rising",
            kind: .trend,
            severity: .attention,
            title: L10n.t("内存占用在持续上涨"),
            evidence: "最近 \(seconds) 次采样里，平均值从 \(formatPercent(firstAverage)) 涨到 \(formatPercent(secondAverage))，中间几乎没有回落。",
            suggestion: "持续上涨且不回落通常是内存泄漏的特征。看看进程排行里谁的内存在变大。"
        )
    }

    // MARK: - 温度

    private static func thermalInsights(_ input: InsightInput) -> [SystemInsight] {
        var out: [SystemInsight] = []
        guard let temp = input.cpuTempCelsius else { return out }

        if temp >= 95 {
            out.append(SystemInsight(
                id: "thermal.critical",
                kind: .warning,
                severity: .critical,
                title: L10n.t("CPU 温度过高"),
                evidence: "当前 \(String(format: "%.1f", temp))°C。长时间在这个温度上系统会主动降频。",
                suggestion: "确认散热口没被挡住。如果一直这么高，检查风扇是否正常转动。"
            ))
        } else if temp >= 85 {
            out.append(SystemInsight(
                id: "thermal.high",
                kind: .fact,
                severity: .notice,
                title: L10n.t("CPU 温度偏高"),
                evidence: "当前 \(String(format: "%.1f", temp))°C。属于重负载下的正常范围，但已经接近降频线。",
                suggestion: nil
            ))
        }

        // 温度趋势：近 10 条里后 5 条平均比前 5 条高 5°C 以上。
        // 单次读数高不代表在变热，持续升温才说明散热跟不上负载。
        let temps = Array(input.history.suffix(10)).compactMap(\.cpuTempCelsius)
        if temps.count >= 8 {
            let half = temps.count / 2
            let firstAverage = temps.prefix(half).reduce(0, +) / Double(half)
            let secondAverage = temps.suffix(temps.count - half).reduce(0, +) / Double(temps.count - half)
            if secondAverage - firstAverage >= 5 {
                out.append(SystemInsight(
                    id: "thermal.rising",
                    kind: .trend,
                    severity: .notice,
                    title: L10n.t("温度在持续上升"),
                    evidence: String(format: L10n.t("最近 %d 次采样里，平均温度从 %.1f°C 升到 %.1f°C。"),
                                     temps.count, firstAverage, secondAverage),
                    suggestion: "如果同时有高负载任务，升温是正常的；散热口被挡住或风扇异常时也会这样。"
                ))
            }
        }

        return out
    }

    // MARK: - 磁盘

    private static func diskInsights(_ input: InsightInput) -> [SystemInsight] {
        input.volumes.compactMap { volume -> SystemInsight? in
            guard let used = volume.usedFraction else { return nil }
            let percent = used * 100
            guard percent >= 90 else { return nil }

            let freeText = volume.availableBytes.map { SystemMetrics.formatBytes($0) } ?? "未知"
            return SystemInsight(
                id: "disk.\(volume.mountPath)",
                kind: .warning,
                severity: percent >= 95 ? .critical : .attention,
                title: L10n.f("「{0}」空间不足", volume.name),
                evidence: "已用 \(formatPercent(percent))，只剩 \(freeText)。",
                suggestion: "磁盘剩余空间低于 10% 时，系统的虚拟内存与缓存都会受影响。清一些不用的文件。"
            )
        }
    }

    // MARK: - 负载

    private static func loadInsights(_ input: InsightInput) -> [SystemInsight] {
        var out: [SystemInsight] = []
        guard let load = input.loadAverage, load > 0 else { return out }

        // 负载均值 / 核数 > 1 说明有任务在排队等 CPU。
        let ratio = load / Double(input.coreCount)
        guard ratio >= 1.0 else { return out }

        out.append(SystemInsight(
            id: "load.queued",
            kind: .trend,
            severity: ratio >= 2 ? .attention : .notice,
            title: ratio >= 2 ? "有大量任务在排队等 CPU" : "任务开始排队等 CPU",
            evidence: "1 分钟负载 \(String(format: "%.2f", load))，\(input.coreCount) 个核心，负载是核心数的 \(String(format: "%.1f", ratio)) 倍。",
            suggestion: ratio >= 2
                ? "负载超过核数两倍，用户操作会明显变卡。先找出占 CPU 的进程。"
                : nil
        ))

        return out
    }

    // MARK: - 网络

    /// 当前网络速率很高时给一条事实。
    ///
    /// 只有当前值、没有历史，所以不做「持续」判断，措辞也不用趋势。
    /// 阈值取 10 MB/s 下载或 5 MB/s 上传：低于这个量的传输
    /// （同步、消息）不值得单独占一行。
    private static func networkInsights(_ input: InsightInput) -> [SystemInsight] {
        guard let network = input.network else { return [] }
        let download = network.downloadBytesPerSecond
        let upload = network.uploadBytesPerSecond
        let tenMB = 10.0 * 1024 * 1024
        let fiveMB = 5.0 * 1024 * 1024
        guard download >= tenMB || upload >= fiveMB else { return [] }

        return [SystemInsight(
            id: "network.high-throughput",
            kind: .fact,
            severity: .notice,
            title: L10n.t("网络正在高速传输"),
            evidence: "当前下载 \(SystemMetrics.formatRate(download))，上传 \(SystemMetrics.formatRate(upload))。",
            suggestion: "不是你在下载或上传的话，检查一下后台同步与备份任务。"
        )]
    }

    // MARK: - 格式化

    /// 百分比统一保留一位小数。
    ///
    /// 不四舍五入成整数：87.6% 和 88% 在阈值判断上不一样，
    /// 用户拿整数去核对会以为界面算错了。
    private static func formatPercent(_ value: Double) -> String {
        String(format: "%.1f%%", value)
    }
}
