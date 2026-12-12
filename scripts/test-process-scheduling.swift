//
//  test-process-scheduling.swift
//  DeepSleep 自测
//
//  验证三层优先级的裁决逻辑。直接编译**真实源码**跑断言，
//  不抄副本（副本会漂移）。
//
//  跑：
//    swiftc -parse-as-library \
//      Shared/ProcessScheduling.swift Shared/ProcessPriority.swift \
//      Shared/ProcessGuard.swift Shared/ProcessInventory.swift \
//      scripts/test-process-scheduling.swift -o /tmp/t_sched && /tmp/t_sched
//
//  覆盖：
//    - 用户规则命中并给出目标值，规则之间按「具体性」取胜；
//    - 只降不升 / 允许升降两种语义；
//    - 自动层要求**连续采样**：单次尖峰、两轮越线都不动作；
//    - 安全规则越线才动，降幅 / 单轮数量受上限约束（三层共用一份预算）；
//    - 用户规则压过安全规则，且「命中即认领」——目标值等于当前值时低层也不能动；
//    - 智能层在前两层都沉默时才生效；
//    - 空闲恢复：连续空闲才恢复、只恢复自动层改过的进程、成果受单轮预算约束；
//    - 前台应用保护；
//    - pid <= 1、保护名单、系统路径前缀谁都不能动（硬边界），安全规则也绕不过。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ condition: Bool, _ name: String) {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)")
    }
}

// MARK: - 造数据

/// 造一个进程。默认是「普通用户进程」，可以改。
private func makeProcess(pid: pid_t,
                          name: String,
                          uid: uid_t = getuid(),
                          path: String = "/Applications/Test.app/Contents/MacOS/Test",
                          bundleID: String? = "com.example.test",
                          nice: Int? = 0) -> RunningProcess {
    RunningProcess(pid: pid,
                   parentPID: 1,
                   uid: uid,
                   name: name,
                   executablePath: path,
                   bundlePath: nil,
                   bundleIdentifier: bundleID,
                   nice: nice)
}

/// 一轮负载观测。默认是「很闲」。
private func sample(cpu: Double? = 20,
                    memory: Double? = 30,
                    load: Double? = 1,
                    cores: Int = 8) -> LoadObservation {
    LoadObservation(cpuPercent: cpu,
                    memoryPercent: memory,
                    loadAverage: load,
                    cpuCoreCount: cores)
}

/// 同样的观测重复 count 次。
private func series(_ observation: LoadObservation, count: Int) -> [LoadObservation] {
    Array(repeating: observation, count: count)
}

/// 连续 count 轮「CPU 高位」的观测。
private func busyCPU(_ cpu: Double = 95,
                     memory: Double = 30,
                     count: Int = SchedulingEngine.sustainedSamplesRequired) -> [LoadObservation] {
    series(sample(cpu: cpu, memory: memory), count: count)
}

/// 默认的安全规则集合。
private func defaultSafety() -> [SafetyRule] {
    [
        SafetyRule(kind: .lowerTopCPUConsumer, isEnabled: true, threshold: 85),
        SafetyRule(kind: .lowerTopMemoryConsumer, isEnabled: true, threshold: 88),
        SafetyRule(kind: .lowerOnHighLoadAverage, isEnabled: true, threshold: 1),
        SafetyRule(kind: .protectForegroundApp, isEnabled: true, threshold: 0),
        SafetyRule(kind: .limitLoweringDepth, isEnabled: true, threshold: 10),
        SafetyRule(kind: .limitProcessesPerRound, isEnabled: true, threshold: 3)
    ]
}

/// 只留「刹车」，关掉三条降权规则 —— 用来看智能层。
private func brakesOnly() -> [SafetyRule] {
    defaultSafety().filter {
        $0.kind != .lowerTopCPUConsumer
            && $0.kind != .lowerTopMemoryConsumer
            && $0.kind != .lowerOnHighLoadAverage
    }
}

