//
//  ProcessScheduling.swift
//  Shared
//
//  智能进程调度：三层规则与裁决。**应用与特权助手编译同一份。**
//
//  三层优先级（从高到低，与产品定义一致）：
//
//    1. 用户规则      —— 用户自己写的「某进程应该是什么优先级」。最高优先级。
//    2. 内置安全规则  —— 内置的保底规则。**参数可调**（阈值、开关、降幅上限、
//                        单次改动上限、前台保护）。中优先级。
//    3. 智能调度规则  —— 完全自动推导的规则，不带任何用户配置。
//                        在前两层都没说话时兜底，最低优先级。
//
//  同一个进程被多层命中时，**优先级高的那层说了算**。用户规则命中即「认领」
//  这个进程 —— 哪怕目标值和当前值一样、这一轮不需要动作，低层也不能再对它下手。
//
//  关于「用户规则压过安全规则」：安全规则在这一层管的是「机器别被拖死」
//  这类偏好，不是「谁不能碰」。真正不能碰的进程（系统关键路径、受保护名单）
//  由 `ProcessGuard.niceRefusalReason` 判定，那是**硬边界**，不在三层之内，
//  任何层都改不了它。用户明确写的规则压过自动推导的建议 —— 这是分层存在的
//  意义，否则「可调」这件事会变得没有意义。
//
//  自动层（安全 + 智能）的触发与恢复都按**连续采样**判定：
//
//    - 连续 `sustainedSamplesRequired` 轮越线才降权。单次尖峰（一轮 95%、
//      下一轮 30%）不足以说明机器在被争抢，按尖峰降权会让 nice 来回跳；
//    - 连续 `releaseSamplesRequired` 轮 CPU 与负载均值条件都不成立，才把
//      **自动层改过**的进程恢复到基准值。用户规则改过的进程不在自动恢复范围内；
//    - 恢复只看 CPU 与负载均值：nice 影响的是 CPU 调度，内存占用高不是扣着
//      不恢复的理由（否则内存长期偏高的机器上，被降权的进程永远回不到基准）。
//      内存条件本身仍然由安全 / 智能层按连续采样触发，两者互不干扰。
//
//  单轮改动数量上限由安全规则 `limitProcessesPerRound` 给出，**安全层、智能层
//  与空闲恢复共用这一份预算**（用户规则不占）：一次调度最多动这么多进程。
//
//  裁决结果：一个 `pid -> 目标 nice 值` 的映射。
//  **不含执行动作** —— 执行要 root，由助手做，且助手会用自己的快照再算一遍。
//

import Foundation

// MARK: - 用户规则

/// 一条用户规则。匹配到进程后，给它一个目标 nice 值。
public struct SchedulingRule: Codable, Equatable, Sendable, Identifiable {

    /// 匹配方式。
    public enum Match: String, Codable, Equatable, Sendable, CaseIterable {
        /// 按进程名匹配（p_comm，最多 16 字节）。
        case processName
        /// 按可执行文件路径匹配。
        case executablePath
        /// 按 bundle id 匹配（.app 应用）。
        case bundleIdentifier

        public var displayName: String {
            switch self {
            case .processName:      return L10n.t("进程名")
            case .executablePath:   return L10n.t("可执行文件路径")
            case .bundleIdentifier: return "Bundle ID"
            }
        }
    }

    public var id: UUID
    public var name: String
    public var isEnabled: Bool
    /// 匹配方式。
    public var match: Match
    /// 匹配值。路径匹配时是「包含」而不是「完全相等」——
    /// 用户写 `/usr/local/bin/` 想表达的是「这一类」。
    public var pattern: String
    /// 目标 nice 值。
    public var targetNice: Int
    /// 是否**只让出 CPU**（只增 nice），不抢占。
    ///
    /// 默认 true：用户写「目标 nice = 10」，说的是「让它多让点 CPU」。
    /// 所以只有当它现在比目标更抢 CPU（当前 nice 更小）时才下调，
    /// 不会把一个已经让出 CPU 的进程抢回来。
    ///
    /// 关掉这一项则**严格设为目标值**，两个方向都动 ——
    /// 用户明确要「把这个进程拉回 0」时用得上。
    public var lowersOnly: Bool

