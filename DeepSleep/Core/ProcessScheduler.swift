//
//  ProcessScheduler.swift
//  Deep Sleep
//
//  智能进程调度的运行时：定时评估、算目标值、让助手执行。
//
//  职责划分（与 `Shared/ProcessScheduling.swift` 的分工）：
//    - Shared 里的 `SchedulingEngine` 是**纯裁决**，给定输入给出输出；
//    - 这里负责**取输入**（抓快照、读系统指标、问助手拿 CPU/内存榜）
//      与**执行**（把目标值交给助手改 nice）。
//
//  执行为什么要走助手：
//    POSIX `setpriority` 改**别的进程**的 nice 需要 root。
//    助手那边会用自己的进程快照**再算一遍**保护名单 —���
//    应用只给「pid → 目标值」，任何越权都在助手侧被挡住。
//
//  基准值（baseline）的维护：
//    降权是逐轮发生的（CPU 一直高，每轮降一档）。「降权幅度上限」
//    要有基准才算得出来 —— 基准 = 该进程**第一次被调度改动前**的 nice。
//    这里用 `baselines` 存，进程退出后清掉（pid 会被复用，
//    留着旧基准会让新进程凭空多出额度）。
//

import Foundation
import AppKit

/// 智能进程调度的运行时。
@MainActor
final class ProcessScheduler: ObservableObject {

    static let shared = ProcessScheduler()

    /// 是否启用自动调度。
    @Published private(set) var isEnabled: Bool = false
    /// 评估间隔（秒）。
    @Published private(set) var intervalSeconds: Int = 60
    /// 上一轮的决定。
    @Published private(set) var lastDecisions: [SchedulingDecision] = []
    /// 上一轮执行的结果摘要。
    @Published private(set) var lastRunSummary: String = ""
    /// 上一轮跑完的时刻。
    @Published private(set) var lastRunAt: Date?
    /// 当前被调度改动过的进程（pid → 基准 nice 值）。
    private var baselines: [pid_t: Int] = [:]
    /// 其中哪些是被**自动层**（安全规则 / 智能调度）改过的。
    ///
    /// 空闲恢复只碰这些进程：用户规则改过的是用户的明确意图，
    /// 不能由自动调度顺手改回去。用户手动点「恢复」仍然恢复全部。
    private var automaticallyAdjustedPIDs: Set<pid_t> = []
    /// 最近的整机负载观测（旧的在前、最近的在后）。
    ///
    /// 引擎按「连续 N 轮」判定触发与恢复，所以这里不只存当前一轮。
    /// 只保留最近几条：引擎最多看 3 条，留 9 条是为了容纳手动「立即评估」
    /// 与定时轮混在一起的节奏。
    private var loadHistory: [LoadObservation] = []
    /// 上一次记录观测的时刻。间隔太久（睡眠唤醒、调度关了又开）时清空 ——
    /// 中间隔了几小时的「连续」不是连续，拿旧样本凑数会凭空触发降权。
    private var lastObservationAt: Date?
    /// 负载观测保留条数。
    private static let loadHistoryLimit = 9
    /// 定时器。
    private var timer: Timer?
    /// 上一轮看到过的 pid。用来发现「进程退出了」，清掉它的基准。
    private var knownPIDs: Set<pid_t> = []

    private init() {}

    // MARK: - 启停

    /// 启动。`rules` 与 `safetyRules` 来自存储，每次评估时重新读，
    /// 这样用户在界面上改了规则，下一轮就生效。
    func start() {
        guard !isEnabled else { return }
        isEnabled = true
        scheduleTimer()
        Task { await runOnce() }
    }

    /// 停止。**不恢复**已经改过的 nice —— 恢复需要一个「原值」列表，
    /// 而基准值记的是「第一次改动前」的值，正好可以拿来恢复。
    /// 这里刻意**不自动恢复**：用户停掉调度，多半是希望保持现状，
    /// 而不是突然把一堆进程拉回 0。
    func stop() {
        isEnabled = false
        timer?.invalidate()
        timer = nil
        // 停掉之后到再打开之间没有「连续采样」，旧记录不能拿来说事。
        loadHistory.removeAll()
        lastObservationAt = nil
    }