/// 把安全规则里某一种换成给定的开关与阈值。
private func safetyReplacing(_ kind: SafetyRule.Kind,
                             enabled: Bool,
                             threshold: Double,
                             in rules: [SafetyRule]) -> [SafetyRule] {
    rules.map { rule in
        rule.kind == kind
            ? SafetyRule(kind: kind, isEnabled: enabled, threshold: threshold)
            : rule
    }
}

// MARK: - 用户规则

private func testUserRuleMatching() {
    let proc = makeProcess(pid: 100, name: "Helper")
    let rule = SchedulingRule(name: "降权", match: .processName, pattern: "Helper", targetNice: 10)
    check(rule.matches(proc), "用户规则：进程名命中")
    check(!rule.matches(makeProcess(pid: 101, name: "Other")), "用户规则：进程名不命中")
}

private func testUserRuleSpecificity() {
    let proc = makeProcess(pid: 100, name: "Helper",
                           path: "/usr/local/bin/helper",
                           bundleID: "com.example.helper")
    let byName = SchedulingRule(name: "名", match: .processName, pattern: "helper", targetNice: 5)
    let byPath = SchedulingRule(name: "路", match: .executablePath, pattern: "/usr/local/bin/", targetNice: 8)
    let byBundle = SchedulingRule(name: "包", match: .bundleIdentifier, pattern: "com.example.helper", targetNice: 12)

    check(byName.matches(proc), "用户规则：按名字的规则命中")
    check(byPath.matches(proc), "用户规则：路径命中")
    check(byBundle.matches(proc), "用户规则：bundle id 命中")

    // 具体性：bundle id > 路径 > 进程名
    let best = SchedulingEngine.bestUserRule(for: proc, among: [byName, byPath, byBundle])
    check(best?.name == "包", "用户规则：三条同时命中时取最具体的（bundle id）")

    let best2 = SchedulingEngine.bestUserRule(for: proc, among: [byName, byPath])
    check(best2?.name == "路", "用户规则：路径优先于进程名")

    let best3 = SchedulingEngine.bestUserRule(for: proc, among: [byName])
    check(best3?.name == "名", "用户规则：只剩进程名规则时命中它")

    let best4 = SchedulingEngine.bestUserRule(for: proc, among: [byPath, byBundle])
    check(best4?.name == "包", "用户规则：bundle id 优先于路径")
}

private func testUserRuleDisabled() {
    let proc = makeProcess(pid: 100, name: "Helper")
    var rule = SchedulingRule(name: "关掉的", match: .processName, pattern: "Helper", targetNice: 5)
    rule.isEnabled = false
    check(SchedulingEngine.bestUserRule(for: proc, among: [rule]) == nil,
          "用户规则：禁用的规则不生效")
}

private func testUserRuleEmptyPattern() {
    let proc = makeProcess(pid: 100, name: "Helper")
    let rule = SchedulingRule(name: "空", match: .processName, pattern: "  ", targetNice: 5)
    check(!rule.matches(proc), "用户规则：空匹配值不命中任何进程")
}

// MARK: - 只降不升

private func testLowersOnly() {
    let proc = makeProcess(pid: 100, name: "Helper", nice: 3)
    let lowersOnly = SchedulingRule(name: "降", match: .processName, pattern: "Helper",
                                    targetNice: 10, lowersOnly: true)
    let both = SchedulingRule(name: "双向", match: .processName, pattern: "Helper",
                              targetNice: 10, lowersOnly: false)

    let out1 = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], userRules: [lowersOnly], safetyRules: defaultSafety()))
    check(out1.count == 1 && out1[0].targetNice == 10,
          "只让出 CPU：当前 3 比目标 10 更抢 CPU，推到 10")

    // 关掉「只让出」则严格设为目标值 —— 即使那会把进程抬高优先级。
    let out2 = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], userRules: [both], safetyRules: defaultSafety()))
    check(out2.count == 1 && out2[0].targetNice == 10,
          "严格设值：目标 10 就是 10，不看当前值")

    // 只让出 CPU：当前已经比目标更让（nice 更大）时不反过来抬高它。
    let good = makeProcess(pid: 100, name: "Helper", nice: 15)
    let out3 = SchedulingEngine.decide(SchedulingInput(
        processes: [good], userRules: [lowersOnly], safetyRules: defaultSafety()))
    check(out3.isEmpty, "只让出 CPU：当前 15 已比目标 10 更让，不把它抬回 10")
}