    public init(id: UUID = UUID(),
                name: String,
                isEnabled: Bool = true,
                match: Match = .processName,
                pattern: String,
                targetNice: Int,
                lowersOnly: Bool = true) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.match = match
        self.pattern = pattern
        self.targetNice = NiceLevel.clamp(targetNice)
        self.lowersOnly = lowersOnly
    }

    /// 这条规则是否匹配某个进程。
    public func matches(_ process: RunningProcess) -> Bool {
        let needle = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return false }

        switch match {
        case .processName:
            return process.name.localizedCaseInsensitiveContains(needle)
        case .executablePath:
            return process.executablePath.localizedCaseInsensitiveContains(needle)
        case .bundleIdentifier:
            guard let bundleID = process.bundleIdentifier, !bundleID.isEmpty else { return false }
            return bundleID.localizedCaseInsensitiveContains(needle)
        }
    }

    /// 匹配的具体性排名。越大越具体。
    var specificity: Int {
        switch match {
        case .bundleIdentifier: return 3
        case .executablePath:   return 2
        case .processName:      return 1
        }
    }
}

// MARK: - 内置安全规则

/// 内置安全规则里的一条。
///
/// 每条都能单独开关，阈值能调。**调的是「什么时候动、动多少」，不是
/// 「能不能动」** —— 不能动的东西由 `ProcessGuard` 写死。
public struct SafetyRule: Codable, Equatable, Sendable, Identifiable {

    /// 规则种类。
    public enum Kind: String, Codable, Equatable, Sendable, CaseIterable {
        /// CPU 占用超过阈值时，降低最占 CPU 的进程的优先级。
        case lowerTopCPUConsumer
        /// 内存占用超过阈值时，降低最占内存的进程的优先级。
        case lowerTopMemoryConsumer
        /// 系统负载均值超过 CPU 核数时，降低最占 CPU 的进程的优先级。
        case lowerOnHighLoadAverage
        /// 保护前台应用：自动调度不碰用户正在用的那个 app。
        case protectForegroundApp
        /// 降权幅度上限：自动降权最多把进程从**基准值**往下推这么多档。
        ///
        /// 基准值 = 该进程第一次被调度改动时的 nice 值（由调用方记着传进来）。
        /// 没有基准的进程用当前值当基准。
        ///
        /// 为什么要「相对基准」而不是「相对当前」：降权是**逐轮**发生的
        /// （CPU 一直高，每轮降一档）。如果只比当前值，限制永远不触发 ——
        /// 每轮只降一档，怎么都比「当前值」深不到哪去。真正要防的是
        /// 「同一个进程被反复降、最后降到 19 几乎拿不到 CPU」。
        case limitLoweringDepth
        /// 单次改动上限：一次调度最多改几个进程。
        ///
        /// 安全层、智能层与空闲恢复共用这份预算，不是各拿一份。
        case limitProcessesPerRound

        public var displayName: String {
            switch self {
            case .lowerTopCPUConsumer:    return L10n.t("CPU 满载时降低最占 CPU 的进程")
            case .lowerTopMemoryConsumer:  return L10n.t("内存吃紧时降低最占内存的进程")
            case .lowerOnHighLoadAverage:  return L10n.t("系统负载过高时降低最占 CPU 的进程")
            case .protectForegroundApp:    return L10n.t("保护前台应用")
            case .limitLoweringDepth:      return L10n.t("自动降权单次最大降权幅度")
            case .limitProcessesPerRound:  return L10n.t("限制单次改动的进程数量")
            }
        }

        public var explanation: String {
            switch self {
            case .lowerTopCPUConsumer:
                return L10n.f("整机 CPU 连续 {0} 轮超过阈值后，把当前最占 CPU 的用户进程降一档优先级。",
                              SchedulingEngine.sustainedSamplesRequired)
            case .lowerTopMemoryConsumer:
                return L10n.f("整机内存连续 {0} 轮超过阈值后，把当前最占内存的用户进程降一档优先级。",
                              SchedulingEngine.sustainedSamplesRequired)
            case .lowerOnHighLoadAverage:
                return L10n.f("系统负载均值连续 {0} 轮超过 CPU 核数后，把最占 CPU 的用户进程降一档。",
                              SchedulingEngine.sustainedSamplesRequired)
            case .protectForegroundApp:
                return L10n.t("自动调度不改动用户正在使用的前台应用。手动调整不受此限制。")
            case .limitLoweringDepth:
                return L10n.t("每次自动降权最多把进程的 nice 值往下调这么多档，从基准值算起。调到上限后不再继续，防止进程被越降越低。")
            case .limitProcessesPerRound:
                return L10n.t("一次调度最多改动这么多个进程，避免同时动一大片。")
            }
        }

        /// 这条规则是否带一个可调阈值。
        public var hasThreshold: Bool {
            switch self {
            case .lowerTopCPUConsumer, .lowerTopMemoryConsumer,
                 .lowerOnHighLoadAverage, .limitLoweringDepth, .limitProcessesPerRound:
                return true
            case .protectForegroundApp:
                return false
            }
        }
    }

