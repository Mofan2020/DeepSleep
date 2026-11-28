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
        // 助手不可用时这两项是 nil —— 记 0，规则里「超过阈值」自然不成立。
        let sample = SystemMetricsCollector.shared.sample
        let cpuPercent = sample.overallCPUPercent ?? 0
        let memoryPercent = sample.memory?.usedPercent ?? 0
        let loadAverage = sample.loadAverage.first ?? 0
        let coreCount = ProcessInfo.processInfo.activeProcessorCount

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
            cpuPercent: cpuPercent,
            memoryPercent: memoryPercent,
            loadAverage: loadAverage,
            cpuCoreCount: coreCount,
            foregroundBundleID: foregroundBundleID,
            foregroundPID: foregroundPID,
            topCPUProcess: topCPU,
            topMemoryProcess: topMemory,
            baselines: baselines
        )

        // 4) 裁决。
        let decisions = SchedulingEngine.decide(input)
        lastDecisions = decisions

        // 5) 清理已经退出的进程的基准。
        let alivePIDs = Set(snapshot.map(\.pid))
        baselines = baselines.filter { alivePIDs.contains($0.key) }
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
                // 记录基准：第一次改动的进程，基准就是它改动前的 nice。
                for decision in decisions {
                    if baselines[decision.pid] == nil {
                        baselines[decision.pid] = decision.currentNice
                    }
                }
                let applied = decisions.filter { response.payload["applied:\($0.pid)"] != nil }.count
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