// MARK: - 持续负载判据

private func testSingleSpikeDoesNotTrigger() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)

    // 只有最后一条是尖峰。
    let spike = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: [sample(cpu: 20), sample(cpu: 20), sample(cpu: 99)],
        topCPUProcess: hog))
    check(spike.isEmpty, "持续判据：最后一条 99% 但前两条很闲，单次尖峰不降权")

    // 两条越线、一条回落，也不够。
    let twoOfThree = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: [sample(cpu: 95), sample(cpu: 30), sample(cpu: 96)],
        topCPUProcess: hog))
    check(twoOfThree.isEmpty, "持续判据：三轮里只有两轮越线，不降权")

    // 记录不够，也不动作。
    let notEnough = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: [sample(cpu: 99), sample(cpu: 99)],
        topCPUProcess: hog))
    check(notEnough.isEmpty, "持续判据：只有两条记录时不降权")
}

private func testSafetyCPURequiresSustainedLoad() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: busyCPU(93), topCPUProcess: hog))
    check(out.count == 1, "安全规则：连续三轮 93% 越过 85% 阈值，降权")
    check(out.first?.source == .safetyRule, "安全规则：来源标记正确")
    check(out.first?.targetNice == 1, "安全规则：降一档（0 → +1）")
}

private func testSafetyNoTrigger() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: busyCPU(50), topCPUProcess: hog))
    check(out.isEmpty, "安全规则：CPU 没越线就不动")
}

private func testSafetyMemorySustained() {
    let ram = makeProcess(pid: 210, name: "RamHog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [ram], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10, memory: 92), count: 3),
        topMemoryProcess: ram))
    check(out.count == 1 && out.first?.targetNice == 1,
          "安全规则：连续三轮内存 92% 才降最占内存的进程")
}

private func testSafetyDepthLimit() {
    // 降幅上限是相对**基准值**算的：基准 = 该进程第一次被改动前的 nice。
    // 没有基准时用当前值当基准 —— 相当于「第一次就改」，上限只约束这一轮。
    let safety = safetyReplacing(.limitLoweringDepth, enabled: true, threshold: 2, in: defaultSafety())
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: safety,
        loadHistory: busyCPU(), topCPUProcess: hog))
    check(out.first?.targetNice == 1,
          "降幅上限：没有基准时按当前值当基准，一轮只降一档")

    // 有基准（之前已经降到 5）时，上限 2 意味着最深只能到 7。
    let deep = makeProcess(pid: 200, name: "Hog", nice: 5)
    let out2 = SchedulingEngine.decide(SchedulingInput(
        processes: [deep], safetyRules: safety,
        loadHistory: busyCPU(), topCPUProcess: deep,
        baselines: [200: 5]))
    check(out2.first?.targetNice == 6,
          "降幅上限：相对基准 5 最多降 2 档，本轮降到 6")

    // 基准是 0、上限 2、当前已经是 2：不能再降。
    let atLimit = makeProcess(pid: 200, name: "Hog", nice: 2)
    let out3 = SchedulingEngine.decide(SchedulingInput(
        processes: [atLimit], safetyRules: safety,
        loadHistory: busyCPU(), topCPUProcess: atLimit,
        baselines: [200: 0]))
    check(out3.isEmpty,
          "降幅上限：相对基准 0 已经降满 2 档，不再继续降")
}

private func testSafetyCountLimit() {
    let safety = safetyReplacing(.limitProcessesPerRound, enabled: true, threshold: 1, in: defaultSafety())
    let hog1 = makeProcess(pid: 200, name: "Hog1", nice: 0)
    let hog2 = makeProcess(pid: 201, name: "Hog2", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog1, hog2], safetyRules: safety,
        loadHistory: series(sample(cpu: 95, memory: 95), count: 3),
        topCPUProcess: hog1, topMemoryProcess: hog2))
    check(out.count == 1, "安全规则：单次改动数量上限生效（只动 1 个）")
    check(out.first?.pid == 200, "安全规则：名额先给 CPU 榜首")
}