    public var id: UUID
    public var kind: Kind
    public var isEnabled: Bool
    /// 可调阈值。含义随 `kind` 变化（见 `thresholdMeaning`）。
    public var threshold: Double

    public init(id: UUID = UUID(),
                kind: Kind,
                isEnabled: Bool,
                threshold: Double) {
        self.id = id
        self.kind = kind
        self.isEnabled = isEnabled
        self.threshold = threshold
    }

    /// 阈值的单位说明。界面上要显示「85 %」还是「10 档」。
    public var thresholdMeaning: String {
        switch kind {
        case .lowerTopCPUConsumer:    return L10n.t("CPU 占用（%）")
        case .lowerTopMemoryConsumer:  return L10n.t("内存占用（%）")
        case .lowerOnHighLoadAverage:  return L10n.t("负载倍数（相对 CPU 核数）")
        case .protectForegroundApp:    return ""
        case .limitLoweringDepth:      return L10n.t("降权幅度（档）")
        case .limitProcessesPerRound:  return L10n.t("进程数量（个）")
        }
    }
}

// MARK: - 智能调度规则

/// 智能调度规则：完全自动推导，不带用户配置。
///
/// 它与安全规则的区别在于**触发依据**：安全规则看的是「整机指标越线了没有」
/// （CPU%、内存%、负载），阈值由用户定；智能规则看的是「**这个进程自己**
/// 的行为有没有异常」（持续独占 CPU、内存占用只涨不落），
/// 不需要用户给任何阈值就能工作。
///
/// 两者的触发都要求「连续多轮成立」，单次尖峰不动作。
public enum SmartSchedulingPolicy: String, Codable, Equatable, Sendable, CaseIterable {

    /// 某个进程持续独占 CPU：把它降一档。
    case sustainedCPUHog
    /// 某个进程的内存占用持续增长：把它降一档。
    case growingMemoryConsumer
    /// 系统恢复空闲：把此前由智能调度降权过的进程恢复原优先级。
    case restoreWhenIdle

    public var displayName: String {
        switch self {
        case .sustainedCPUHog:        return L10n.t("持续占用 CPU 的进程自动降权")
        case .growingMemoryConsumer:  return L10n.t("内存占用只涨不落的进程自动降权")
        case .restoreWhenIdle:        return L10n.t("系统空闲后自动恢复优先级")
        }
    }

    public var explanation: String {
        switch self {
        case .sustainedCPUHog:
            return L10n.t("某个用户进程连续多轮排在 CPU 占用首位时，把它降一档优先级。")
        case .growingMemoryConsumer:
            return L10n.t("某个用户进程的内存占用连续多轮上涨时，把它降一档优先级。")
        case .restoreWhenIdle:
            return L10n.f("整机 CPU 与负载均值连续 {0} 轮回落后，把此前被自动降权的进程恢复到基准值。",
                          SchedulingEngine.releaseSamplesRequired)
        }
    }
}

// MARK: - 负载观测

/// 一轮整机负载观测。调用方每轮评估追加一条，形成「连续 N 轮」的判据。
///
/// 字段是 Optional：指标读不到时**不能填 0** —— 0 在判据里等于「机器很闲」，
/// 会把「看不见」伪装成「没有负载」。`nil` 在触发判据里算「不成立」，
/// 在恢复判据里算「不能满足」，两个方向都保守。
public struct LoadObservation: Sendable, Equatable {

    /// 整机 CPU 占用（0–100）。读不到为 nil。
    public var cpuPercent: Double?
    /// 整机内存占用（0–100）。读不到为 nil。
    public var memoryPercent: Double?
    /// 系统负载均值（1 分钟）。读不到为 nil。
    public var loadAverage: Double?
    /// 这台机器的 CPU 核数。
    public var cpuCoreCount: Int

    public init(cpuPercent: Double? = nil,
                memoryPercent: Double? = nil,
                loadAverage: Double? = nil,
                cpuCoreCount: Int = 1) {
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.loadAverage = loadAverage
        self.cpuCoreCount = cpuCoreCount
    }
}

// MARK: - 裁决输入

/// 一次调度裁决需要的全部输入。
///
/// 抽成结构体是为了让引擎能离线跑：给定同样的输入必须给出同样的输出。
/// `scripts/test-process-scheduling.swift` 直接编译这个文件跑断言。
public struct SchedulingInput: Sendable {

