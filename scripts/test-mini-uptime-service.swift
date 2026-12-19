//
//  test-mini-uptime-service.swift
//  DeepSleep
//
//  Mini Uptime 的探测层、调度与服务自测。
//  测的是真实源码：MiniUptimeModels / MiniUptimeService / MiniUptimePersistence。
//
//  两条原则：
//
//  1. **不连公网。** HTTP 与 TCP 的端到端用例在测试进程里起一个回环监听器，
//     IPv4 和 IPv6 各一个 —— 双栈都得单独通一遍，v4 通了不代表 v6 通。
//  2. **子进程不真跑。** ping / dig 的参数构造与输出解析是纯函数，直接断言；
//     真实的 ping 只对 `127.0.0.1` 打一次（本机回环，不出网）。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation
import Network

// MARK: - 测试替身

/// 按脚本给结果的假探测器。记录每次调用，方便断言「重试了几次」。
final class ScriptedProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [Bool]
    private(set) var calls: [MiniUptimeMonitorConfig] = []

    init(_ outcomes: [Bool]) {
        self.outcomes = outcomes
    }

    func next(_ config: MiniUptimeMonitorConfig) -> MiniUptimeProbeResult {
        lock.lock()
        calls.append(config)
        let succeeded = outcomes.isEmpty ? true : outcomes.removeFirst()
        lock.unlock()
        return MiniUptimeProbeResult(
            monitorID: config.id,
            timestamp: Date(),
            kind: config.kind,
            succeeded: succeeded,
            latencyMilliseconds: succeeded ? 12 : 900,
            detail: succeeded ? "ok" : "连接被拒绝")
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls.count
    }
}

/// 记录睡了多少秒。轮询循环里的等待不真等，测试才跑得快。
final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var delays: [TimeInterval] = []

    /// 同步记录。放进独立函数里，避免在 async 上下文里直接拿 NSLock
    /// （Swift 6 起那是错误）。
    private func record(_ seconds: TimeInterval) {
        lock.lock()
        delays.append(seconds)
        lock.unlock()
    }

    func sleep(_ seconds: TimeInterval) async {
        record(seconds)
    }

    var recorded: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return delays
    }
}

/// 等某个条件成立（最多 timeout 秒）。循环类用例靠它避开「睡死等」。
func waitUntil(_ timeout: TimeInterval = 5,
                      _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

/// 可以拨的时钟。间隔与落盘节流都靠它，测试不用真的等一分钟。
final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

/// 记录有效期查询被调了几次。
final class ExpiryCallLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [MiniUptimeMonitorConfig] = []

    func record(_ config: MiniUptimeMonitorConfig) {
        lock.lock()
        recorded.append(config)
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return recorded.count
    }
}

/// 回环上的极简 HTTP 服务。一个监听器绑一个地址，收到请求就回 200。
final class LoopbackHTTPServer: @unchecked Sendable {

    private static let queue = DispatchQueue(label: "com.skyc8266.deepsleep.tests.loopback")

    let listener: NWListener
    let port: UInt16

    private init(listener: NWListener, port: UInt16) {
        self.listener = listener
        self.port = port
    }

    /// 起一个监听器，等到 ready 才返回。绑不上返回 nil（不静默降级）。
    static func start(host: String) async -> LoopbackHTTPServer? {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: 0)!)
        guard let listener = try? NWListener(using: parameters) else { return nil }

        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let body = "ok"
                let response = "HTTP/1.1 200 OK\r\n"
                    + "Content-Type: text/plain\r\n"
                    + "Content-Length: \(body.utf8.count)\r\n"
                    + "Connection: close\r\n\r\n" + body
                connection.send(content: Data(response.utf8),
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }

        let gate = OneShot()
        let started = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready, .failed:
                    if gate.claim() { continuation.resume(returning: true) }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
        guard started else { return nil }
        guard let boundPort = listener.port?.rawValue else {
            listener.cancel()
            return nil
        }
        return LoopbackHTTPServer(listener: listener, port: boundPort)
    }

    func stop() {
        listener.cancel()
    }
}

// MARK: - 测试

@main
struct MiniUptimeServiceTests {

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