private func testRoundBudgetSharedAcrossLayers() {
    // 关掉安全层三条降权规则，只留智能层两条；上限 1 应该同时约束智能层。
    let safety = safetyReplacing(.limitProcessesPerRound, enabled: true, threshold: 1, in: brakesOnly())
    let cpuHog = makeProcess(pid: 200, name: "CPUHog", nice: 0)
    let ramHog = makeProcess(pid: 201, name: "RamHog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [cpuHog, ramHog], safetyRules: safety,
        loadHistory: series(sample(cpu: 95, memory: 95), count: 3),
        topCPUProcess: cpuHog, topMemoryProcess: ramHog))
    check(out.count == 1 && out.first?.source == .smartRule,
          "单轮预算：智能层两条同时命中，上限 1 只放行一个")
}

private func testSafetyLoadAverage() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let busy = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 40, load: 9), count: 3), topCPUProcess: hog))
    check(!busy.isEmpty, "安全规则：连续三轮负载 9 超过 8 核 × 1 倍阈值，降权")

    let idle = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 40, load: 3), count: 3), topCPUProcess: hog))
    check(idle.isEmpty, "安全规则：负载不高时不降权")

    // 一条高、两条低：不是持续负载。
    let spike = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: [sample(cpu: 40, load: 2), sample(cpu: 40, load: 2), sample(cpu: 40, load: 12)],
        topCPUProcess: hog))
    check(spike.isEmpty, "安全规则：负载只有一轮冲高时不降权")
}

// MARK: - 优先级

private func testUserBeatsSafety() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let userRule = SchedulingRule(name: "用户指定 15", match: .processName,
                                  pattern: "Hog", targetNice: 15)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], userRules: [userRule], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 95, memory: 95), count: 3),
        topCPUProcess: hog, topMemoryProcess: hog))
    check(out.count == 1, "优先级：同一个进程只产生一个决定")
    check(out.first?.source == .userRule, "优先级：用户规则压过安全规则")
    check(out.first?.targetNice == 15, "优先级：用户规则的目标值被采用（不被安全规则拽回）")
}

private func testUserRuleClaimsEvenWithoutAction() {
    // 用户规则说「nice 0 就够」，进程现在就是 0 —— 这一轮不需要动作。
    // 但规则已经命中，安全规则不能继续把它推到 1：那等于无视用户的话。
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let userRule = SchedulingRule(name: "用户指定 0", match: .processName,
                                  pattern: "Hog", targetNice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], userRules: [userRule], safetyRules: defaultSafety(),
        loadHistory: busyCPU(), topCPUProcess: hog))
    check(out.isEmpty, "优先级：用户规则命中即认领，目标值等于当前值时低层也不能动")
}

private func testSafetyBeatsSmart() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 95, memory: 95), count: 3),
        topCPUProcess: hog, topMemoryProcess: hog))
    check(out.count == 1, "优先级：安全规则命中后智能层不再叠加")
    check(out.first?.targetNice == 1, "优先级：安全规则只降一档")
}

private func testSmartLayer() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let busy = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: brakesOnly(),
        loadHistory: busyCPU(92), topCPUProcess: hog))
    check(busy.count == 1 && busy[0].source == .smartRule,
          "智能调度：整机连续三轮忙且进程排第一时降权")

    let idle = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: brakesOnly(),
        loadHistory: busyCPU(10), topCPUProcess: hog))
    check(idle.isEmpty, "智能调度：整机不忙时不动那个唯一在跑的进程")
}

// MARK: - 前台应用保护

private func testForegroundProtection() {
    let hog = makeProcess(pid: 200, name: "Hog", bundleID: "com.example.hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: busyCPU(),
        foregroundBundleID: "com.example.hog", foregroundPID: 200,
        topCPUProcess: hog))
    check(out.isEmpty, "前台保护：前台应用不被自动降权")

    // 关掉保护规则后就能动它。
    let safety = safetyReplacing(.protectForegroundApp, enabled: false, threshold: 0, in: defaultSafety())
    let out2 = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: safety,
        loadHistory: busyCPU(),
        foregroundPID: 200, topCPUProcess: hog))
    check(!out2.isEmpty, "前台保护：关掉该规则后前台应用可以被动")
}