    /// 当前进程快照。
    public var processes: [RunningProcess]
    /// 用户规则。
    public var userRules: [SchedulingRule]
    /// 内置安全规则。
    public var safetyRules: [SafetyRule]
    /// 最近的整机负载观测，**旧的在前、最近的在后**。调用方每轮评估追加一条。
    ///
    /// 自动层的触发与恢复都要求「连续 N 轮」：只有一条记录时不触发、也不恢复。
    /// 引擎最多看 `max(sustainedSamplesRequired, releaseSamplesRequired)` 条，
    /// 调用方只需要保留最近这么多条。
    public var loadHistory: [LoadObservation]
    /// 前台应用的 bundle id（可空）。
    public var foregroundBundleID: String?
    /// 前台应用的 pid（可空）。
    public var foregroundPID: pid_t?
    /// 当前最占 CPU 的用户进程（可空）。
    public var topCPUProcess: RunningProcess?
    /// 当前最占内存的用户进程（可空）。
    public var topMemoryProcess: RunningProcess?
    /// 每个进程被调度改动**之前**的 nice 值（基准值）。
    ///
    /// 由调用方维护：第一次改动某个进程时记下它当时的 nice，之后一直留着。
    /// 「降权幅度上限」要靠它才能算 —— 否则每轮只降一档，限制永远不触发，
    /// 而真正要防的是「同一个进程被反复降、最后降到 19」。
    public var baselines: [pid_t: Int]
    /// 其中哪些进程是被**自动层**（安全规则 / 智能调度）改过的。
    ///
    /// 空闲恢复只碰这里面的进程：用户规则改过的进程是用户的明确意图，
    /// 不能由自动调度顺手改回去。手动「恢复被调整的进程」仍可恢复全部。
    public var automaticallyAdjustedPIDs: Set<pid_t>

    public init(processes: [RunningProcess],
                userRules: [SchedulingRule] = [],
                safetyRules: [SafetyRule] = [],
                loadHistory: [LoadObservation] = [],
                foregroundBundleID: String? = nil,
                foregroundPID: pid_t? = nil,
                topCPUProcess: RunningProcess? = nil,
                topMemoryProcess: RunningProcess? = nil,
                baselines: [pid_t: Int] = [:],
                automaticallyAdjustedPIDs: Set<pid_t> = []) {
        self.processes = processes
        self.userRules = userRules
        self.safetyRules = safetyRules
        self.loadHistory = loadHistory
        self.foregroundBundleID = foregroundBundleID
        self.foregroundPID = foregroundPID
        self.topCPUProcess = topCPUProcess
        self.topMemoryProcess = topMemoryProcess
        self.baselines = baselines
        self.automaticallyAdjustedPIDs = automaticallyAdjustedPIDs
    }

    /// 最近一轮观测。
    public var currentLoad: LoadObservation? { loadHistory.last }
}

// MARK: - 裁决结果

/// 一次调度的裁决结果。
public struct SchedulingDecision: Equatable, Sendable, Identifiable {

    /// 目标进程。
    public let pid: pid_t
    /// 进程名（给日志与界面用）。
    public let processName: String
    /// 目标 nice 值。
    public let targetNice: Int
    /// 当前 nice 值（裁决时读到的）。
    public let currentNice: Int
    /// 这个决定来自哪一层。
    public let source: Source
    /// 决定的理由（给界面用，说明白为什么动它）。
    public let reason: String

    public var id: pid_t { pid }

    public enum Source: String, Equatable, Sendable {
        /// 用户规则。
        case userRule
        /// 内置安全规则。
        case safetyRule
        /// 智能调度规则。
        case smartRule
        /// 空闲恢复：把此前由自动层降权的进程恢复到基准值。
        case restore

        public var displayName: String {
            switch self {
            case .userRule:   return L10n.t("用户规则")
            case .safetyRule: return L10n.t("安全规则")
            case .smartRule:  return L10n.t("智能调度")
            case .restore:    return L10n.t("空闲恢复")
            }
        }

        /// 是不是自动层（会被空闲恢复接管）。用户规则不算。
        public var isAutomatic: Bool {
            switch self {
            case .userRule:             return false
            case .safetyRule, .smartRule: return true
            case .restore:              return false
            }
        }
    }

    /// 这次裁决是否真的会改变现状。
    public var isEffective: Bool { currentNice != targetNice }
}

// MARK: - 引擎

/// 调度裁决引擎。纯逻辑，不碰系统状态，只吃「快照 + 规则 + 状态」。
public enum SchedulingEngine {

    // MARK: 持续采样参数

    /// 触发一次自动降权需要的连续采样数（含最近一次）。
    ///
    /// 这是 ProBalance 式行为的关键：机器短暂冲高一下不代表在被争抢，
    /// 按单次尖峰反复降权只会让进程的 nice 来回跳。
    public static let sustainedSamplesRequired = 3

