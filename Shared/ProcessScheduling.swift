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
//  同一个进程被多层命中时，**优先级高的那层说了算**。
//
//  关于「用户规则压过安全规则」：安全规则在这一层管的是「机器别被拖死」
//  这类偏好，不是「谁不能碰」。真正不能碰的进程（系统关键路径、受保护名单）
//  由 `ProcessGuard.niceRefusalReason` 判定，那是**硬边界**，不在三层之内，
//  任何层都改不了它。用户明确写的规则压过自动推导的建议 —— 这是分层存在的
//  意义，否则「可调」这件事会变得没有意义。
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
        case limitProcessesPerRound

        public var displayName: String {
            switch self {
            case .lowerTopCPUConsumer:    return L10n.t("CPU 满载时降低最占 CPU 的进程")
            case .lowerTopMemoryConsumer:  return L10n.t("内存吃紧时降低最占内存的进程")
            case .lowerOnHighLoadAverage:  return L10n.t("系统负载过高时降低最占 CPU 的进程")
            case .protectForegroundApp:    return L10n.t("保护前台应用")
            case .limitLoweringDepth:      return L10n.t("限制单次降权幅度")
            case .limitProcessesPerRound:  return L10n.t("限制单次改动的进程数量")
            }
        }

        public var explanation: String {
            switch self {
            case .lowerTopCPUConsumer:
                return L10n.t("整机 CPU 占用超过阈值后，把当前最占 CPU 的用户进程降一档优先级。")
            case .lowerTopMemoryConsumer:
                return L10n.t("整机内存占用超过阈值后，把当前最占内存的用户进程降一档优先级。")
            case .lowerOnHighLoadAverage:
                return L10n.t("系统负载均值超过 CPU 核数后，把最占 CPU 的用户进程降一档。")
            case .protectForegroundApp:
                return L10n.t("自动调度不改动用户正在使用的前台应用。手动调整不受此限制。")
            case .limitLoweringDepth:
                return L10n.t("自动降权最多把进程从基准值往下推这么多档，避免反复降权后进程几乎拿不到 CPU。")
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
            return L10n.t("整机负载回落后，把此前被自动降权的进程恢复到原来的优先级。")
        }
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
    /// 整机 CPU 占用（0–100）。
    public var cpuPercent: Double
    /// 整机内存占用（0–100）。
    public var memoryPercent: Double
    /// 系统负载均值（1 分钟）。
    public var loadAverage: Double
    /// CPU 核数。
    public var cpuCoreCount: Int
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

    public init(processes: [RunningProcess],
                userRules: [SchedulingRule] = [],
                safetyRules: [SafetyRule] = [],
                cpuPercent: Double = 0,
                memoryPercent: Double = 0,
                loadAverage: Double = 0,
                cpuCoreCount: Int = 1,
                foregroundBundleID: String? = nil,
                foregroundPID: pid_t? = nil,
                topCPUProcess: RunningProcess? = nil,
                topMemoryProcess: RunningProcess? = nil,
                baselines: [pid_t: Int] = [:]) {
        self.processes = processes
        self.userRules = userRules
        self.safetyRules = safetyRules
        self.cpuPercent = cpuPercent
        self.memoryPercent = memoryPercent
        self.loadAverage = loadAverage
        self.cpuCoreCount = cpuCoreCount
        self.foregroundBundleID = foregroundBundleID
        self.foregroundPID = foregroundPID
        self.topCPUProcess = topCPUProcess
        self.topMemoryProcess = topMemoryProcess
        self.baselines = baselines
    }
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

        public var displayName: String {
            switch self {
            case .userRule:   return L10n.t("用户规则")
            case .safetyRule: return L10n.t("安全规则")
            case .smartRule:  return L10n.t("智能调度")
            }
        }
    }

    /// 这次裁决是否真的会改变现状。
    public var isEffective: Bool { currentNice != targetNice }
}

// MARK: - 引擎

/// 调度裁决引擎。纯逻辑，不碰系统状态，只吃「快照 + 规则 + 状态」。
public enum SchedulingEngine {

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