private func testForegroundProtectionDoesNotBlockUserRule() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let rule = SchedulingRule(name: "用户指定", match: .processName,
                              pattern: "Hog", targetNice: 9)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], userRules: [rule], safetyRules: defaultSafety(),
        loadHistory: busyCPU(),
        foregroundPID: 200, topCPUProcess: hog))
    check(!out.isEmpty, "前台保护：只约束自动推导，不拦用户规则")
}

// MARK: - 空闲恢复

private func testRestoreWhenIdle() {
    let proc = makeProcess(pid: 200, name: "Hog", nice: 2)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10, memory: 40), count: 3),
        baselines: [200: 0],
        automaticallyAdjustedPIDs: [200]))
    check(out.count == 1 && out.first?.source == .restore,
          "空闲恢复：连续三轮没有触发条件，恢复被自动降权的进程")
    check(out.first?.targetNice == 0, "空闲恢复：目标值是基准 nice（0）")
}

private func testNoRestoreBeforeSustainedIdle() {
    let proc = makeProcess(pid: 200, name: "Hog", nice: 2)
    let twoIdle = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10), count: 2),
        baselines: [200: 0], automaticallyAdjustedPIDs: [200]))
    check(twoIdle.isEmpty, "空闲恢复：只有两轮空闲不恢复")

    // 窗口里有一条高，既不是持续负载也不是持续空闲 —— 什么都不做。
    let mixed = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], safetyRules: defaultSafety(),
        loadHistory: [sample(cpu: 10), sample(cpu: 10), sample(cpu: 90)],
        baselines: [200: 0], automaticallyAdjustedPIDs: [200]))
    check(mixed.isEmpty, "空闲恢复：窗口里还有一条 90%，不恢复也不降权")
}

private func testRestoreSkippedWhileCPUBusy() {
    let proc = makeProcess(pid: 200, name: "Hog", nice: 2)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], safetyRules: defaultSafety(),
        loadHistory: busyCPU(90),
        topCPUProcess: proc,
        baselines: [200: 0], automaticallyAdjustedPIDs: [200]))
    check(out.count == 1 && out.first?.source == .safetyRule,
          "空闲恢复：CPU 还忙时走降权，不恢复")
    check(out.first?.targetNice == 3, "空闲恢复：继续降一档（2 → 3）")
}

private func testRestoreSkipsUserClaimed() {
    // 用户规则命中（目标值等于当前值，不需要动作），恢复也不能碰它。
    let proc = makeProcess(pid: 200, name: "Hog", nice: 2)
    let rule = SchedulingRule(name: "用户指定 2", match: .processName,
                              pattern: "Hog", targetNice: 2)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], userRules: [rule], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10), count: 3),
        baselines: [200: 0], automaticallyAdjustedPIDs: [200]))
    check(out.isEmpty, "空闲恢复：用户规则认领的进程不被自动恢复")
}

private func testRestoreOnlyForAutomaticAdjustments() {
    let proc = makeProcess(pid: 200, name: "Hog", nice: 2)
    // 有基准、但不在「自动层改过」的集合里：那是用户规则改的，走手动恢复。
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10), count: 3),
        baselines: [200: 0]))
    check(out.isEmpty, "空闲恢复：只恢复自动层改过的进程，用户规则改过的不自动恢复")

    // 在自动集合里但没有基准：没有可恢复的目标值。
    let noBaseline = SchedulingEngine.decide(SchedulingInput(
        processes: [proc], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10), count: 3),
        automaticallyAdjustedPIDs: [200]))
    check(noBaseline.isEmpty, "空闲恢复：没有基准值时不恢复")
}

private func testRestoreRespectsRoundBudget() {
    let safety = safetyReplacing(.limitProcessesPerRound, enabled: true, threshold: 1, in: defaultSafety())
    let a = makeProcess(pid: 200, name: "A", nice: 3)
    let b = makeProcess(pid: 201, name: "B", nice: 3)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [a, b], safetyRules: safety,
        loadHistory: series(sample(cpu: 10), count: 3),
        baselines: [200: 0, 201: 0],
        automaticallyAdjustedPIDs: [200, 201]))
    check(out.count == 1, "空闲恢复：单轮恢复数量受同一份预算约束")
    check(out.first?.pid == 200, "空闲恢复：按 pid 升序先恢复 200")
}