    /// 恢复优先级需要的连续空闲采样数。
    public static let releaseSamplesRequired = 3

    /// 智能层（无配置）使用的整机触发线。
    public static let smartCPUThreshold: Double = 80
    public static let smartMemoryThreshold: Double = 85

    /// 裁决入口。
    ///
    /// - Returns: 按 pid 升序排好的裁决结果。
    public static func decide(_ input: SchedulingInput) -> [SchedulingDecision] {

        // 只看用户自己的进程。别人的进程改了也没用，还可能越权。
        let candidates = input.processes.filter { $0.uid == getuid() }

        // ── 硬边界：安全名单 ──
        //
        // 被保护的一律不碰。这不是「优先级定多少」的偏好，是硬边界，
        // 三层规则都改不了它。
        let allowed = candidates.filter { ProcessGuard.niceRefusalReason(for: $0) == nil }

        var decisions: [pid_t: SchedulingDecision] = [:]
        // 被某一层「认领」的进程。认领之后低层不再看它 ——
        // 认领的条件是**命中规则**，不是「这一轮需要动作」。
        var claimed: Set<pid_t> = []
        // 自动层共用的单轮预算（用户规则不占）。
        var budget = roundBudget(input)

        // ── 第 1 层：用户规则 ──
        //
        // 多个用户规则同时命中同一个进程时，取「最具体」的那条：
        // bundle id > 路径 > 进程名。理由是用户写 bundle id 显然是针对某一个
        // 应用，而写进程名 `chrome` 可能命中一大片。
        for process in allowed {
            guard let rule = bestUserRule(for: process, among: input.userRules) else { continue }
            // 命中即认领：哪怕目标值和当前值一样、这一轮不需要动作。
            // 不认领的话，「用户说 nice 5 就够」会被安全规则继续推到 8，
            // 分层的意义就没了。
            claimed.insert(process.pid)
            let current = process.nice ?? NiceLevel.defaultValue
            // 只让出 CPU（nice 变大）时，目标不能比当前更小 ——
            // 否则「降权」这个动作会把进程反过来抬高优先级。
            let target = rule.lowersOnly ? max(current, rule.targetNice) : rule.targetNice
            guard target != current else { continue }
            decisions[process.pid] = SchedulingDecision(
                pid: process.pid,
                processName: process.name,
                targetNice: target,
                currentNice: current,
                source: .userRule,
                reason: "用户规则「\(rule.name)」命中：\(rule.match.displayName) 含「\(rule.pattern)」"
            )
        }

        // ── 第 2 层：内置安全规则 ──
        //
        // 只对**用户规则没认领**的进程生效。
        for target in safetyTargets(input: input, allowed: allowed,
                                    claimed: claimed, budget: &budget) {
            guard decisions[target.pid] == nil,
                  let process = allowed.first(where: { $0.pid == target.pid }) else { continue }
            claimed.insert(target.pid)
            decisions[target.pid] = SchedulingDecision(
                pid: target.pid,
                processName: process.name,
                targetNice: target.nice,
                currentNice: process.nice ?? NiceLevel.defaultValue,
                source: .safetyRule,
                reason: target.reason
            )
        }

        // ── 第 3 层：智能调度规则 ──
        //
        // 只对前两层都没认领的进程生效，同样共用单轮预算。
        for target in smartTargets(input: input, allowed: allowed,
                                   claimed: claimed, budget: &budget) {
            guard decisions[target.pid] == nil,
                  let process = allowed.first(where: { $0.pid == target.pid }) else { continue }
            claimed.insert(target.pid)
            decisions[target.pid] = SchedulingDecision(
                pid: target.pid,
                processName: process.name,
                targetNice: target.nice,
                currentNice: process.nice ?? NiceLevel.defaultValue,
                source: .smartRule,
                reason: target.reason
            )
        }

        // ── 空闲恢复 ──
        //
        // 只恢复「被自动层改过」的进程，且只在前三层都没认领时。
        // 恢复不受前台保护限制：它把优先级**还给**基准值，不是降权。
        if !input.automaticallyAdjustedPIDs.isEmpty, isIdle(input) {
            // 内存条件还在成立时，不恢复「当前内存榜首」那个进程：它这一轮可能
            // 只是因为已经降到幅度上限才没被再次降权，恢复它下一轮又会被降，
            // 变成「降满 → 恢复 → 再降」的锯齿。别的进程照常恢复。
            let memoryTargetPID = memoryPressureHolds(input) ? input.topMemoryProcess?.pid : nil
            for pid in input.automaticallyAdjustedPIDs.sorted() {
                guard budget > 0 else { break }
                guard !claimed.contains(pid) else { continue }
                guard pid != memoryTargetPID else { continue }
                guard let baseline = input.baselines[pid] else { continue }
                guard let process = allowed.first(where: { $0.pid == pid }) else { continue }
                let current = process.nice ?? NiceLevel.defaultValue
                let target = NiceLevel.clamp(baseline)
                guard target != current else { continue }
                claimed.insert(pid)
                budget -= 1
                decisions[pid] = SchedulingDecision(
                    pid: pid,
                    processName: process.name,
                    targetNice: target,
                    currentNice: current,
                    source: .restore,
                    reason: L10n.f("连续 {0} 轮没有触发条件，恢复到基准 nice {1}",
                                   releaseSamplesRequired, NiceLevel.format(target))
                )
            }
        }

        return decisions.values.sorted { $0.pid < $1.pid }
    }