    /// 改评估间隔。
    func setInterval(_ seconds: Int) {
        let clamped = max(15, min(3600, seconds))
        guard clamped != intervalSeconds else { return }
        intervalSeconds = clamped
        if isEnabled {
            timer?.invalidate()
            timer = nil
            scheduleTimer()
        }
    }

    private func scheduleTimer() {
        let timer = Timer(timeInterval: TimeInterval(intervalSeconds), repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.runOnce() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    // MARK: - 评估一轮

    /// 跑一轮评估。
    ///
    /// 顺序：取状态 → 裁决 → 执行 → 记基准。
    /// 任何一步失败都记进摘要，不抛 —— 定时任务里抛异常会让整个循环停掉。
    func runOnce() async {
        let store = SchedulingStore.shared
        guard store.isEnabled else {
            loadHistory.removeAll()
            lastObservationAt = nil
            lastDecisions = []
            lastRunSummary = "调度未启用"
            return
        }

        // 1) 抓进程快照。放后台 —— 这一步要 4~5 秒。
        let snapshot = await Task.detached(priority: .utility) {
            ProcessInventory.snapshot()
        }.value

        // 2) 问助手要 CPU / 内存榜。助手不可用时这两项为空，
        //    智能层与安全层的「最占 X 的进程」就无从谈起 ——
        //    此时只有用户规则还能生效（它不依赖整机指标）。
        let stats = try? await ProcessStatsProvider.shared.fetchStats()

        // 3) 组装输入。
        //
        // 整机指标从轻量采集器读（每秒一次，不依赖助手）。
        // 读不到就是 nil，不填 0 —— 0 在持续判据里等于「机器很闲」，
        // 会把「看不见」伪装成「没负载」。
        let sample = SystemMetricsCollector.shared.sample
        let observation = LoadObservation(
            cpuPercent: sample.overallCPUPercent,
            memoryPercent: sample.memory?.usedPercent,
            loadAverage: sample.loadAverage.first,
            cpuCoreCount: ProcessInfo.processInfo.activeProcessorCount
        )
        appendObservation(observation)

        let byPID = Dictionary(snapshot.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        // 榜上的进程要跟快照对上 —— 助手给的记录只有 pid / 名字 / RSS / CPU%，
        // 没有可执行路径和 bundle id。规则要按路径或 bundle id 匹配的话，
        // 必须拿快照里那条。
        func resolve(_ record: ProcessStats.Record) -> RunningProcess? {
            byPID[record.pid]
        }
        let topCPU = stats?.records.max { $0.cpuPercent < $1.cpuPercent }.flatMap(resolve)
        let topMemory = stats?.records.max { $0.rssBytes < $1.rssBytes }.flatMap(resolve)

        // 前台应用。
        let frontmost = NSWorkspace.shared.frontmostApplication
        let foregroundBundleID = frontmost?.bundleIdentifier
        let foregroundPID = frontmost?.processIdentifier

        let input = SchedulingInput(
            processes: snapshot,
            userRules: store.userRules,
            safetyRules: store.safetyRules,
            loadHistory: loadHistory,
            foregroundBundleID: foregroundBundleID,
            foregroundPID: foregroundPID,
            topCPUProcess: topCPU,
            topMemoryProcess: topMemory,
            baselines: baselines,
            automaticallyAdjustedPIDs: automaticallyAdjustedPIDs
        )

        // 4) 裁决。
        let decisions = SchedulingEngine.decide(input)
        lastDecisions = decisions

        // 5) 清理已经退出的进程的基准。
        let alivePIDs = Set(snapshot.map(\.pid))
        baselines = baselines.filter { alivePIDs.contains($0.key) }
        automaticallyAdjustedPIDs.formIntersection(alivePIDs)
        knownPIDs = alivePIDs

        guard !decisions.isEmpty else {
            lastRunAt = Date()
            lastRunSummary = "本轮没有需要调整的进程"
            return
        }

        // 6) 执行。走助手的批量命令 —— 一次往返，不要一条条发。
        let assignments = decisions.map { "\($0.pid)=\($0.targetNice)" }.joined(separator: ",")
        do {
            let response = try await HelperClient.shared.send(.init(
                command: .setProcessNiceBatch,
                arguments: ["assignments": assignments]
            ))
            if response.success {
                // 只给**真正改成功**的进程记基准：助手拒绝或进程已退出的
                // 那一批没被动过，给它们记基准会让「降权幅度上限」按一个
                // 并不存在的改动算额度。
                let appliedPIDs = Set(decisions.compactMap { decision -> pid_t? in
                    response.payload["applied:\(decision.pid)"] != nil ? decision.pid : nil
                })
                for decision in decisions where appliedPIDs.contains(decision.pid) {
                    switch decision.source {
                    case .restore:
                        // 已经回到基准值，这一条不用再记着。
                        baselines.removeValue(forKey: decision.pid)
                        automaticallyAdjustedPIDs.remove(decision.pid)
                    case .userRule, .safetyRule, .smartRule:
                        // 基准 = 第一次改动**之前**的 nice，之后一直留着。
                        if baselines[decision.pid] == nil {
                            baselines[decision.pid] = decision.currentNice
                        }
                        if decision.source.isAutomatic {
                            automaticallyAdjustedPIDs.insert(decision.pid)
                        }
                    }
                }
                let applied = appliedPIDs.count
                let skipped = decisions.count - applied
                lastRunSummary = skipped == 0
                    ? "已调整 \(applied) 个进程"
                    : "已调整 \(applied) 个进程，\(skipped) 个被拒绝或已退出"
                SleepController.shared.appendLog("智能调度：\(lastRunSummary)")
            } else {
                lastRunSummary = "助手拒绝：\(response.message)"
                SleepController.shared.appendLog("智能调度失败：\(response.message)", isError: true)
            }
        } catch {
            lastRunSummary = "助手不可用：\(error.localizedDescription)"
            SleepController.shared.appendLog("智能调度失败：\(error.localizedDescription)", isError: true)
        }

        lastRunAt = Date()
    }

    /// 把这一轮观测追加进历史。
    ///
    /// 间隔太久（睡眠唤醒、调度关了又开、用户把间隔调大）时先清空 ——
    /// 中间隔了几小时的「连续」不是连续，拿旧样本凑数会凭空触发降权。
    private func appendObservation(_ observation: LoadObservation) {
        let now = Date()
        let staleAfter = max(300, Double(intervalSeconds) * 3)
        if let last = lastObservationAt, now.timeIntervalSince(last) > staleAfter {
            loadHistory.removeAll()
        }
        lastObservationAt = now
        loadHistory.append(observation)
        if loadHistory.count > Self.loadHistoryLimit {
            loadHistory.removeFirst(loadHistory.count - Self.loadHistoryLimit)
        }
    }

    /// 把被调度改动过的进程恢复成基准值。
    ///
    /// 用户手动点「恢复」时用。走助手批量改回，逐个回读校验。
    func restoreBaselines() async {
        guard !baselines.isEmpty else {
            lastRunSummary = "没有被调度改动过的进程"
            return
        }
        let assignments = baselines.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        do {
            let response = try await HelperClient.shared.send(.init(
                command: .setProcessNiceBatch,
                arguments: ["assignments": assignments]
            ))
            if response.success {
                let count = baselines.count
                baselines.removeAll()
                automaticallyAdjustedPIDs.removeAll()
                lastRunSummary = "已恢复 \(count) 个进程的优先级"
                SleepController.shared.appendLog("智能调度：已恢复 \(count) 个进程的优先级")
            } else {
                lastRunSummary = "恢复失败：\(response.message)"
            }
        } catch {
            lastRunSummary = "恢复失败：\(error.localizedDescription)"
        }
    }

    /// 当前被调度改动过的进程数量。
    var adjustedProcessCount: Int { baselines.count }
}