        // ── 第 1 层：用户规则 ──
        //
        // 多个用户规则同时命中同一个进程时，取「最具体」的那条：
        // bundle id > 路径 > 进程名。理由是用户写 bundle id 显然是针对某一个
        // 应用，而写进程名 `chrome` 可能命中一大片。
        for process in allowed {
            guard let rule = bestUserRule(for: process, among: input.userRules) else { continue }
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
        // 只对**用户规则没裁决**的进程生效。
        for (pid, target) in safetyTargets(input: input, allowed: allowed) {
            guard decisions[pid] == nil else { continue }
            guard let process = allowed.first(where: { $0.pid == pid }) else { continue }
            let current = process.nice ?? NiceLevel.defaultValue
            guard target != current else { continue }
            decisions[pid] = SchedulingDecision(
                pid: pid,
                processName: process.name,
                targetNice: target,
                currentNice: current,
                source: .safetyRule,
                reason: "安全规则：\(reason(for: pid, target: target, input: input))"
            )
        }

        // ── 第 3 层：智能调度规则 ──
        //
        // 只对前两层都没裁决的进程生效。
        for (pid, target) in smartTargets(input: input, allowed: allowed) {
            guard decisions[pid] == nil else { continue }
            guard let process = allowed.first(where: { $0.pid == pid }) else { continue }
            let current = process.nice ?? NiceLevel.defaultValue
            guard target != current else { continue }
            decisions[pid] = SchedulingDecision(
                pid: pid,
                processName: process.name,
                targetNice: target,
                currentNice: current,
                source: .smartRule,
                reason: "智能调度：\(reason(for: pid, target: target, input: input))"
            )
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

    // MARK: - 安全规则

    /// 找出指定种类的安全规则。
    static func safetyRule(of kind: SafetyRule.Kind, among rules: [SafetyRule]) -> SafetyRule? {
        rules.first { $0.kind == kind && $0.isEnabled }
    }

    /// 安全规则层算出来的目标：pid -> 目标 nice。
    private static func safetyTargets(input: SchedulingInput,
                                      allowed: [RunningProcess]) -> [pid_t: Int] {
        var result: [pid_t: Int] = [:]

        // 「保护前台应用」不是一个降权动作，是一条**限制**：
        // 它约束的是下面几条降权规则。
        let protectsForeground = safetyRule(of: .protectForegroundApp, among: input.safetyRules) != nil

        // 「限制降权幅度」也是限制，不是动作。
        let depthLimitRule = safetyRule(of: .limitLoweringDepth, among: input.safetyRules)
        let depthLimit = depthLimitRule.map { max(1, Int($0.threshold.rounded())) } ?? 10

        // 「限制单次改动数量」限制这一层一共能改几个。
        let countLimitRule = safetyRule(of: .limitProcessesPerRound, among: input.safetyRules)
        let countLimit = countLimitRule.map { max(1, Int($0.threshold.rounded())) } ?? 3
        var budget = countLimit

        /// 把一个进程降一档，并受降幅上限约束。
        ///
        /// **目标值一律以快照里的那条记录为准**（按 pid 查回来），
        /// 不用 `topCPUProcess` 自带的 nice 值 ——
        /// 两者一旦不一致（同 pid 但 nice 不同），算出来的目标跟报出来的
        /// 当前值就对不上，决定会自相矛盾。
        func lower(_ process: RunningProcess?) {
            guard budget > 0, let process else { return }
            guard !isForeground(process, protectsForeground: protectsForeground,
                                foregroundPID: input.foregroundPID,
                                foregroundBundleID: input.foregroundBundleID) else { return }
            let snapshot = allowed.first { $0.pid == process.pid } ?? process
            guard let target = loweredTarget(for: snapshot,
                                             step: 1,
                                             depthLimit: depthLimit,
                                             baselines: input.baselines) else { return }
            if result[process.pid] == nil {
                result[process.pid] = target
                budget -= 1
            }
        }

        if let rule = safetyRule(of: .lowerTopCPUConsumer, among: input.safetyRules),
           input.cpuPercent >= rule.threshold {
            lower(input.topCPUProcess)
        }
        if let rule = safetyRule(of: .lowerTopMemoryConsumer, among: input.safetyRules),
           input.memoryPercent >= rule.threshold {
            lower(input.topMemoryProcess)
        }
        if let rule = safetyRule(of: .lowerOnHighLoadAverage, among: input.safetyRules),
           input.loadAverage > Double(max(1, input.cpuCoreCount)) * rule.threshold {
            lower(input.topCPUProcess)
        }
        return result
    }

    // MARK: - 智能调度

    /// 智能调度层算出来的目标：pid -> 目标 nice。
    ///
    /// 触发依据是「进程自己的行为」，不是整机指标，所以不需要用户给阈值。
    /// 这里用两个可从调用方拿到的信号：
    ///   - `topCPUProcess` 同时出现在 CPU 榜首位**且**整机 CPU 已经很高；
    ///   - `topMemoryProcess` 同时出现在内存榜首位**且**整机内存已经很满。
    /// 单看「某进程排第一」是不够的 —— 一个占 3% CPU 的进程排第一很正常。
    private static func smartTargets(input: SchedulingInput,
                                     allowed: [RunningProcess]) -> [pid_t: Int] {
        var result: [pid_t: Int] = [:]

        // 智能调度也要尊重「保护前台应用」这条安全规则 ——
        // 它是一条限制而不是降权动作，对所有自动推导都生效。
        let protectsForeground = safetyRule(of: .protectForegroundApp, among: input.safetyRules) != nil

        // 降幅上限同样对智能层生效。
        let depthLimitRule = safetyRule(of: .limitLoweringDepth, among: input.safetyRules)
        let depthLimit = depthLimitRule.map { max(1, Int($0.threshold.rounded())) } ?? 10

        // 单次改动上限。
        let countLimitRule = safetyRule(of: .limitProcessesPerRound, among: input.safetyRules)
        let countLimit = countLimitRule.map { max(1, Int($0.threshold.rounded())) } ?? 3
        var budget = countLimit

        func lower(_ process: RunningProcess?) {
            guard budget > 0, let process else { return }
            guard !isForeground(process, protectsForeground: protectsForeground,
                                foregroundPID: input.foregroundPID,
                                foregroundBundleID: input.foregroundBundleID) else { return }
            // 与安全层同一个道理：目标值以快照里的那条记录为准。
            let snapshot = allowed.first { $0.pid == process.pid } ?? process
            guard let target = loweredTarget(for: snapshot,
                                             step: 1,
                                             depthLimit: depthLimit,
                                             baselines: input.baselines) else { return }
            if result[process.pid] == nil {
                result[process.pid] = target
                budget -= 1
            }
        }

        // 持续占用 CPU：需要「它排第一」**且**「整机确实忙」。
        // 整机不忙的时候把唯一在跑的那个进程降权毫无意义 —— 那台机器没在争。
        if input.cpuPercent >= 80 {
            lower(input.topCPUProcess)
        }
        // 内存只涨不落：需要「它占内存最多」**且**「整机内存已经很紧」。
        if input.memoryPercent >= 85 {
            lower(input.topMemoryProcess)
        }
        return result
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

    // MARK: - 理由文本

    /// 给出「为什么动它」的一句话。
    private static func reason(for pid: pid_t, target: Int, input: SchedulingInput) -> String {
        if let process = input.topCPUProcess, process.pid == pid,
           input.cpuPercent >= 80 {
            return L10n.f("整机 CPU 占用 {0}%，该进程排在占用首位，降到 {1}", Int(input.cpuPercent), NiceLevel.format(target))
        }
        if let process = input.topMemoryProcess, process.pid == pid,
           input.memoryPercent >= 85 {
            return L10n.f("整机内存占用 {0}%，该进程占用内存最多，降到 {1}", Int(input.memoryPercent), NiceLevel.format(target))
        }
        return L10n.f("系统负载偏高，降到 {0}", NiceLevel.format(target))
    }
}