    // MARK: - 用户规则

    /// 在用户规则里挑最匹配的那条。
    ///
    /// 具体性排序：bundle id > 可执行文件路径 > 进程名。
    /// 同一具体性下，规则列表里靠前的赢（用户自己排的序有意义）。
    public static func bestUserRule(for process: RunningProcess,
                                     among rules: [SchedulingRule]) -> SchedulingRule? {
        var best: SchedulingRule?
        var bestRank = -1
        for rule in rules where rule.isEnabled {
            guard rule.matches(process) else { continue }
            if rule.specificity > bestRank {
                best = rule
                bestRank = rule.specificity
            }
        }
        return best
    }

    // MARK: - 预算与上限

    /// 找出指定种类的安全规则。
    static func safetyRule(of kind: SafetyRule.Kind, among rules: [SafetyRule]) -> SafetyRule? {
        rules.first { $0.kind == kind && $0.isEnabled }
    }

    /// 单轮改动上限（安全层 + 智能层 + 恢复共用）。
    static func roundBudget(_ input: SchedulingInput) -> Int {
        let rule = safetyRule(of: .limitProcessesPerRound, among: input.safetyRules)
        return rule.map { max(1, Int($0.threshold.rounded())) } ?? 3
    }

    /// 降幅上限（相对基准值）。
    static func loweringDepthLimit(_ input: SchedulingInput) -> Int {
        let rule = safetyRule(of: .limitLoweringDepth, among: input.safetyRules)
        return rule.map { max(1, Int($0.threshold.rounded())) } ?? 10
    }

    // MARK: - 安全规则

    /// 某一层算出来的自动裁决。
    private struct AutomaticTarget {
        let pid: pid_t
        let nice: Int
        let reason: String
    }

    /// 安全规则层算出来的目标。
    private static func safetyTargets(input: SchedulingInput,
                                      allowed: [RunningProcess],
                                      claimed: Set<pid_t>,
                                      budget: inout Int) -> [AutomaticTarget] {
        var result: [AutomaticTarget] = []
        var taken = claimed

        // 「保护前台应用」不是一个降权动作，是一条**限制**：
        // 它约束的是下面几条降权规则。
        let protectsForeground = safetyRule(of: .protectForegroundApp, among: input.safetyRules) != nil
        let depthLimit = loweringDepthLimit(input)

        /// 把一个进程降一档，并受降幅上限与单轮预算约束。
        ///
        /// **目标值一律以快照里的那条记录为准**（按 pid 查回来），
        /// 不用 `topCPUProcess` 自带的 nice 值 ——
        /// 两者一旦不一致（同 pid 但 nice 不同），算出来的目标跟报出来的
        /// 当前值就对不上，决定会自相矛盾。
        func lower(_ process: RunningProcess?, reason: (Int) -> String) {
            guard budget > 0, let process else { return }
            guard !taken.contains(process.pid) else { return }
            guard !isForeground(process, protectsForeground: protectsForeground,
                                foregroundPID: input.foregroundPID,
                                foregroundBundleID: input.foregroundBundleID) else { return }
            let snapshot = allowed.first { $0.pid == process.pid } ?? process
            guard let target = loweredTarget(for: snapshot,
                                             step: 1,
                                             depthLimit: depthLimit,
                                             baselines: input.baselines) else { return }
            taken.insert(process.pid)
            budget -= 1
            result.append(AutomaticTarget(pid: process.pid, nice: target, reason: reason(target)))
        }

        if let rule = safetyRule(of: .lowerTopCPUConsumer, among: input.safetyRules),
           isSustained(input, { ($0.cpuPercent ?? -1) >= rule.threshold }) {
            lower(input.topCPUProcess) { nice in
                L10n.f("整机 CPU 连续 {0} 轮超过 {1}%，该进程排在占用首位，降到 {2}",
                       sustainedSamplesRequired, percentText(rule.threshold), NiceLevel.format(nice))
            }
        }
        if let rule = safetyRule(of: .lowerTopMemoryConsumer, among: input.safetyRules),
           isSustained(input, { ($0.memoryPercent ?? -1) >= rule.threshold }) {
            lower(input.topMemoryProcess) { nice in
                L10n.f("整机内存连续 {0} 轮超过 {1}%，该进程占用内存最多，降到 {2}",
                       sustainedSamplesRequired, percentText(rule.threshold), NiceLevel.format(nice))
            }
        }
        if let rule = safetyRule(of: .lowerOnHighLoadAverage, among: input.safetyRules),
           isSustained(input, { observation in
               guard let load = observation.loadAverage else { return false }
               return load > Double(max(1, observation.cpuCoreCount)) * rule.threshold
           }) {
            let cores = max(1, input.currentLoad?.cpuCoreCount ?? 1)
            lower(input.topCPUProcess) { nice in
                L10n.f("系统负载连续 {0} 轮超过 {1} 核 × {2} 倍，该进程排在 CPU 首位，降到 {3}",
                       sustainedSamplesRequired, cores, ratioText(rule.threshold), NiceLevel.format(nice))
            }
        }
        return result
    }

