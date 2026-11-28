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
//    - 用户规则命中并给出目标值；
//    - 用户规则之间按「具体性」取胜（bundle id > 路径 > 进程名）；
//    - 只降不升 / 允许升降两种语义；
//    - 安全规则越线才动，且降幅 / 数量受上限约束；
//    - 用户规则压过安全规则；
//    - 智能层在前两层都沉默时才生效；
//    - 前台应用保护；
//    - 系统进程与受保护应用谁都不能动（硬边界）。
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

// MARK: - 安全规则层

private func testSafetyCPUTrigger() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        cpuPercent: 95, cpuCoreCount: 8, topCPUProcess: hog))
    check(out.count == 1, "安全规则：CPU 95% 越过 85% 阈值，降权最占 CPU 的进程")
    check(out.first?.source == .safetyRule, "安全规则：来源标记正确")
    check(out.first?.targetNice == 1, "安全规则：降一档（0 → +1）")
}

private func testSafetyNoTrigger() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        cpuPercent: 50, cpuCoreCount: 8, topCPUProcess: hog))
    check(out.isEmpty, "安全规则：CPU 没越线就不动")
}

private func testSafetyDepthLimit() {
    // 降幅上限是相对**基准值**算的：基准 = 该进程第一次被改动前的 nice。
    // 没有基准时用当前值当基准 —— 相当于「第一次就改」，上限只约束这一轮。
    let safety = safetyReplacing(.limitLoweringDepth, enabled: true, threshold: 2, in: defaultSafety())
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: safety,
        cpuPercent: 95, cpuCoreCount: 8, topCPUProcess: hog))
    check(out.first?.targetNice == 1,
          "降幅上限：没有基准时按当前值当基准，一轮只降一档")

    // 有基准（之前已经降到 5）时，上限 2 意味着最深只能到 7。
    let deep = makeProcess(pid: 200, name: "Hog", nice: 5)
    let out2 = SchedulingEngine.decide(SchedulingInput(
        processes: [deep], safetyRules: safety,
        cpuPercent: 95, cpuCoreCount: 8, topCPUProcess: hog,
        baselines: [200: 5]))
    check(out2.first?.targetNice == 6,
          "降幅上限：相对基准 5 最多降 2 档，本轮降到 6")

    // 基准是 0、上限 2、当前已经是 2：不能再降。
    let atLimit = makeProcess(pid: 200, name: "Hog", nice: 2)
    let out3 = SchedulingEngine.decide(SchedulingInput(
        processes: [atLimit], safetyRules: safety,
        cpuPercent: 95, cpuCoreCount: 8, topCPUProcess: atLimit,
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
        cpuPercent: 95, memoryPercent: 95, cpuCoreCount: 8,
        topCPUProcess: hog1, topMemoryProcess: hog2))
    check(out.count == 1, "安全规则：单次改动数量上限生效（只动 1 个）")
    check(out.first?.pid == 200, "安全规则：名额先给 CPU 榜首")
}

private func testSafetyLoadAverage() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let busy = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadAverage: 9, cpuCoreCount: 8, topCPUProcess: hog))
    check(!busy.isEmpty, "安全规则：负载 9 超过 8 核 × 1 倍阈值，降权")

    let idle = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        loadAverage: 3, cpuCoreCount: 8, topCPUProcess: hog))
    check(idle.isEmpty, "安全规则：负载不高时不降权")
}

// MARK: - 优先级

private func testUserBeatsSafety() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let userRule = SchedulingRule(name: "用户指定 15", match: .processName,
                                  pattern: "Hog", targetNice: 15)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], userRules: [userRule], safetyRules: defaultSafety(),
        cpuPercent: 95, memoryPercent: 95, cpuCoreCount: 8,
        topCPUProcess: hog, topMemoryProcess: hog))
    check(out.count == 1, "优先级：同一个进程只产生一个决定")
    check(out.first?.source == .userRule, "优先级：用户规则压过安全规则")
    check(out.first?.targetNice == 15, "优先级：用户规则的目标值被采用（不被安全规则拽回）")
}

private func testSafetyBeatsSmart() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        cpuPercent: 95, memoryPercent: 95, cpuCoreCount: 8,
        topCPUProcess: hog, topMemoryProcess: hog))
    check(out.count == 1, "优先级：安全规则命中后智能层不再叠加")
    check(out.first?.targetNice == 1, "优先级：安全规则只降一档")
}