private func testRestoreSkipsCurrentMemoryTarget() {
    // 内存一直高、CPU 空闲：内存榜首那个进程即使停在幅度上限，也不能被恢复，
    // 否则下一轮又会被降，来回锯齿。别的进程照常恢复。
    let safety = safetyReplacing(.limitLoweringDepth, enabled: true, threshold: 5, in: defaultSafety())
    let memoryHog = makeProcess(pid: 200, name: "RamHog", nice: 5)
    let cpuHog = makeProcess(pid: 201, name: "CPUHog", nice: 2)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [memoryHog, cpuHog], safetyRules: safety,
        loadHistory: series(sample(cpu: 10, memory: 92), count: 3),
        topMemoryProcess: memoryHog,
        baselines: [200: 0, 201: 0],
        automaticallyAdjustedPIDs: [200, 201]))
    check(out.count == 1 && out.first?.pid == 201,
          "空闲恢复：内存条件仍在时不恢复内存榜首，其它进程照常恢复")
    check(out.first?.source == .restore, "空闲恢复：另一条仍是恢复决定")
}

private func testRestoreRespectsHardBoundary() {
    let launchd = makeProcess(pid: 1, name: "NotLaunchd", path: "/sbin/launchd", bundleID: nil, nice: 3)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [launchd], safetyRules: defaultSafety(),
        loadHistory: series(sample(cpu: 10), count: 3),
        baselines: [1: 0], automaticallyAdjustedPIDs: [1]))
    check(out.isEmpty, "空闲恢复：pid 1 的基准也不能被恢复流程碰")
}

private func testUnknownMetricsBlockAutomaticActions() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 2)
    let unknown = LoadObservation(cpuPercent: nil, memoryPercent: nil,
                                  loadAverage: nil, cpuCoreCount: 8)
    let busyUnknown = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: series(unknown, count: 3), topCPUProcess: hog))
    check(busyUnknown.isEmpty, "指标未知：读不到 CPU 时不降权")

    let idleUnknown = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: series(unknown, count: 3),
        baselines: [200: 0], automaticallyAdjustedPIDs: [200]))
    check(idleUnknown.isEmpty, "指标未知：读不到 CPU 时不恢复")
}

private func testEmptyHistoryDoesNothingAutomatically() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(), topCPUProcess: hog))
    check(out.isEmpty, "没有负载记录：自动层不动作")
}

// MARK: - 硬边界

private func testPidOneNeverTouched() {
    // uid 用当前用户，把「非本用户」这条过滤排除掉，单独看 pid <= 1。
    let system = makeProcess(pid: 1, name: "NotLaunchd", uid: getuid(),
                             path: "/sbin/launchd", bundleID: nil, nice: 0)
    let rule = SchedulingRule(name: "乱来", match: .processName,
                              pattern: "NotLaunchd", targetNice: 10)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [system], userRules: [rule], safetyRules: defaultSafety(),
        loadHistory: busyCPU(99), topCPUProcess: system))
    check(out.isEmpty, "硬边界：pid 1 不动（用户规则也不行）")
}

private func testProtectedAppNeverTouched() {
    let finder = makeProcess(pid: 300, name: "Finder", uid: getuid(),
                             path: "/Applications/Finder.app/Contents/MacOS/Finder",
                             bundleID: nil, nice: 0)
    let rule = SchedulingRule(name: "乱来", match: .processName,
                              pattern: "Finder", targetNice: 10)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [finder], userRules: [rule], safetyRules: defaultSafety(),
        loadHistory: busyCPU(99), topCPUProcess: finder))
    check(out.isEmpty, "硬边界：保护名单里的进程不动")

    let byBundle = makeProcess(pid: 301, name: "Custom", uid: getuid(),
                               path: "/Applications/Custom.app/Contents/MacOS/Custom",
                               bundleID: "com.apple.finder", nice: 0)
    let out2 = SchedulingEngine.decide(SchedulingInput(
        processes: [byBundle], safetyRules: defaultSafety(),
        loadHistory: busyCPU(99), topCPUProcess: byBundle))
    check(out2.isEmpty, "硬边界：保护名单里的 bundle id 不动")
}