    // MARK: - 智能调度

    /// 智能调度层算出来的目标。
    ///
    /// 触发依据是「进程自己的行为」，不是整机指标，所以不需要用户给阈值。
    /// 这里用两个可从调用方拿到的信号：
    ///   - `topCPUProcess` 同时出现在 CPU 榜首位**且**整机 CPU 已经很高；
    ///   - `topMemoryProcess` 同时出现在内存榜首位**且**整机内存已经很满。
    /// 单看「某进程排第一」是不够的 —— 一个占 3% CPU 的进程排第一很正常。
    private static func smartTargets(input: SchedulingInput,
                                     allowed: [RunningProcess],
                                     claimed: Set<pid_t>,
                                     budget: inout Int) -> [AutomaticTarget] {
        var result: [AutomaticTarget] = []
        var taken = claimed

        // 智能调度也要尊重「保护前台应用」这条安全规则 ——
        // 它是一条限制而不是降权动作，对所有自动推导都生效。
        let protectsForeground = safetyRule(of: .protectForegroundApp, among: input.safetyRules) != nil
        let depthLimit = loweringDepthLimit(input)

        func lower(_ process: RunningProcess?, reason: (Int) -> String) {
            guard budget > 0, let process else { return }
            guard !taken.contains(process.pid) else { return }
            guard !isForeground(process, protectsForeground: protectsForeground,
                                foregroundPID: input.foregroundPID,
                                foregroundBundleID: input.foregroundBundleID) else { return }
            // 与安全层同一个道理：目标值以快照里的那条记录为准。
            let snapshot = allowed.first { $0.pid == process.pid } ?? process
            guard let target = loweredTarget(for: snapshot,
                                             step: 1,
                                             depthLimit: depthLimit,
                                             baselines: input.baselines) else { return }
            taken.insert(process.pid)
            budget -= 1
            result.append(AutomaticTarget(pid: process.pid, nice: target, reason: reason(target)))
        }

        // 持续占用 CPU：需要「它排第一」**且**「整机确实连续几轮忙」。
        // 整机不忙的时候把唯一在跑的那个进程降权毫无意义 —— 那台机器没在争。
        if isSustained(input, { ($0.cpuPercent ?? -1) >= smartCPUThreshold }) {
            lower(input.topCPUProcess) { nice in
                L10n.f("整机 CPU 连续 {0} 轮达到 {1}% 以上，该进程排在占用首位，降到 {2}",
                       sustainedSamplesRequired, percentText(smartCPUThreshold), NiceLevel.format(nice))
            }
        }
        // 内存只涨不落：需要「它占内存最多」**且**「整机内存已经很紧」。
        if isSustained(input, { ($0.memoryPercent ?? -1) >= smartMemoryThreshold }) {
            lower(input.topMemoryProcess) { nice in
                L10n.f("整机内存连续 {0} 轮达到 {1}% 以上，该进程占用内存最多，降到 {2}",
                       sustainedSamplesRequired, percentText(smartMemoryThreshold), NiceLevel.format(nice))
            }
        }
        return result
    }

    // MARK: - 持续与释放判据

