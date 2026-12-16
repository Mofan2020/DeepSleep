//
//  test-mini-uptime-models.swift
//  DeepSleep
//
//  Mini Uptime 的模型、校验与纯规则自测。
//  测的是真实源码 DeepSleep/Core/MiniUptimeModels.swift，不联网、不写盘。
//
//  为什么这层要单独测：状态判定写错的表现是「偶尔看起来正常」——
//  连续失败两次就报故障、恢复时抖一下又报故障，用户看到的是一次假告警，
//  而日志里每一行都写着成功。这类东西等出来不算数，只能断言。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation

@main
struct MiniUptimeModelsTests {

    static func main() {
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

        // MARK: - 表单校验

        print("\n== 表单校验 ==")

        let validHTTP = MiniUptimeMonitorConfig(
            name: "官网", kind: .http, target: "https://example.com/health")
        checkEqual("合法 HTTP 配置没有错误", MiniUptimeValidator.validate(validHTTP), [])
        check("合法 HTTP 配置通过校验", MiniUptimeValidator.isValid(validHTTP))

        var badInterval = validHTTP
        badInterval.intervalSeconds = 1
        check("间隔 1 秒被拒（下限 5）",
              MiniUptimeValidator.validate(badInterval).contains(.intervalOutOfRange))

        badInterval.intervalSeconds = 86401
        check("间隔 86401 秒被拒（上限 86400）",
              MiniUptimeValidator.validate(badInterval).contains(.intervalOutOfRange))

        var badTimeout = validHTTP
        badTimeout.timeoutSeconds = 60
        badTimeout.intervalSeconds = 60
        check("超时等于间隔被拒",
              MiniUptimeValidator.validate(badTimeout).contains(.timeoutNotShorterThanInterval))

        var badPort = validHTTP
        badPort.kind = .tcp
        badPort.target = "example.com"
        badPort.port = nil
        check("TCP 不带端口被拒",
              MiniUptimeValidator.validate(badPort).contains(.portRequired))

        badPort.port = 70000
        check("端口 70000 被拒",
              MiniUptimeValidator.validate(badPort).contains(.invalidPort))

        var injection = validHTTP
        injection.target = "example.com; rm -rf /"
        let injectionErrors = MiniUptimeValidator.validate(injection)
        check("目标里的 shell 元字符被拒",
              injectionErrors.contains(.targetContainsIllegalCharacters),
              "\(injectionErrors)")

        var emptyTarget = validHTTP
        emptyTarget.target = "   "
        check("空目标被拒",
              MiniUptimeValidator.validate(emptyTarget).contains(.emptyTarget))

        var emptyName = validHTTP
        emptyName.name = " "
        check("空名称被拒",
              MiniUptimeValidator.validate(emptyName).contains(.emptyName))

        var badPath = validHTTP
        badPath.path = "health"
        check("路径不以 / 开头被拒",
              MiniUptimeValidator.validate(badPath).contains(.invalidPath))

        // MARK: - IPv4 / IPv6 配置

        print("\n== IPv4 / IPv6 配置 ==")

        let v4 = MiniUptimeMonitorConfig(
            name: "本机 v4", kind: .http, target: "127.0.0.1", port: 8080,
            addressFamily: .ipv4)
        let v4Target = MiniUptimeTargetParser.parse(v4)
        checkEqual("IPv4 字面量解析出主机", v4Target?.host ?? "nil", "127.0.0.1")
        checkEqual("IPv4 字面量不算 IPv6", v4Target?.isLiteralIPv6 ?? true, false)
        checkEqual("IPv4 显式端口进 URL", v4Target?.urlString ?? "nil", "http://127.0.0.1:8080/")

        let v6 = MiniUptimeMonitorConfig(
            name: "本机 v6", kind: .http, target: "[::1]", port: 8080,
            addressFamily: .ipv6)
        let v6Target = MiniUptimeTargetParser.parse(v6)
        checkEqual("带方括号的 IPv6 去掉方括号", v6Target?.host ?? "nil", "::1")
        check("IPv6 字面量被标记", v6Target?.isLiteralIPv6 ?? false)
        checkEqual("IPv6 URL 重新加方括号",
                   v6Target?.urlString ?? "nil", "http://[::1]:8080/")

        let bareV6 = MiniUptimeMonitorConfig(
            name: "本机 v6 裸写", kind: .ping, target: "::1", addressFamily: .ipv6)
        checkEqual("裸写 IPv6 也能解析", MiniUptimeTargetParser.parse(bareV6)?.host ?? "nil", "::1")

        checkEqual("IPv6 地址族查 AAAA",
                   MiniUptimeAddressFamily.ipv6.dnsRecordType, "AAAA")
        checkEqual("自动地址族查 A",
                   MiniUptimeAddressFamily.automatic.dnsRecordType, "A")
        checkEqual("IPv4 给 URLSession 的协议号",
                   MiniUptimeAddressFamily.ipv4.internetProtocol ?? -1, 4)
        checkEqual("自动地址族不限制协议",
                   MiniUptimeAddressFamily.automatic.internetProtocol, nil)

        // MARK: - HTTP 目标解析

        print("\n== HTTP 目标解析 ==")

        let httpsTarget = MiniUptimeTargetParser.parse(validHTTP)
        checkEqual("https 默认端口 443", httpsTarget?.port ?? -1, 443)
        checkEqual("https 保留 scheme", httpsTarget?.scheme ?? "", "https")
        checkEqual("路径从 URL 里取", httpsTarget?.path ?? "", "/health")
        checkEqual("URL 不重复写默认端口",
                   httpsTarget?.urlString ?? "nil", "https://example.com/health")

        let hostOnly = MiniUptimeMonitorConfig(
            name: "主机名", kind: .http, target: "example.org", port: 8443, path: "/status")
        checkEqual("主机名 + 端口 + 路径拼成 URL",
                   MiniUptimeTargetParser.parse(hostOnly)?.urlString ?? "nil",
                   "http://example.org:8443/status")

        let ipv6InURL = MiniUptimeMonitorConfig(
            name: "v6 URL", kind: .http, target: "http://[::1]:9000/health")
        checkEqual("URL 里带 IPv6 与端口",
                   MiniUptimeTargetParser.parse(ipv6InURL)?.urlString ?? "nil",
                   "http://[::1]:9000/health")

        let badScheme = MiniUptimeMonitorConfig(
            name: "ftp", kind: .http, target: "ftp://example.com/")
        checkEqual("非 http(s) scheme 解析失败",
                   MiniUptimeTargetParser.parse(badScheme)?.urlString, nil)

        // MARK: - 状态转换

        print("\n== 状态转换 ==")

        var tracker = MiniUptimeTransition()
        checkEqual("初始是 pending", tracker.status, MiniUptimeStatus.pending)

        _ = tracker.record(success: true, failureThreshold: 3, recoveryThreshold: 1)
        checkEqual("首次成功转 up", tracker.status, MiniUptimeStatus.up)

        _ = tracker.record(success: false, failureThreshold: 3, recoveryThreshold: 1)
        checkEqual("失败一次还是 up", tracker.status, MiniUptimeStatus.up)
        _ = tracker.record(success: false, failureThreshold: 3, recoveryThreshold: 1)
        checkEqual("失败两次还是 up（阈值 3）", tracker.status, MiniUptimeStatus.up)
        _ = tracker.record(success: false, failureThreshold: 3, recoveryThreshold: 1)
        checkEqual("连续失败三次转 down", tracker.status, MiniUptimeStatus.down)
        checkEqual("连续失败计数为 3", tracker.consecutiveFailures, 3)

        _ = tracker.record(success: true, failureThreshold: 3, recoveryThreshold: 1)
        checkEqual("恢复阈值 1 时一次成功即恢复", tracker.status, MiniUptimeStatus.up)
        checkEqual("成功之后失败计数清零", tracker.consecutiveFailures, 0)

        // 恢复阈值 3：抖一次不宣布恢复。
        var slowRecovery = MiniUptimeTransition()
        _ = slowRecovery.record(success: false, failureThreshold: 1, recoveryThreshold: 3)
        checkEqual("阈值 1 时失败一次即 down", slowRecovery.status, MiniUptimeStatus.down)
        _ = slowRecovery.record(success: true, failureThreshold: 1, recoveryThreshold: 3)
        checkEqual("恢复阈值 3 时首次成功仍是 down", slowRecovery.status, MiniUptimeStatus.down)
        _ = slowRecovery.record(success: false, failureThreshold: 1, recoveryThreshold: 3)
        checkEqual("恢复途中再失败仍 down", slowRecovery.status, MiniUptimeStatus.down)
        _ = slowRecovery.record(success: true, failureThreshold: 1, recoveryThreshold: 3)
        _ = slowRecovery.record(success: true, failureThreshold: 1, recoveryThreshold: 3)
        checkEqual("连续成功两次仍不足恢复阈值", slowRecovery.status, MiniUptimeStatus.down)
        _ = slowRecovery.record(success: true, failureThreshold: 1, recoveryThreshold: 3)
        checkEqual("连续成功三次恢复", slowRecovery.status, MiniUptimeStatus.up)

        // pending 直接失败：阈值 2 时第一次失败不该报故障（刚添加就报错太吵）。
        var pendingFail = MiniUptimeTransition()
        _ = pendingFail.record(success: false, failureThreshold: 2, recoveryThreshold: 1)
        checkEqual("pending 首次失败仍是 pending", pendingFail.status, MiniUptimeStatus.pending)
        _ = pendingFail.record(success: false, failureThreshold: 2, recoveryThreshold: 1)
        checkEqual("pending 连续失败两次转 down", pendingFail.status, MiniUptimeStatus.down)

        // 阈值脏数据（0）按 1 处理，不因为配置错就不切换。
        var dirtyThreshold = MiniUptimeTransition()
        _ = dirtyThreshold.record(success: false, failureThreshold: 0, recoveryThreshold: 0)
        checkEqual("阈值 0 按 1 处理", dirtyThreshold.status, MiniUptimeStatus.down)

        var resetTracker = MiniUptimeTransition()
        _ = resetTracker.record(success: false, failureThreshold: 1, recoveryThreshold: 1)
        resetTracker.resetCounters()
        checkEqual("暂停复位不清状态", resetTracker.status, MiniUptimeStatus.down)
        checkEqual("暂停复位清连续失败", resetTracker.consecutiveFailures, 0)

        // MARK: - 重试边界

        print("\n== 重试边界 ==")

        checkEqual("重试 0 次只有 1 次尝试", MiniUptimeRetryPolicy.maxAttempts(retries: 0), 1)
        checkEqual("重试 3 次共 4 次尝试", MiniUptimeRetryPolicy.maxAttempts(retries: 3), 4)
        checkEqual("重试 5 次共 6 次尝试", MiniUptimeRetryPolicy.maxAttempts(retries: 5), 6)
        checkEqual("成功之后不再重试",
                   MiniUptimeRetryPolicy.shouldRetry(attempt: 1, succeeded: true, retries: 3),
                   false)
        checkEqual("第 1 次失败且还有重试",
                   MiniUptimeRetryPolicy.shouldRetry(attempt: 1, succeeded: false, retries: 1),
                   true)
        checkEqual("用完重试次数就停",
                   MiniUptimeRetryPolicy.shouldRetry(attempt: 2, succeeded: false, retries: 1),
                   false)
        checkEqual("重试间隔按次数线性增长",
                   MiniUptimeRetryPolicy.delaySeconds(attempt: 3, retryDelaySeconds: 2), 6)
        checkEqual("重试间隔封顶 30 秒",
                   MiniUptimeRetryPolicy.delaySeconds(attempt: 20, retryDelaySeconds: 5), 30)
        checkEqual("重试间隔 0 不等待",
                   MiniUptimeRetryPolicy.delaySeconds(attempt: 3, retryDelaySeconds: 0), 0)

        // MARK: - 历史容量

        print("\n== 历史容量 ==")

        var history = MiniUptimeHistory(capacity: 100)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<130 {
            history.append(MiniUptimeSample(
                timestamp: base.addingTimeInterval(Double(index)),
                isSuccess: index % 2 == 0,
                latencyMilliseconds: Double(index)))
        }
        checkEqual("超出容量的历史被裁到上限", history.samples.count, 100)
        checkEqual("留下的是最新那一段（第 31 条起）",
                   history.samples.first?.timestamp,
                   base.addingTimeInterval(30))
        checkEqual("最新一条是最后追加的",
                   history.samples.last?.timestamp,
                   base.addingTimeInterval(129))
        check("成功率按最近 100 条算",
              abs((history.successRate ?? 0) - 0.5) < 0.0001,
              "\(history.successRate ?? -1)")
        checkEqual("最近 4 条结果序列", history.recentOutcomes(last: 4), [true, false, true, false])

        var emptyHistory = MiniUptimeHistory()
        checkEqual("没有样本时成功率是 nil（不是 0）", emptyHistory.successRate, nil)
        checkEqual("没有样本时平均延迟是 nil",
                   emptyHistory.averageLatencyMilliseconds(last: 10), nil)

        let tightHistory = MiniUptimeHistory(capacity: 0)
        checkEqual("容量 0 被夹到 1", tightHistory.capacity, 1)
        var hugeHistory = MiniUptimeHistory(capacity: 100_000)
        checkEqual("容量过大被夹到 600",
                   hugeHistory.capacity, MiniUptimeHistoryLimit.maxCapacity)
        hugeHistory.append(MiniUptimeSample(timestamp: base, isSuccess: true,
                                            latencyMilliseconds: 12))
        checkEqual("容量 1 时只留最新一条", hugeHistory.samples.count, 1)

        // 平均延迟只算成功的。
        var latencyHistory = MiniUptimeHistory(capacity: 10)
        latencyHistory.append(MiniUptimeSample(timestamp: base, isSuccess: true,
                                              latencyMilliseconds: 10))
        latencyHistory.append(MiniUptimeSample(timestamp: base, isSuccess: true,
                                              latencyMilliseconds: 20))
        latencyHistory.append(MiniUptimeSample(timestamp: base, isSuccess: false,
                                              latencyMilliseconds: 5_000))
        checkEqual("平均延迟只算成功的那几条",
                   latencyHistory.averageLatencyMilliseconds(last: 10) ?? -1, 15)

        // MARK: - 运行时聚合

        print("\n== 运行时聚合 ==")

        var monitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "本机", kind: .tcp, target: "127.0.0.1", port: 22,
            failureThreshold: 2, recoveryThreshold: 1))
        checkEqual("新监控状态是 pending", monitor.status, MiniUptimeStatus.pending)
        checkEqual("新监控没有最近结果", monitor.lastResult, nil)

        let failure = MiniUptimeProbeResult(
            monitorID: monitor.id, timestamp: base, kind: .tcp,
            succeeded: false, latencyMilliseconds: 3_000, detail: "连接被拒绝")
        monitor.ingest(failure)
        checkEqual("失败一次仍是 pending（阈值 2）", monitor.status, MiniUptimeStatus.pending)
        checkEqual("历史记了一条", monitor.history.samples.count, 1)
        checkEqual("最近结果被记下", monitor.lastResult?.detail ?? "", "连接被拒绝")
        checkEqual("暂停时状态文字是已暂停", Self.pausedText(monitor), "已暂停")

        monitor.ingest(MiniUptimeProbeResult(
            monitorID: monitor.id, timestamp: base.addingTimeInterval(60), kind: .tcp,
            succeeded: false, latencyMilliseconds: 3_000, detail: "连接超时"))
        checkEqual("失败两次转 down", monitor.status, MiniUptimeStatus.down)
        checkEqual("失败状态文字是故障", monitor.statusText, "故障")

        // MARK: - 清洗

        print("\n== 越界值清洗 ==")

        var messy = validHTTP
        messy.intervalSeconds = 1
        messy.timeoutSeconds = 200
        messy.retries = 99
        messy.failureThreshold = 0
        messy.recoveryThreshold = 42
        messy.name = "  " + String(repeating: "字", count: 80)
        let cleaned = MiniUptimeValidator.sanitized(messy)
        checkEqual("间隔夹到下限", cleaned.intervalSeconds, 5)
        checkEqual("超时夹到 4（比间隔小）", cleaned.timeoutSeconds, 4)
        checkEqual("重试次数夹到 5", cleaned.retries, 5)
        checkEqual("失败阈值夹到 1", cleaned.failureThreshold, 1)
        checkEqual("恢复阈值夹到 10", cleaned.recoveryThreshold, 10)
        checkEqual("名称夹到 60 字", cleaned.name.count, 60)
        check("清洗之后的配置能通过校验", MiniUptimeValidator.isValid(cleaned),
              "\(MiniUptimeValidator.validate(cleaned))")

        // MARK: - 编解码

        print("\n== 编解码 ==")

        let encoded = try? JSONEncoder().encode(validHTTP)
        let decoded = encoded.flatMap {
            try? JSONDecoder().decode(MiniUptimeMonitorConfig.self, from: $0)
        }
        check("配置编解码后与原值相等", decoded == validHTTP)

        // 缺字段的旧存档：补默认值，不整份失败。
        let partial = Data("""
        {"id":"\(UUID().uuidString)","name":"旧存档","kind":"http","target":"example.com"}
        """.utf8)
        let partialDecoded = try? JSONDecoder().decode(MiniUptimeMonitorConfig.self, from: partial)
        check("缺字段的旧存档仍能解码", partialDecoded != nil)
        checkEqual("缺字段时补默认间隔", partialDecoded?.intervalSeconds ?? -1, 60)
        checkEqual("缺字段时默认启用", partialDecoded?.isEnabled ?? false, true)

        let transitionData = Data("""
        {"status":"down","consecutiveFailures":4}
        """.utf8)
        let transitionDecoded = try? JSONDecoder().decode(
            MiniUptimeTransition.self, from: transitionData)
        checkEqual("状态机缺字段仍能解码",
                   transitionDecoded?.status ?? MiniUptimeStatus.pending, MiniUptimeStatus.down)
        checkEqual("缺连续成功字段补 0",
                   transitionDecoded?.consecutiveSuccesses ?? -1, 0)

        let historyData = Data("""
        {"capacity":2,"samples":[
          {"timestamp":0,"isSuccess":true,"latencyMilliseconds":1},
          {"timestamp":0,"isSuccess":false,"latencyMilliseconds":2},
          {"timestamp":0,"isSuccess":true,"latencyMilliseconds":3}
        ]}
        """.utf8)
        let historyDecoded = try? JSONDecoder().decode(MiniUptimeHistory.self, from: historyData)
        checkEqual("解码时按容量裁掉多余样本",
                   historyDecoded?.samples.count ?? -1, 2)
        checkEqual("裁掉的是最旧的那条",
                   historyDecoded?.samples.first?.latencyMilliseconds ?? -1, 2)

        // MARK: - 维护事件与三档样本

        print("\n== 维护事件 ==")

        let windowStart = Date(timeIntervalSince1970: 1_800_000_000)
        let maintenance = MiniUptimeMaintenanceEvent(
            title: "  机房升级  ",
            note: "  切换核心交换机  ",
            startsAt: windowStart,
            endsAt: windowStart.addingTimeInterval(3600))

        check("维护标题首尾空白被裁掉",
              MiniUptimeMaintenanceValidator.sanitized(maintenance).title == "机房升级")
        check("维护说明首尾空白被裁掉",
              MiniUptimeMaintenanceValidator.sanitized(maintenance).note == "切换核心交换机")
        checkEqual("合法维护事件没有错误",
                   MiniUptimeMaintenanceValidator.validate(maintenance), [])

        var badMaintenance = maintenance
        badMaintenance.title = "   "
        check("空标题被拒",
              MiniUptimeMaintenanceValidator.validate(badMaintenance).contains(.emptyTitle))

        badMaintenance = maintenance
        badMaintenance.title = String(repeating: "长", count: 61)
        check("过长标题被拒",
              MiniUptimeMaintenanceValidator.validate(badMaintenance).contains(.titleTooLong))

        badMaintenance = maintenance
        badMaintenance.note = String(repeating: "注", count: 201)
        check("过长说明被拒",
              MiniUptimeMaintenanceValidator.validate(badMaintenance).contains(.noteTooLong))

        badMaintenance = maintenance
        badMaintenance.endsAt = maintenance.startsAt
        check("结束不晚于开始被拒",
              MiniUptimeMaintenanceValidator.validate(badMaintenance)
                .contains(.endsNotAfterStarts))

        check("开始时刻在窗口内", maintenance.isActive(at: windowStart))
        check("结束时刻不在窗口内",
              !maintenance.isActive(at: windowStart.addingTimeInterval(3600)))
        checkEqual("开始前是计划中",
                   maintenance.phase(at: windowStart.addingTimeInterval(-1)), .scheduled)
        checkEqual("窗口内是进行中",
                   maintenance.phase(at: windowStart.addingTimeInterval(10)), .active)
        checkEqual("结束后是已结束",
                   maintenance.phase(at: windowStart.addingTimeInterval(3600)), .ended)

        let otherMonitorID = UUID()
        let scoped = MiniUptimeMaintenanceEvent(
            title: "单条", startsAt: windowStart,
            endsAt: windowStart.addingTimeInterval(60),
            monitorIDs: [validHTTP.id])
        check("空范围应用到全部", maintenance.applies(to: otherMonitorID))
        check("指定范围只影响列出的监控", scoped.applies(to: validHTTP.id))
        check("指定范围不影响别的监控", !scoped.applies(to: otherMonitorID))

        let earlier = MiniUptimeMaintenanceEvent(
            title: "较早", startsAt: windowStart.addingTimeInterval(-60),
            endsAt: windowStart.addingTimeInterval(600))
        let later = MiniUptimeMaintenanceEvent(
            title: "较晚", startsAt: windowStart.addingTimeInterval(-10),
            endsAt: windowStart.addingTimeInterval(600))
        let active = MiniUptimeMaintenanceRules.activeEvent(
            for: validHTTP.id, in: [earlier, later],
            at: windowStart.addingTimeInterval(1))
        checkEqual("重叠时取最晚开始的那条", active?.title, "较晚")
        check("窗口外没有生效事件",
              MiniUptimeMaintenanceRules.activeEvent(
                for: validHTTP.id, in: [earlier],
                at: windowStart.addingTimeInterval(1000)) == nil)

        print("\n== 三档样本与维护判定 ==")

        var outcomeMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "状态", kind: .http, target: "https://example.com/",
            failureThreshold: 2, recoveryThreshold: 2))
        func feed(_ ok: Bool, at offset: TimeInterval = 0, maintenance: Bool = false) {
            let result = MiniUptimeProbeResult(
                monitorID: outcomeMonitor.id,
                timestamp: windowStart.addingTimeInterval(offset),
                kind: .http, succeeded: ok, latencyMilliseconds: 10,
                detail: ok ? "HTTP 200" : "超时")
            outcomeMonitor.ingest(result, maintenanceActive: maintenance)
        }

        feed(true)
        checkEqual("首次成功转正常", outcomeMonitor.status, .up)
        checkEqual("成功样本是绿色档", outcomeMonitor.history.samples.last?.outcome, .ok)

        // 默认阈值 2，但这里阈值是 2：第一次失败仍是 up，记黄。
        feed(false, at: 1)
        checkEqual("未到阈值状态仍是正常", outcomeMonitor.status, .up)
        checkEqual("未到阈值的失败记黄档",
                   outcomeMonitor.history.samples.last?.outcome, .warning)
        checkEqual("失败样本 isSuccess 仍为 false",
                   outcomeMonitor.history.samples.last?.isSuccess, false)

        feed(false, at: 2)
        checkEqual("连续失败到阈值转故障", outcomeMonitor.status, .down)
        checkEqual("故障样本是红色档",
                   outcomeMonitor.history.samples.last?.outcome, .failure)

        feed(true, at: 3)
        checkEqual("恢复阈值未到仍是故障", outcomeMonitor.status, .down)
        checkEqual("恢复途中的成功记黄档",
                   outcomeMonitor.history.samples.last?.outcome, .warning)

        feed(true, at: 4)
        checkEqual("连续成功到恢复阈值转正常", outcomeMonitor.status, .up)
        checkEqual("恢复后的成功记绿档",
                   outcomeMonitor.history.samples.last?.outcome, .ok)

        // 维护窗口内：失败不转故障、样本标维护且是黄档，状态保持。
        var guardedMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "维护中", kind: .http, target: "https://example.com/",
            failureThreshold: 1))
        guardedMonitor.ingest(MiniUptimeProbeResult(
            monitorID: guardedMonitor.id, timestamp: windowStart,
            kind: .http, succeeded: true, latencyMilliseconds: 5, detail: "HTTP 200"))
        checkEqual("维护前处于正常", guardedMonitor.status, .up)
        guardedMonitor.ingest(MiniUptimeProbeResult(
            monitorID: guardedMonitor.id, timestamp: windowStart,
            kind: .http, succeeded: false, latencyMilliseconds: 800, detail: "超时"),
            maintenanceActive: true)
        checkEqual("维护窗口内失败不转故障", guardedMonitor.status, .up)
        checkEqual("维护窗口内失败标维护",
                   guardedMonitor.history.samples.last?.isMaintenance, true)
        checkEqual("维护窗口内失败记黄档",
                   guardedMonitor.history.samples.last?.outcome, .warning)
        guardedMonitor.ingest(MiniUptimeProbeResult(
            monitorID: guardedMonitor.id, timestamp: windowStart,
            kind: .http, succeeded: true, latencyMilliseconds: 5, detail: "HTTP 200"),
            maintenanceActive: true)
        checkEqual("维护窗口内成功记绿档",
                   guardedMonitor.history.samples.last?.outcome, .ok)
        checkEqual("维护窗口内成功也标维护",
                   guardedMonitor.history.samples.last?.isMaintenance, true)

        // 旧样本没有档位与维护字段：按成败补，不丢历史。
        let oldSampleData = Data("""
        {"timestamp":0,"isSuccess":false,"latencyMilliseconds":120,"detail":"旧失败"}
        """.utf8)
        let oldSample = try? JSONDecoder().decode(MiniUptimeSample.self, from: oldSampleData)
        checkEqual("旧样本缺档位时失败补红档",
                   oldSample?.outcome ?? MiniUptimeSampleOutcome.ok, .failure)
        checkEqual("旧样本缺维护标记时补 false",
                   oldSample?.isMaintenance ?? true, false)

        let oldMonitorData = Data("""
        {"config":{"id":"\(validHTTP.id.uuidString)","name":"旧监控","kind":"http","target":"example.com"},
         "transition":{"status":"up"},
         "history":{"capacity":10,"samples":[]}}
        """.utf8)
        let oldMonitor = try? JSONDecoder().decode(MiniUptimeMonitor.self, from: oldMonitorData)
        check("旧监控缺 expiry 字段仍能解码", oldMonitor != nil)
        checkEqual("旧监控缺 expiry 时补空值",
                   oldMonitor?.expiry.domainExpiresAt, nil)

        print("\n=== 结果 ===")
        if failures == 0 {
            print("  全部通过")
        } else {
            print("  失败 \(failures) 项")
        }
        exit(failures == 0 ? 0 : 1)
    }

    /// 暂停态的状态文字：把配置关掉再问。
    static func pausedText(_ monitor: MiniUptimeMonitor) -> String {
        var copy = monitor
        copy.config.isEnabled = false
        return copy.statusText
    }
}