private func testSmartLayer() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    // 关掉安全层的三条降权规则，只留保护与上限 —— 这样才看得到智能层。
    let safety = defaultSafety().filter {
        $0.kind != .lowerTopCPUConsumer && $0.kind != .lowerTopMemoryConsumer
            && $0.kind != .lowerOnHighLoadAverage
    }
    let busy = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: safety,
        cpuPercent: 92, cpuCoreCount: 8, topCPUProcess: hog))
    check(busy.count == 1 && busy[0].source == .smartRule,
          "智能调度：整机忙且进程排第一时降权")

    let idle = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: safety,
        cpuPercent: 10, cpuCoreCount: 8, topCPUProcess: hog))
    check(idle.isEmpty, "智能调度：整机不忙时不动那个唯一在跑的进程")
}

// MARK: - 前台应用保护

private func testForegroundProtection() {
    let hog = makeProcess(pid: 200, name: "Hog", bundleID: "com.example.hog", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        cpuPercent: 95, cpuCoreCount: 8,
        foregroundBundleID: "com.example.hog", foregroundPID: 200,
        topCPUProcess: hog))
    check(out.isEmpty, "前台保护：前台应用不被自动降权")

    // 关掉保护规则后就能动它。
    let safety = safetyReplacing(.protectForegroundApp, enabled: false, threshold: 0, in: defaultSafety())
    let out2 = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], safetyRules: safety,
        cpuPercent: 95, cpuCoreCount: 8,
        foregroundPID: 200, topCPUProcess: hog))
    check(!out2.isEmpty, "前台保护：关掉该规则后前台应用可以被动")
}

private func testForegroundProtectionDoesNotBlockUserRule() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let rule = SchedulingRule(name: "用户指定", match: .processName,
                              pattern: "Hog", targetNice: 9)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [hog], userRules: [rule], safetyRules: defaultSafety(),
        cpuPercent: 95, cpuCoreCount: 8,
        foregroundPID: 200, topCPUProcess: hog))
    check(!out.isEmpty, "前台保护：只约束自动推导，不拦用户规则")
}

// MARK: - 硬边界

private func testPidOneNeverTouched() {
    let system = makeProcess(pid: 1, name: "launchd", uid: 0,
                             path: "/sbin/launchd", bundleID: nil, nice: 0)
    let rule = SchedulingRule(name: "乱来", match: .processName,
                              pattern: "launchd", targetNice: 10)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [system], userRules: [rule], safetyRules: defaultSafety(),
        cpuPercent: 99, cpuCoreCount: 8, topCPUProcess: system))
    check(out.isEmpty, "硬边界：pid 1 不动（用户规则也不行）")
}

private func testProtectedAppNeverTouched() {
    let system = makeProcess(pid: 300, name: "Finder", uid: 0,
                             path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder",
                             bundleID: "com.apple.finder", nice: 0)
    let rule = SchedulingRule(name: "乱来", match: .bundleIdentifier,
                              pattern: "com.apple.finder", targetNice: 10)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [system], userRules: [rule], safetyRules: defaultSafety(),
        cpuPercent: 99, cpuCoreCount: 8, topCPUProcess: system))
    check(out.isEmpty, "硬边界：受保护的系统应用不动")
}

private func testOtherUsersNeverTouched() {
    let other = makeProcess(pid: 400, name: "Other", uid: 0,
                            path: "/usr/bin/other", bundleID: nil, nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [other], safetyRules: defaultSafety(),
        cpuPercent: 99, cpuCoreCount: 8, topCPUProcess: other))
    check(out.isEmpty, "硬边界：非当前用户的进程不动")
}

// MARK: - 稳定性

private func testSortedByPid() {
    let p1 = makeProcess(pid: 300, name: "B", nice: 0)
    let p2 = makeProcess(pid: 100, name: "A", nice: 0)
    let out = SchedulingEngine.decide(SchedulingInput(
        processes: [p1, p2], safetyRules: defaultSafety(),
        cpuPercent: 95, cpuCoreCount: 8, topCPUProcess: p1))
    check(out.map(\.pid) == out.map(\.pid).sorted(), "结果按 pid 升序返回")
}

private func testDeterministic() {
    let hog = makeProcess(pid: 200, name: "Hog", nice: 0)
    let input = SchedulingInput(
        processes: [hog], safetyRules: defaultSafety(),
        cpuPercent: 95, cpuCoreCount: 8, topCPUProcess: hog)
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
        testSafetyCPUTrigger()
        testSafetyNoTrigger()
        testSafetyDepthLimit()
        testSafetyCountLimit()
        testSafetyLoadAverage()
        testUserBeatsSafety()
        testSafetyBeatsSmart()
        testSmartLayer()
        testForegroundProtection()
        testForegroundProtectionDoesNotBlockUserRule()
        testPidOneNeverTouched()
        testProtectedAppNeverTouched()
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
