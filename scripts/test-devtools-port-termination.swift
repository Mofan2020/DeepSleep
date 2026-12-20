//
//  test-devtools-port-termination.swift
//  Deep Sleep 回归测试
//
//  端口占用强制退出流程（DevPortTermination.swift）：
//  5 秒普通退出窗口、到期后才 SIGKILL、部分进程先退出、强制退出被拒绝、
//  SIGKILL 后仍存活、进度阶段与界面入口的源码护栏。
//
//  运行：
//  swiftc -parse-as-library Shared/L10n.swift \
//         DeepSleep/Core/DevPortTermination.swift \
//         scripts/test-devtools-port-termination.swift -o /tmp/t_portkill && /tmp/t_portkill
//

import Foundation

final class FakePortWorld {
    var alive: Set<Int32>
    var now = Date(timeIntervalSince1970: 1_000)
    var normalSignals: [(pid: Int32, at: Date)] = []
    var forceCalls: [(pids: [Int32], at: Date)] = []
    var exitAfter: [Int32: TimeInterval] = [:]
    var ignoreNormal: Set<Int32> = []
    var refused: [Int32: String] = [:]
    var failed: [Int32: String] = [:]
    var forceLeavesAlive: Set<Int32> = []
    var normalSignalFails: Set<Int32> = []

    init(alive: [Int32]) {
        self.alive = Set(alive)
    }
    var driver: DevPortTerminationDriver {
        DevPortTerminationDriver(
            sendNormalExit: { [weak self] pid in
                guard let self else { return false }
                self.normalSignals.append((pid, self.now))
                return !self.normalSignalFails.contains(pid)
            },
            isAlive: { [weak self] pid in
                guard let self else { return false }
                if let exitAfter = self.exitAfter[pid],
                   self.now.timeIntervalSince1970 - 1_000 >= exitAfter {
                    self.alive.remove(pid)
                }
                return self.alive.contains(pid)
            },
            forceKill: { [weak self] pids in
                guard let self else { return DevPortForceKillReport() }
                self.forceCalls.append((pids, self.now))
                var report = DevPortForceKillReport()
                for pid in pids {
                    if let reason = self.refused[pid] {
                        report.refused[pid] = reason
                        continue
                    }
                    if let reason = self.failed[pid] {
                        report.failed[pid] = reason
                        continue
                    }
                    report.killed.append(pid)
                    if !self.forceLeavesAlive.contains(pid) {
                        self.alive.remove(pid)
                    }
                }
                return report
            },
            sleep: { [weak self] seconds in
                self?.now = (self?.now ?? Date()).addingTimeInterval(seconds)
            },
            now: { [weak self] in self?.now ?? Date() }
        )
    }
}

@main
struct PortTerminationTests {