    /// 最近 `samples` 条观测是否全部满足条件。
    ///
    /// 记录不够 `samples` 条时一律返回 false —— 「还不知道」不等于「一直成立」。
    static func isSustained(_ input: SchedulingInput,
                            samples: Int = sustainedSamplesRequired,
                            _ predicate: (LoadObservation) -> Bool) -> Bool {
        guard samples > 0, input.loadHistory.count >= samples else { return false }
        return input.loadHistory.suffix(samples).allSatisfy(predicate)
    }

    /// 系统是否已经连续足够多轮没有 CPU 侧触发条件。
    ///
    /// 判据是「当前生效的 CPU 触发条件全部不成立」：
    ///   - 安全层的 CPU 规则（开着才看它）；
    ///   - 负载均值规则（开着才看它）；
    ///   - 智能层的固定 CPU 线（没有开关，始终生效）。
    ///
    /// 内存条件**不参与**：nice 影响的是 CPU 调度，内存占用高不是扣着不恢复
    /// 的理由。否则在内存长期偏高的机器上，被降权的进程永远回不到基准 ——
    /// 那正是基准值机制要防的事。内存条件本身仍会照常触发降权。
    ///
    /// 指标未知（nil）按「不能证明它不成立」处理，因此不恢复：看不见的时候
    /// 不动比猜安全。
    static func isIdle(_ input: SchedulingInput) -> Bool {
        let window = Array(input.loadHistory.suffix(releaseSamplesRequired))
        guard window.count == releaseSamplesRequired else { return false }

        func released(_ threshold: Double, _ metric: (LoadObservation) -> Double?) -> Bool {
            window.allSatisfy { observation in
                guard let value = metric(observation) else { return false }
                return value < threshold
            }
        }

        if let rule = safetyRule(of: .lowerTopCPUConsumer, among: input.safetyRules),
           !released(rule.threshold, { $0.cpuPercent }) { return false }
        if let rule = safetyRule(of: .lowerOnHighLoadAverage, among: input.safetyRules) {
            let clear = window.allSatisfy { observation -> Bool in
                guard let load = observation.loadAverage else { return false }
                return load <= Double(max(1, observation.cpuCoreCount)) * rule.threshold
            }
            if !clear { return false }
        }
        if !released(smartCPUThreshold, { $0.cpuPercent }) { return false }
        return true
    }

    /// 内存侧是否还有生效的触发条件（连续采样意义下）。
    ///
    /// 只用于「恢复时要不要放过内存榜首」这一件事：恢复本身不要求内存回落，
    /// 但正在被内存条件盯着的那个进程不能在这一轮被恢复。
    static func memoryPressureHolds(_ input: SchedulingInput) -> Bool {
        if let rule = safetyRule(of: .lowerTopMemoryConsumer, among: input.safetyRules),
           isSustained(input, { ($0.memoryPercent ?? -1) >= rule.threshold }) {
            return true
        }
        return isSustained(input, { ($0.memoryPercent ?? -1) >= smartMemoryThreshold })
    }

    // MARK: - 共用判据

    /// 这个进程是不是前台应用。
    static func isForeground(_ process: RunningProcess,
                              protectsForeground: Bool,
                              foregroundPID: pid_t?,
                              foregroundBundleID: String?) -> Bool {
        guard protectsForeground else { return false }
        if let foregroundPID, process.pid == foregroundPID { return true }
        if let foregroundBundleID,
           let bundleID = process.bundleIdentifier,
           bundleID == foregroundBundleID { return true }
        return false
    }

    /// 降权后的目标值。受「降幅上限」约束。
    ///
    /// 上限是相对**基准值**算的：基准值 = 该进程第一次被调度改动时的 nice。
    /// 没有基准就用当前值当基准（等于「第一次就改」，上限只约束这一轮）。
    ///
    /// 返回 nil 表示「不该动」（已经到底、或者已经到上限）。
    static func loweredTarget(for process: RunningProcess,
                              step: Int,
                              depthLimit: Int,
                              baselines: [pid_t: Int]) -> Int? {
        let current = process.nice ?? NiceLevel.defaultValue
        let baseline = baselines[process.pid] ?? current
        // 允许降到的最深位置。
        let floor = min(NiceLevel.maxValue, baseline + depthLimit)
        let target = min(current + step, floor)
        guard target != current else { return nil }
        return target
    }

    // MARK: - 数字格式

    /// 阈值显示用：整数就不带小数点。
    static func percentText(_ value: Double) -> String {
        String(format: "%.0f", value)
    }

    /// 负载倍数显示用：`1` / `1.5` 这种最短写法。
    static func ratioText(_ value: Double) -> String {
        String(format: "%g", value)
    }
}