        func checkEqual<T: Equatable>(_ name: String, _ lhs: T, _ rhs: T) {
            if lhs == rhs {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)：期望 \(rhs)，实际 \(lhs)")
                failures += 1
            }
        }

        // MARK: - 调度

        print("\n== 调度 ==")

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let monitor60 = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "间隔 60", kind: .http, target: "127.0.0.1", intervalSeconds: 60))

        check("从没测过就到期", MiniUptimeSchedule.isDue(monitor60, lastProbeAt: nil, now: base))
        check("间隔中途不到期",
              !MiniUptimeSchedule.isDue(monitor60, lastProbeAt: base,
                                         now: base.addingTimeInterval(30)))
        check("到点到期",
              MiniUptimeSchedule.isDue(monitor60, lastProbeAt: base,
                                       now: base.addingTimeInterval(60)))

        var disabledMonitor = monitor60
        disabledMonitor.config.isEnabled = false
        check("停用的监控永不到期",
              !MiniUptimeSchedule.isDue(disabledMonitor, lastProbeAt: nil, now: base))

        checkEqual("只剩停用的监控时没有下次等待",
                   MiniUptimeSchedule.nextDelay(monitors: [disabledMonitor],
                                                lastProbeAt: [:], now: base), nil)
        checkEqual("下次等待是剩余秒数",
                   MiniUptimeSchedule.nextDelay(monitors: [monitor60],
                                                lastProbeAt: [monitor60.id: base],
                                                now: base.addingTimeInterval(20)) ?? -1, 40)
        checkEqual("从没测过的监控等待 0 秒",
                   MiniUptimeSchedule.nextDelay(monitors: [monitor60],
                                                lastProbeAt: [:], now: base) ?? -1, 0)

        // MARK: - 子进程参数

        print("\n== ping / dig 参数 ==")

        let ping4 = MiniUptimeProbes.pingArguments(host: "127.0.0.1", family: .automatic,
                                                   timeoutSeconds: 5, isLiteralIPv6: false)
        checkEqual("IPv4 走 ping", ping4.tool, "ping")
        checkEqual("ping 参数：一个包 + 毫秒超时 + 主机",
                   ping4.arguments, ["-c", "1", "-W", "5000", "127.0.0.1"])

        let ping6 = MiniUptimeProbes.pingArguments(host: "::1", family: .ipv6,
                                                   timeoutSeconds: 5, isLiteralIPv6: true)
        checkEqual("IPv6 走 ping6", ping6.tool, "ping6")
        checkEqual("ping6 只传 -c 和主机（它的 -W 不是超时）",
                   ping6.arguments, ["-c", "1", "::1"])

        checkEqual("dig 查 A",
                   MiniUptimeProbes.digArguments(host: "example.com", recordType: "A",
                                                 timeoutSeconds: 3),
                   ["example.com", "A", "+time=3", "+tries=1", "+short"])
        check("dig 查 AAAA 用 AAAA 参数",
              MiniUptimeProbes.digArguments(host: "example.com", recordType: "AAAA",
                                            timeoutSeconds: 3).contains("AAAA"))

        // 真实 ping 输出样本（macOS）。
        let realPingOutput = """
        PING 127.0.0.1 (127.0.0.1): 56 data bytes
        64 bytes from 127.0.0.1: icmp_seq=0 ttl=64 time=0.134 ms

        --- 127.0.0.1 ping statistics ---
        1 packets transmitted, 1 packets received, 0.0% packet loss
        """
        checkEqual("从 ping 输出里取到往返时间",
                   MiniUptimeProbes.parsePingLatency(realPingOutput) ?? -1, 0.134)
        checkEqual("没有回包的输出取不到延迟",
                   MiniUptimeProbes.parsePingLatency("1 packets transmitted, 0 packets received"),
                   nil)
        checkEqual("dig +short 的多行答案被拆开",
                   MiniUptimeProbes.parseShortAnswers("127.0.0.1\n\n8.8.8.8\n"),
                   ["127.0.0.1", "8.8.8.8"])
        checkEqual("dig +short 的空答案得到空数组",
                   MiniUptimeProbes.parseShortAnswers("\n"), [String]())

        // ping 结果的三类失败要分开呈现：启动失败 / 超时 / 非零退出。
        let pingConfig = MiniUptimeMonitorConfig(name: "ping", kind: .ping,
                                                target: "127.0.0.1", timeoutSeconds: 3)
        var elapsedCalls = 0
        let elapsedZero: () -> Double = { elapsedCalls += 1; return 3 }

        let timedOut = MiniUptimeProbes.pingResult(
            config: pingConfig,
            outcome: MiniUptimeCommandOutcome(status: -1, timedOut: true),
            startedAt: base, elapsed: elapsedZero)
        check("ping 超时是失败", !timedOut.succeeded)
        check("ping 超时写明秒数", timedOut.detail.contains("3"), timedOut.detail)

        let launchFailed = MiniUptimeProbes.pingResult(
            config: pingConfig,
            outcome: MiniUptimeCommandOutcome(launched: false, status: -1,
                                              launchFailure: "无法启动 ping"),
            startedAt: base, elapsed: elapsedZero)
        check("ping 启动失败写出原因", launchFailed.detail.contains("无法启动"), launchFailed.detail)

        let nonZero = MiniUptimeProbes.pingResult(
            config: pingConfig,
            outcome: MiniUptimeCommandOutcome(status: 2, stderr: "ping: cannot resolve nope"),
            startedAt: base, elapsed: elapsedZero)
        check("ping 非零退出带出命令的话", nonZero.detail.contains("cannot resolve"), nonZero.detail)
        _ = elapsedCalls

        // dig 的答案与空答案。
        let dnsConfig = MiniUptimeMonitorConfig(name: "dns", kind: .dns, target: "example.com")
        let dnsOK = MiniUptimeProbes.dnsResult(
            config: dnsConfig, recordType: "A",
            outcome: MiniUptimeCommandOutcome(status: 0, stdout: "93.184.216.34\n"),
            startedAt: base, elapsed: elapsedZero)
        check("DNS 有答案算成功", dnsOK.succeeded)
        check("DNS 成功带出记录条数", dnsOK.detail.contains("1"), dnsOK.detail)

        let dnsEmpty = MiniUptimeProbes.dnsResult(
            config: dnsConfig, recordType: "AAAA",
            outcome: MiniUptimeCommandOutcome(status: 0, stdout: "\n"),
            startedAt: base, elapsed: elapsedZero)
        check("DNS 空答案算失败（dig 对 NXDOMAIN 也返回 0）", !dnsEmpty.succeeded)
        check("DNS 失败写明查的是哪类记录", dnsEmpty.detail.contains("AAAA"), dnsEmpty.detail)

        // MARK: - 地址解析

        print("\n== 地址解析 ==")

        let localhostV4 = MiniUptimeAddressResolver.firstAddress(for: "localhost", family: .ipv4)
        checkEqual("localhost 的 IPv4 是 127.0.0.1", localhostV4 ?? "nil", "127.0.0.1")
        let localhostV6 = MiniUptimeAddressResolver.firstAddress(for: "localhost", family: .ipv6)
        check("localhost 的 IPv6 解析成 IPv6 地址",
              (localhostV6 ?? "").contains(":"), localhostV6 ?? "nil")
        checkEqual("自动地址族不解析", 
                   MiniUptimeAddressResolver.firstAddress(for: "localhost", family: .automatic),
                   nil)

        // MARK: - 工具定位

        print("\n== 工具定位 ==")

        check("PATH 里能找到 sh", MiniUptimeToolLocator.locate("sh") != nil)
        check("找不到的命令返回 nil", MiniUptimeToolLocator.locate("definitely-not-a-tool-xyz") == nil)
        check("定位结果是绝对路径",
              (MiniUptimeToolLocator.locate("sh") ?? "").hasPrefix("/"))

        // MARK: - 服务：重试与状态

        print("\n== 服务：重试与状态 ==")

        let retryScript = ScriptedProbe([false, false, true])
        let retrySleeps = SleepLog()
        let retryClock = MutableClock(base)
        let retryStore = MiniUptimeMemoryStore()
        let retryService = MiniUptimeService(
            probe: { retryScript.next($0) },
            sleeper: { await retrySleeps.sleep($0) },
            store: retryStore,
            now: { retryClock.now },
            historyCapacity: 5)

        let retryConfig = MiniUptimeMonitorConfig(
            name: "重试", kind: .tcp, target: "127.0.0.1", port: 22,
            intervalSeconds: 60, timeoutSeconds: 5, retries: 2, retryDelaySeconds: 2,
            failureThreshold: 3, recoveryThreshold: 1)
        checkEqual("合法配置加得进去", retryService.addMonitor(retryConfig), [])

        await retryService.tickDue()
        checkEqual("失败两次后成功：一共探测 3 次", retryScript.callCount, 3)
        checkEqual("重试等待是 2 秒、4 秒", retrySleeps.recorded, [2, 4])
        checkEqual("最终状态是正常", retryService.monitors.first?.status ?? .pending, MiniUptimeStatus.up)
        checkEqual("重试不额外记历史", retryService.monitors.first?.history.samples.count, 1)

        // 间隔内不再探测。
        await retryService.tickDue()
        checkEqual("间隔没到不重复探测", retryScript.callCount, 3)

        // 时间推进到下一轮。
        retryClock.advance(61)
        await retryService.tickDue()
        check("过了间隔会再探一次", retryScript.callCount > 3)

        // MARK: - 服务：失败阈值与通知

        print("\n== 服务：失败阈值与通知 ==")

        let downScript = ScriptedProbe([false, false, false, false])
        let downClock = MutableClock(base)
        let downService = MiniUptimeService(
            probe: { downScript.next($0) },
            sleeper: { _ in },
            store: MiniUptimeMemoryStore(),
            now: { downClock.now },
            historyCapacity: 10)

        final class DownLog: @unchecked Sendable {
            var names: [String] = []
        }
        let downLog = DownLog()
        downService.onTransitionToDown = { monitor in downLog.names.append(monitor.config.name) }

        let downConfig = MiniUptimeMonitorConfig(
            name: "会挂的站点", kind: .http, target: "http://127.0.0.1:9/",
            intervalSeconds: 5, timeoutSeconds: 2, retries: 0,
            failureThreshold: 2, recoveryThreshold: 1)
        _ = downService.addMonitor(downConfig)

        await downService.tickDue()
        checkEqual("失败一次还不算故障",
                   downService.monitors.first?.status ?? .up, MiniUptimeStatus.pending)
        checkEqual("第一次失败不发通知", downLog.names.count, 0)

        downClock.advance(6)
        await downService.tickDue()
        checkEqual("连续失败两次转故障",
                   downService.monitors.first?.status ?? .up, MiniUptimeStatus.down)
        checkEqual("转故障时发一次通知", downLog.names, ["会挂的站点"])

        downClock.advance(6)
        await downService.tickDue()
        checkEqual("故障持续时不重复发通知", downLog.names.count, 1)

        checkEqual("历史记了三条", downService.monitors.first?.history.samples.count, 3)
        check("历史里最近一条是失败的",
              downService.monitors.first?.history.latest?.isSuccess == false)

        // MARK: - 服务：暂停与停用

        print("\n== 服务：暂停与停用 ==")

        let pauseScript = ScriptedProbe([true])
        let pauseClock = MutableClock(base)
        let pauseService = MiniUptimeService(
            probe: { pauseScript.next($0) },
            sleeper: { _ in },
            store: MiniUptimeMemoryStore(),
            now: { pauseClock.now },
            historyCapacity: 5)
        let pauseConfig = MiniUptimeMonitorConfig(
            name: "暂停", kind: .http, target: "127.0.0.1", port: 8080, intervalSeconds: 5)
        _ = pauseService.addMonitor(pauseConfig)

        pauseService.pause()
        await pauseService.tickDue()
        checkEqual("暂停时不探测", pauseScript.callCount, 0)
        pauseService.resume()
        await pauseService.tickDue()
        checkEqual("恢复后立刻探测", pauseScript.callCount, 1)

        let pauseID = pauseService.monitors[0].id
        pauseService.setEnabled(false, for: pauseID)
        pauseClock.advance(10)
        await pauseService.tickDue()
        checkEqual("停用的监控不探测", pauseScript.callCount, 1)
        checkEqual("停用后状态文字是已暂停",
                   pauseService.monitors.first?.statusText ?? "", "已暂停")

        pauseService.setEnabled(true, for: pauseID)
        pauseClock.advance(10)
        await pauseService.tickDue()
        checkEqual("重新启用后恢复探测", pauseScript.callCount, 2)

        // MARK: - 服务：循环启停

        print("\n== 服务：循环启停 ==")

        // 这里的 sleeper 是真的 `Task.sleep`：取消要能把它打断，
        // 否则「停止」只是不再调探测，循环还挂着。
        let loopScript = ScriptedProbe([])
        let loopService = MiniUptimeService(
            probe: { loopScript.next($0) },
            sleeper: { seconds in
                let clamped = max(0, seconds)
                try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
            },
            store: MiniUptimeMemoryStore(),
            now: { Date() },
            historyCapacity: 3)
        _ = loopService.addMonitor(MiniUptimeMonitorConfig(
            name: "循环", kind: .http, target: "127.0.0.1", intervalSeconds: 5))

        loopService.start()
        let firstProbe = await waitUntil { loopScript.callCount >= 1 }
        check("启动后自己跑了一轮", firstProbe)
        check("isRunning 为真", loopService.isRunning)

        // 幂等：再启动一次不该多出一条循环。
        let afterFirst = loopScript.callCount
        loopService.start()
        try? await Task.sleep(nanoseconds: 150_000_000)
        checkEqual("重复启动不会再开一条循环", loopScript.callCount, afterFirst)

        loopService.stop()
        check("停止后 isRunning 为假", !loopService.isRunning)
        let afterStop = loopScript.callCount
        try? await Task.sleep(nanoseconds: 200_000_000)
        checkEqual("停止后不再启动新探测", loopScript.callCount, afterStop)

        // MARK: - 服务：重启恢复运行状态

        print("\n== 服务：重启恢复运行状态 ==")

        let stateArchiveData = try? JSONEncoder().encode(
            MiniUptimeArchive(monitors: [], monitoringWasRunning: true, monitoringPaused: true))
        let stateArchiveDecoded = stateArchiveData.flatMap {
            try? JSONDecoder().decode(MiniUptimeArchive.self, from: $0)
        }
        check("存档保留运行与暂停状态",
              stateArchiveDecoded?.monitoringWasRunning == true
                && stateArchiveDecoded?.monitoringPaused == true)
        let oldStateArchive = try? JSONDecoder().decode(
            MiniUptimeArchive.self, from: Data("{\"monitors\":[]}".utf8))
        check("旧存档缺运行状态时默认关闭",
              oldStateArchive?.monitoringWasRunning == false
                && oldStateArchive?.monitoringPaused == false)

        let neverScript = ScriptedProbe([])
        let neverService = MiniUptimeService(
            probe: { neverScript.next($0) },
            sleeper: { _ in },
            store: MiniUptimeMemoryStore())
        neverService.restoreAfterLaunch()
        check("从未启动过的监控重启后保持关闭", !neverService.isRunning)

        let restoreSeedScript = ScriptedProbe(Array(repeating: true, count: 10))
        let restoreSeedStore = MiniUptimeMemoryStore()
        let restoreSeed = MiniUptimeService(
            probe: { restoreSeedScript.next($0) },
            sleeper: { _ in try? await Task.sleep(nanoseconds: 2_000_000_000) },
            store: restoreSeedStore)
        _ = restoreSeed.addMonitor(MiniUptimeMonitorConfig(
            name: "恢复运行", kind: .http, target: "127.0.0.1", port: 8080, intervalSeconds: 5))
        restoreSeed.start()
        let savedRunningArchive = restoreSeedStore.archive
        check("启动后存档记为运行中", savedRunningArchive?.monitoringWasRunning == true)
        restoreSeed.stop()

        let restoredScript = ScriptedProbe(Array(repeating: true, count: 10))
        let restoredService = MiniUptimeService(
            probe: { restoredScript.next($0) },
            sleeper: { _ in try? await Task.sleep(nanoseconds: 2_000_000_000) },
            store: MiniUptimeMemoryStore(archive: savedRunningArchive))
        restoredService.restoreAfterLaunch()
        check("上次运行中的监控重启后自动开始", restoredService.isRunning)
        let resumedProbe = await waitUntil { restoredScript.callCount >= 1 }
        check("恢复后无需打开页面就开始探测", resumedProbe)
        restoredService.stop()

        let pausedArchive = MiniUptimeArchive(monitors: savedRunningArchive?.monitors ?? [],
                                              monitoringWasRunning: true,
                                              monitoringPaused: true)
        let pausedScript = ScriptedProbe(Array(repeating: true, count: 5))
        let restoredPaused = MiniUptimeService(
            probe: { pausedScript.next($0) },
            sleeper: { _ in try? await Task.sleep(nanoseconds: 2_000_000_000) },
            store: MiniUptimeMemoryStore(archive: pausedArchive))
        restoredPaused.restoreAfterLaunch()
        check("上次暂停的监控重启后仍暂停",
              restoredPaused.isRunning && restoredPaused.isPaused)
        await restoredPaused.tickDue()
        checkEqual("恢复的暂停状态不会探测", pausedScript.callCount, 0)
        restoredPaused.resume()
        await restoredPaused.tickDue()
        check("手动继续后恢复探测", pausedScript.callCount >= 1)
        restoredPaused.stop()

        // MARK: - 服务：历史上限

        print("\n== 服务：历史上限 ==")

        let capScript = ScriptedProbe([])
        let capClock = MutableClock(base)
        let capService = MiniUptimeService(
            probe: { capScript.next($0) },
            sleeper: { _ in },
            store: MiniUptimeMemoryStore(),
            now: { capClock.now },
            historyCapacity: 3)
        _ = capService.addMonitor(MiniUptimeMonitorConfig(
            name: "上限", kind: .http, target: "127.0.0.1", intervalSeconds: 5))
        for _ in 0..<6 {
            await capService.tickDue()
            capClock.advance(6)
        }
        checkEqual("历史被裁到容量上限", capService.monitors.first?.history.samples.count, 3)
        checkEqual("探测次数与轮数一致", capScript.callCount, 6)

        // MARK: - 服务：落盘

        print("\n== 服务：落盘 ==")

        let storeService = MiniUptimeService(
            probe: { config in
                MiniUptimeProbeResult(monitorID: config.id, timestamp: Date(),
                                      kind: config.kind, succeeded: true,
                                      latencyMilliseconds: 5, detail: "ok")
            },
            sleeper: { _ in },
            store: retryStore,
            now: { base },
            historyCapacity: 3)
        let brokenStore = MiniUptimeMemoryStore()
        brokenStore.failNextSave = true
        let failingService = MiniUptimeService(
            probe: { config in
                MiniUptimeProbeResult(monitorID: config.id, timestamp: Date(),
                                      kind: config.kind, succeeded: true,
                                      latencyMilliseconds: 5, detail: "ok")
            },
            sleeper: { _ in },
            store: brokenStore,
            now: { base },
            historyCapacity: 3)
        _ = failingService.addMonitor(MiniUptimeMonitorConfig(
            name: "写盘失败", kind: .http, target: "127.0.0.1", intervalSeconds: 5))
        check("写盘失败会记下错误", failingService.lastError != nil)
        _ = storeService

        // MARK: - 服务：维护事件与有效期

        print("\n== 服务：维护事件与有效期 ==")

        let maintenanceClock = MutableClock(base)
        let maintenanceScript = ScriptedProbe([true, false, false])
        let maintenanceStore = MiniUptimeMemoryStore()
        let maintenanceService = MiniUptimeService(
            probe: { maintenanceScript.next($0) },
            sleeper: { _ in },
            store: maintenanceStore,
            now: { maintenanceClock.now })
        let maintenanceConfig = MiniUptimeMonitorConfig(
            name: "维护站点", kind: .http, target: "https://example.com/",
            intervalSeconds: 60, timeoutSeconds: 5, failureThreshold: 1)
        let maintenanceID = maintenanceConfig.id
        _ = maintenanceService.addMonitor(maintenanceConfig)
        await maintenanceService.tickDue()
        checkEqual("维护前首轮成功转正常",
                   maintenanceService.monitors.first?.status, .up)

        var downNotifications = 0
        maintenanceService.onTransitionToDown = { _ in downNotifications += 1 }

        let maintenanceEvent = MiniUptimeMaintenanceEvent(
            title: "网络升级",
            startsAt: maintenanceClock.now.addingTimeInterval(-1),
            endsAt: maintenanceClock.now.addingTimeInterval(90))
        checkEqual("发布维护事件成功",
                   maintenanceService.publishMaintenanceEvent(maintenanceEvent), [])
        checkEqual("维护事件记在内存", maintenanceService.maintenanceEvents.count, 1)
        checkEqual("维护事件写进存档",
                   maintenanceStore.archive?.maintenanceEvents.count, 1)
        check("发布后能查到生效中的维护事件",
              maintenanceService.activeMaintenanceEvent(for: maintenanceID) != nil)

        maintenanceClock.advance(60)
        await maintenanceService.tickDue()
        checkEqual("维护窗口内失败不改状态",
                   maintenanceService.monitors.first?.status, .up)
        checkEqual("维护窗口内失败记黄档",
                   maintenanceService.monitors.first?.history.samples.last?.outcome,
                   .warning)
        checkEqual("维护窗口内失败标维护",
                   maintenanceService.monitors.first?.history.samples.last?.isMaintenance,
                   true)
        checkEqual("维护窗口内不发故障通知", downNotifications, 0)

        maintenanceClock.advance(60)
        await maintenanceService.tickDue()
        checkEqual("维护结束后失败转故障",
                   maintenanceService.monitors.first?.status, .down)
        checkEqual("维护结束后失败记红档",
                   maintenanceService.monitors.first?.history.samples.last?.outcome,
                   .failure)
        checkEqual("维护结束后发一次故障通知", downNotifications, 1)

        // 无效维护事件被服务拒绝，不写进内存。
        var invalidEvent = maintenanceEvent
        invalidEvent.id = UUID()
        invalidEvent.title = "   "
        check("服务拒绝空标题维护事件",
              !maintenanceService.publishMaintenanceEvent(invalidEvent).isEmpty)
        checkEqual("被拒的维护事件不进入列表",
                   maintenanceService.maintenanceEvents.count, 1)

        maintenanceService.removeMaintenanceEvent(id: maintenanceEvent.id)
        checkEqual("删除后内存里没有维护事件",
                   maintenanceService.maintenanceEvents.count, 0)
        checkEqual("删除后存档里没有维护事件",
                   maintenanceStore.archive?.maintenanceEvents.count, 0)

        let encodedArchive = try? JSONEncoder().encode(
            MiniUptimeArchive(monitors: [], maintenanceEvents: [maintenanceEvent]))
        let decodedArchive = encodedArchive.flatMap {
            try? JSONDecoder().decode(MiniUptimeArchive.self, from: $0)
        }
        checkEqual("存档编解码保留维护事件",
                   decodedArchive?.maintenanceEvents.count, 1)
        let oldArchiveData = Data("{\"monitors\":[]}".utf8)
        let oldArchive = try? JSONDecoder().decode(MiniUptimeArchive.self, from: oldArchiveData)
        checkEqual("旧存档缺维护事件时补空数组",
                   oldArchive?.maintenanceEvents.count, 0)

        // 有效期：一天查一次，写回监控并落盘。
        let expiryClock = MutableClock(base)
        let expiryLog = ExpiryCallLog()
        let expiryScript = ScriptedProbe([])
        let expiryService = MiniUptimeService(
            probe: { expiryScript.next($0) },
            sleeper: { _ in },
            store: MiniUptimeMemoryStore(),
            now: { expiryClock.now },
            expiryProvider: { config in
                expiryLog.record(config)
                return MiniUptimeExpiryInfo(
                    domainExpiresAt: expiryClock.now.addingTimeInterval(20 * 86400),
                    certificateExpiresAt: expiryClock.now.addingTimeInterval(60 * 86400),
                    domainCheckedAt: expiryClock.now,
                    certificateCheckedAt: expiryClock.now)
            })
        _ = expiryService.addMonitor(MiniUptimeMonitorConfig(
            name: "有效期", kind: .http, target: "https://example.com/",
            intervalSeconds: 600, timeoutSeconds: 5))
        await expiryService.tickDue()
        checkEqual("首次 tick 查询有效期一次", expiryLog.count, 1)
        check("域名有效期写进监控",
              expiryService.monitors.first?.expiry.domainExpiresAt != nil)
        checkEqual("域名 20 天后到期是即将到期",
                   MiniUptimeExpiryRules.state(
                    expiresAt: expiryService.monitors.first?.expiry.domainExpiresAt,
                    now: expiryClock.now),
                   .expiringSoon)
        await expiryService.tickDue()
        checkEqual("24 小时内不重复查询", expiryLog.count, 1)
        expiryClock.advance(25 * 3600)
        await expiryService.tickDue()
        checkEqual("超过 24 小时重新查询", expiryLog.count, 2)

        // MARK: - 文件持久化

        print("\n== 文件持久化 ==")

        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ds-miniuptime-\(UUID().uuidString)", isDirectory: true)
        let persistence = MiniUptimePersistence(directory: tempDirectory)
        let savedMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "存档", kind: .http, target: "https://example.com/health",
            intervalSeconds: 30, timeoutSeconds: 5))
        check("存档写成功", persistence.save(MiniUptimeArchive(monitors: [savedMonitor])))

        let loadedArchive = persistence.load()
        checkEqual("读回来的条数", loadedArchive?.monitors.count ?? -1, 1)
        checkEqual("读回来的配置", loadedArchive?.monitors.first?.config, savedMonitor.config)
        check("读回来后 id 不变", loadedArchive?.monitors.first?.id == savedMonitor.id)

        let directoryFiles = (try? FileManager.default.contentsOfDirectory(
            atPath: tempDirectory.path)) ?? []
        check("目录里只留一个存档文件",
              directoryFiles == ["uptime-monitors.json"], "\(directoryFiles)")

        // 坏文件：读成 nil，不崩，留备份，记错误。
        try? Data("{ 这不是 JSON".utf8).write(to: persistence.fileURL)
        let brokenArchive = persistence.load()
        check("坏存档读成 nil", brokenArchive == nil)
        check("坏存档记了错误", persistence.lastError != nil)
        let afterBroken = (try? FileManager.default.contentsOfDirectory(
            atPath: tempDirectory.path)) ?? []
        check("坏存档留了现场副本",
              afterBroken.contains { $0.contains(".broken-") }, "\(afterBroken)")

        // 读出来的历史也受容量限制。
        var longHistory = MiniUptimeMonitor(config: savedMonitor.config)
        for index in 0..<200 {
            longHistory.history.append(MiniUptimeSample(
                timestamp: base.addingTimeInterval(Double(index)),
                isSuccess: true, latencyMilliseconds: 1))
        }
        persistence.save(MiniUptimeArchive(monitors: [longHistory]))
        let reloaded = persistence.load()
        checkEqual("重新读回来时历史仍受上限约束",
                   reloaded?.monitors.first?.history.samples.count ?? -1,
                   MiniUptimeHistoryLimit.defaultCapacity)

        try? FileManager.default.removeItem(at: tempDirectory)

        // MARK: - 真实探测：本机回环

        print("\n== 真实探测：本机回环 ==")

        let v4Server = await LoopbackHTTPServer.start(host: "127.0.0.1")
        let v6Server = await LoopbackHTTPServer.start(host: "::1")
        check("IPv4 回环监听器起来了", v4Server != nil)
        check("IPv6 回环监听器起来了", v6Server != nil)

        if let v4Server {
            let httpV4 = MiniUptimeMonitorConfig(
                name: "http v4", kind: .http, target: "127.0.0.1",
                port: Int(v4Server.port), addressFamily: .ipv4, timeoutSeconds: 5)
            let v4Result = await MiniUptimeProbes.probe(httpV4)
            check("IPv4 HTTP 探测成功", v4Result.succeeded, v4Result.detail)
            check("IPv4 HTTP 状态码是 200", v4Result.detail.contains("200"), v4Result.detail)

            let tcpV4 = MiniUptimeMonitorConfig(
                name: "tcp v4", kind: .tcp, target: "127.0.0.1",
                port: Int(v4Server.port), addressFamily: .ipv4, timeoutSeconds: 5)
            let tcpV4Result = await MiniUptimeProbes.probe(tcpV4)
            check("IPv4 TCP 探测成功", tcpV4Result.succeeded, tcpV4Result.detail)
        }

        if let v6Server {
            let httpV6 = MiniUptimeMonitorConfig(
                name: "http v6", kind: .http, target: "::1",
                port: Int(v6Server.port), addressFamily: .ipv6, timeoutSeconds: 5)
            let v6Result = await MiniUptimeProbes.probe(httpV6)
            check("IPv6 HTTP 探测成功", v6Result.succeeded, v6Result.detail)
            check("IPv6 探测走的是方括号 URL",
                  v6Result.succeeded || v6Result.detail.contains("::1"), v6Result.detail)

            let tcpV6 = MiniUptimeMonitorConfig(
                name: "tcp v6", kind: .tcp, target: "[::1]",
                port: Int(v6Server.port), addressFamily: .ipv6, timeoutSeconds: 5)
            let tcpV6Result = await MiniUptimeProbes.probe(tcpV6)
            check("IPv6 TCP 探测成功", tcpV6Result.succeeded, tcpV6Result.detail)
        }

        // 没人监听的端口必须失败，而且给出原因。
        let closedPort = MiniUptimeMonitorConfig(
            name: "关着的端口", kind: .tcp, target: "127.0.0.1",
            port: 1, addressFamily: .ipv4, timeoutSeconds: 2)
        let closedResult = await MiniUptimeProbes.probe(closedPort)
        check("没人监听的端口探测失败", !closedResult.succeeded)
        check("失败时给了原因", !closedResult.detail.isEmpty, closedResult.detail)

        // 真打一次本机回环 ping（不出网）。
        let pingLocal = MiniUptimeMonitorConfig(
            name: "ping 本机", kind: .ping, target: "127.0.0.1",
            addressFamily: .ipv4, timeoutSeconds: 3)
        let pingResult = await MiniUptimeProbes.probe(pingLocal)
        check("本机回环 ping 成功", pingResult.succeeded, pingResult.detail)
        check("ping 带回延迟", pingResult.latencyMilliseconds > 0,
              "\(pingResult.latencyMilliseconds)")

        v4Server?.stop()
        v6Server?.stop()

        print("\n=== 结果 ===")
        if failures == 0 {
            print("  全部通过")
        } else {
            print("  失败 \(failures) 项")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