private func testProtectedPathPrefixNeverTouched() {
    let daemon = makeProcess(pid: 400, name: "CustomDaemon", uid: getuid(),
                             path: "/usr/sbin/custom-daemon", bundleID: nil, nice: 0)
    let rule = SchedulingRule(name: "乱来", match: .processName,
                              pattern: "CustomDaemon", targetNice: 10)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [daemon], userRules: [rule], safetyRules: defaultSafety(),
        loadHistory: busyCPU(99), topCPUProcess: daemon))
    check(out.isEmpty, "硬边界：系统路径前缀下的进程不动（用户规则也不行）")

    // 安全规则也不能绕过硬边界：它把受保护进程当成榜首也不动。
    let bySafety = SchedulingEngine.decide(SchedulingInput(
        processes: [daemon], safetyRules: defaultSafety(),
        loadHistory: busyCPU(99), topCPUProcess: daemon))
    check(bySafety.isEmpty, "硬边界：安全规则绕不过系统路径前缀")
}

private func testOtherUsersNeverTouched() {
    let other = makeProcess(pid: 500, name: "Other", uid: 0,
                            path: "/usr/bin/other", bundleID: nil, nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [other], safetyRules: defaultSafety(),
        loadHistory: busyCPU(99), topCPUProcess: other))
    check(out.isEmpty, "硬边界：非当前用户的进程不动")
}

// MARK: - 稳定性

private func testSortedByPid() {
    let p1 = makeProcess(pid: 300, name: "B", nice: 0)
    let p2 = makeProcess(pid: 100, name: "A", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [p1, p2], safetyRules: defaultSafety(),
        loadHistory: busyCPU(), topCPUProcess: p1))
    check(out.map(\.pid) == out.map(\.pid).sorted(), "结果按 pid 升序返回")
}

private func testDeterministic() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let input = SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadHistory: busyCPU(), topCPUProcess: hog)
    let a = SchedulingEngine.decide(input)
    let b = SchedulingEngine.decide(input)
    check(a == b, "同样的输入给出同样的输出")
}

// MARK: - 入口

@main
struct TestEntry {
    static func main() {
        testUserRuleMatching()
        testUserRuleSpecificity()
        testUserRuleDisabled()
        testUserRuleEmptyPattern()
        testLowersOnly()
        testSingleSpikeDoesNotTrigger()
        testSafetyCPURequiresSustainedLoad()
        testSafetyNoTrigger()
        testSafetyMemorySustained()
        testSafetyDepthLimit()
        testSafetyCountLimit()
        testRoundBudgetSharedAcrossLayers()
        testSafetyLoadAverage()
        testUserBeatsSafety()
        testUserRuleClaimsEvenWithoutAction()
        testSafetyBeatsSmart()
        testSmartLayer()
        testForegroundProtection()
        testForegroundProtectionDoesNotBlockUserRule()
        testRestoreWhenIdle()
        testNoRestoreBeforeSustainedIdle()
        testRestoreSkippedWhileCPUBusy()
        testRestoreSkipsUserClaimed()
        testRestoreOnlyForAutomaticAdjustments()
        testRestoreRespectsRoundBudget()
        testRestoreSkipsCurrentMemoryTarget()
        testRestoreRespectsHardBoundary()
        testUnknownMetricsBlockAutomaticActions()
        testEmptyHistoryDoesNothingAutomatically()
        testPidOneNeverTouched()
        testProtectedAppNeverTouched()
        testProtectedPathPrefixNeverTouched()
        testOtherUsersNeverTouched()
        testSortedByPid()
        testDeterministic()

        print("")
        if failed == 0 {
            print("OK: \(passed) 项断言全部通过")
            exit(0)
        } else {
            print("FAIL: \(failed) 项失败 / 共 \(passed + failed) 项")
            exit(1)
        }
    }
}