    @MainActor
    static func main() async {
        var failures = 0

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
                failures += 1
            }
        }

        func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
            check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
        }

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        func source(_ path: String) -> String {
            (try? String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)) ?? ""
        }

        // ------------------------------------------------------------ 数据模型
        print("== 端口占用模型 ==")
        let dupOccupants = [
            DevPortOccupant(pid: 100, name: "nginx", user: "mofan", port: 80),
            DevPortOccupant(pid: 100, name: "nginx", user: "mofan", port: 80),
            DevPortOccupant(pid: 101, name: "nginx", user: "mofan", port: 80)
        ]
        let conflict = DevPortConflict(port: 80, occupants: dupOccupants)
        checkEqual("同一 PID 的重复条目去重", 2, conflict.occupants.count)
        checkEqual("pids 去重并保留顺序", [100, 101], conflict.pids)
        checkEqual("单个占用者描述", "nginx (PID 100, mofan)",
                   DevPortConflict(port: 80, occupants: [dupOccupants[0]]).details)
        check("多个占用者描述包含数量和首个进程",
              conflict.details.contains("nginx (PID 100, mofan)") && conflict.details.contains("2"),
              conflict.details)
        checkEqual("进程描述格式", "WeChat (PID 42, mofan)",
                   DevPortOccupant(pid: 42, name: "WeChat", user: "mofan", port: 80).summary)
        checkEqual("冲突 id 由端口和进程号组成", "80:100,101", conflict.id)
        checkEqual("默认普通退出窗口是 5 秒", 5, DevPortTerminationRunner.normalGraceSeconds)
        let emptyOutcome = DevPortTerminationOutcome(normalExited: [], forcedKilled: [], failed: [:])
        check("没有失败进程算成功", emptyOutcome.succeeded)
        check("失败列表非空算失败",
              !DevPortTerminationOutcome(normalExited: [], forcedKilled: [], failed: [1: "x"]).succeeded)

        // ---------------------------------------------------- 普通退出阶段内退出
        print("\n== 普通退出阶段 ==")
        do {
            let world = FakePortWorld(alive: [301])
            world.exitAfter = [301: 1.2]
            var events: [DevPortTerminationProgress] = []
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 8080, occupants: [
                DevPortOccupant(pid: 301, name: "python3", user: "mofan", port: 8080)
            ])) { events.append($0) }

            check("1.2 秒自行退出时成功", outcome.succeeded)
            checkEqual("记为普通退出", [301], outcome.normalExited)
            checkEqual("没有进入强制退出", [], outcome.forcedKilled)
            checkEqual("没有调用强制退出", 0, world.forceCalls.count)
            checkEqual("发送过一次 SIGTERM", [301], world.normalSignals.map(\.pid))
            check("在 5 秒之前结束",
                  world.now.timeIntervalSince1970 - 1_000 < 5,
                  "now=\(world.now.timeIntervalSince1970 - 1_000)")
            check("首条进度从 0 开始", events.first?.progress == 0)
            check("最终进度是 finished / 1", events.last?.phase == .finished && events.last?.progress == 1)
            check("普通阶段包含部分进度",
                  events.contains { $0.phase == .normalExit && $0.progress > 0 && $0.progress < 1 })
            let normalEvents = events.filter { $0.phase == .normalExit }
            check("普通阶段进度单调不减",
                  zip(normalEvents, normalEvents.dropFirst()).allSatisfy { $0.progress <= $1.progress })
            check("普通阶段剩余秒数单调不增",
                  zip(normalEvents, normalEvents.dropFirst()).allSatisfy { $0.normalRemaining >= $1.normalRemaining })
            check("普通阶段剩余秒数不低于 0", normalEvents.allSatisfy { $0.normalRemaining >= 0 })
        }

        // -------------------------------------------------------- 5 秒后强制退出
        print("\n== 5 秒后强制退出 ==")
        do {
            let world = FakePortWorld(alive: [401])
            world.ignoreNormal = [401]
            var events: [DevPortTerminationProgress] = []
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 443, occupants: [
                DevPortOccupant(pid: 401, name: "socat", user: "mofan", port: 443)
            ])) { events.append($0) }

            check("强制退出后算成功", outcome.succeeded)
            checkEqual("没有普通退出成功的进程", [], outcome.normalExited)
            checkEqual("记为强制退出", [401], outcome.forcedKilled)
            checkEqual("调用一次强制退出", 1, world.forceCalls.count)
            checkEqual("强制退出目标只有存活进程", [401], world.forceCalls.first?.pids ?? [])
            let forceOffset = (world.forceCalls.first?.at.timeIntervalSince1970 ?? 0) - 1_000
            check("不早于 5 秒才强制退出", forceOffset >= 5, "\(forceOffset)")
            check("恰好等到 5 秒附近（不超过 5.2 秒）", forceOffset <= 5.2, "\(forceOffset)")
            checkEqual("发送过一次 SIGTERM", 1, world.normalSignals.count)
            check("出现 forceKill 进度阶段",
                  events.contains { $0.phase == .forceKill })
            check("出现 finished 进度阶段",
                  events.contains { $0.phase == .finished && $0.progress == 1 })
            let normalProgress = events.filter { $0.phase == .normalExit }.map(\.progress)
            check("强制退出前普通阶段进度到过 1", normalProgress.contains(1))
            check("普通阶段进度不超过 1", normalProgress.allSatisfy { $0 <= 1 && $0 >= 0 })
        }

        // ------------------------------------------------------ 部分正常 + 部分强制
        print("\n== 混合结果 ==")
        do {
            let world = FakePortWorld(alive: [501, 502, 503])
            world.exitAfter = [501: 0.8, 503: 2.0]
            world.ignoreNormal = [502]
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 9000, occupants: [
                DevPortOccupant(pid: 501, name: "a", user: "mofan", port: 9000),
                DevPortOccupant(pid: 502, name: "b", user: "mofan", port: 9000),
                DevPortOccupant(pid: 503, name: "c", user: "mofan", port: 9000)
            ])) { _ in }

            check("混合结果整体成功", outcome.succeeded)
            checkEqual("先退出的记入普通退出", [501, 503], outcome.normalExited)
            checkEqual("仍在的只强制退出 502", [502], outcome.forcedKilled)
            checkEqual("强制退出只发送 502", [502], world.forceCalls.first?.pids ?? [])
        }

        // --------------------------------------------------------- 已退出 / 信号失败
        print("\n== 边界 ==")
        do {
            let world = FakePortWorld(alive: [])
            var events: [DevPortTerminationProgress] = []
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 81, occupants: [
                DevPortOccupant(pid: 601, name: "gone", user: "mofan", port: 81)
            ])) { events.append($0) }
            check("开始时已退出算成功", outcome.succeeded)
            checkEqual("视为普通退出", [601], outcome.normalExited)
            checkEqual("不给已退出进程发信号", 0, world.normalSignals.count)
            checkEqual("不调用强制退出", 0, world.forceCalls.count)
            check("已退出流程直接 finished", events.last?.phase == .finished)
        }
        do {
            let world = FakePortWorld(alive: [701])
            world.normalSignalFails = [701]
            world.exitAfter = [701: 0.5]
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 82, occupants: [
                DevPortOccupant(pid: 701, name: "p", user: "mofan", port: 82)
            ])) { _ in }
            check("SIGTERM 发送失败但进程已退出仍算成功", outcome.succeeded)
            checkEqual("强制退出没有被误触发", 0, world.forceCalls.count)
        }
        do {
            let conflictEmpty = DevPortConflict(port: 83, occupants: [])
            let world = FakePortWorld(alive: [])
            let runner = DevPortTerminationRunner(driver: world.driver)
            var events: [DevPortTerminationProgress] = []
            let outcome = await runner.run(conflictEmpty) { events.append($0) }
            check("没有占用者时不报错", outcome.succeeded)
            check("没有占用者时不发信号", world.normalSignals.isEmpty && world.forceCalls.isEmpty)
            check("没有占用者时也有最终进度", events.last?.phase == .finished)
        }

        // ---------------------------------------------------------- 强制退出失败
        print("\n== 强制退出失败 ==")
        do {
            let world = FakePortWorld(alive: [801])
            world.ignoreNormal = [801]
            world.refused = [801: "受保护的系统进程"]
            var events: [DevPortTerminationProgress] = []
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 8081, occupants: [
                DevPortOccupant(pid: 801, name: "systemd", user: "root", port: 8081)
            ])) { events.append($0) }
            check("被拒绝时不算成功", !outcome.succeeded)
            checkEqual("没有强制退出成功项", [], outcome.forcedKilled)
            checkEqual("保留拒绝原因", "受保护的系统进程", outcome.failed[801] ?? "")
            check("最终进度为 failed", events.last?.phase == .failed)
            check("被拒绝后不误报完成", events.last?.phase != .finished)
        }
        do {
            let world = FakePortWorld(alive: [811])
            world.ignoreNormal = [811]
            world.failed = [811: "EPERM"]
            let runner = DevPortTerminationRunner(driver: world.driver)
            let outcome = await runner.run(DevPortConflict(port: 8082, occupants: [
                DevPortOccupant(pid: 811, name: "p", user: "root", port: 8082)
            ])) { _ in }
            check("forceKill 报告 failed 时不算成功", !outcome.succeeded)
            checkEqual("保留 failed 原因", "EPERM", outcome.failed[811] ?? "")
        }
        do {
            let world = FakePortWorld(alive: [821])
            world.ignoreNormal = [821]
            world.forceLeavesAlive = [821]
            let runner = DevPortTerminationRunner(driver: world.driver)
            let before = world.now
            let outcome = await runner.run(DevPortConflict(port: 8083, occupants: [
                DevPortOccupant(pid: 821, name: "stuck", user: "mofan", port: 8083)
            ])) { _ in }
            check("SIGKILL 后仍存活判失败", !outcome.succeeded)
            checkEqual("错误原因是 SIGKILL 后仍在运行",
                       L10n.t("发送 SIGKILL 后进程仍在运行"), outcome.failed[821] ?? "")
            let elapsed = world.now.timeIntervalSince(before)
            check("等待到强制退出超时（5 + 1.5 秒）",
                  elapsed >= 6.4 && elapsed <= 6.7, "\(elapsed)")
        }

        // ------------------------------------------------------------ 源码护栏
        print("\n== 源码护栏 ==")
        let core = source("DeepSleep/Core/DevPortTermination.swift")
        let live = source("DeepSleep/Core/DevPortTerminationLive.swift")
        let views = source("DeepSleep/Views/DevPortConflictViews.swift")
        let devtoolsView = source("DeepSleep/Views/DevToolsView.swift")
        let service = source("DeepSleep/Core/DevToolsService.swift")

        check("核心默认 5 秒", core.contains("normalGraceSeconds: TimeInterval = 5"))
        check("核心先普通退出再强制退出", core.contains("phase: .forceKill") && core.contains("normalRemaining"))
        check("实时驱动先发 SIGTERM", live.contains("Darwin.kill(pid_t(pid), SIGTERM)"))
        check("强制退出走特权助手 SIGKILL",
              live.contains("ProcessStatsProvider.shared.kill") && live.contains("SIGKILL"))
        check("助手不可用时本地 SIGKILL 兜底", live.contains("localKill"))
        check("僵尸进程不算还活着",
              live.contains("info.kp_proc.p_stat != SZOMB") && live.contains("KERN_PROC_PID"))
        check("进度弹窗有进度条", views.contains("ProgressView(value: model.displayProgress, total: 1)"))
        check("进度弹窗有确认与取消按钮", views.contains("Button(L10n.t(\"取消\"), role: .cancel)")
              && views.contains("role: .destructive"))
        check("进度弹窗运行中不可误关", views.contains(".interactiveDismissDisabled(!model.isFinished)"))
        check("进度弹窗展示占用进程", views.contains("ForEach(model.conflict.occupants)"))
        check("成功后清理端口占用错误", views.contains("service.resolvePortConflict(conflict)"))
        check("服务页错误旁有强制退出按钮", devtoolsView.contains("DevPortConflictActionButton(conflict: conflict, service: service)"))
        let actionCount = devtoolsView.components(separatedBy: "DevPortConflictActionButton(").count - 1
        check("概览 / 服务 / Adminer 三处入口都在", actionCount >= 3, "\(actionCount)")
        check("服务保存结构化端口冲突", service.contains("portConflict: conflict"))
        check("端口占用检测返回结构化占用者", service.contains("occupyingOccupants(port:"))
        check("端口占用错误保留占用者",
              source("DeepSleep/Core/DevToolsModels.swift").contains("occupants: [DevPortOccupant] = []"))

        print(failures == 0 ? "\n全部通过" : "\n失败 \(failures) 项")
        exit(failures == 0 ? 0 : 1)
    }
}
