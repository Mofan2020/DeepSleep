//
//  MiniUptimeService.swift
//  Deep Sleep
//
//  Mini Uptime 的探测层与常驻循环。
//
//  ## 分三层，各有各的理由
//
//  1. **探测（`MiniUptimeProbes`）**：HTTP 走 URLSession，TCP 走 Network.framework，
//     Ping 调 `ping` / `ping6` 子进程，DNS 调 `dig`。全部是 `async` 的，
//     调用方拿到的永远是「成功/失败 + 延迟 + 一句人话」，不抛异常。
//     子进程只用绝对路径 + 参数数组，**从不经过 shell**。
//
//  2. **调度（`MiniUptimeSchedule`）**：纯函数，回答「这条现在该不该测」和
//     「离最近一条到期还有多久」。抽出来是因为它是「间隔」这个概念的全部实现，
//     写进循环里就只能靠等。
//
//  3. **服务（`MiniUptimeService`）**：`@MainActor` 的 `ObservableObject`，
//     持有监控列表、跑循环、落盘、在状态转成故障时回调通知。
//     探测在 `await` 上让出主线程，所以界面上不会卡；但它**不在主线程做 I/O 等待**。
//
//  ## 循环的生命周期
//
//  监控循环是**常驻**的：页面关掉不停，只有用户暂停或应用退出才停。
//  这一点和 `MonitoringView` 的页面采样不同（那个离开页面就停），
//  所以这里自己管 Task，不挂在视图的 `.task` 上。
//
//  ## 为什么探测是串行的
//
//  一轮里逐条探测，不并发开连接：监控条数是个位数，串行最坏是一轮
//  条数 × 超时（5 条 × 10 秒）—— 比并发打一堆半开连接更容易解释，
//  也不会在用户机器上突然开几十个 socket。以后条数上去了再说。
//

import Foundation
import Network
import Darwin

// MARK: - 探测入口类型

/// 一次探测。真实实现是 `MiniUptimeProbes.probe`，测试注入脚本化的假实现。
public typealias MiniUptimeProbeHandler =
    @Sendable (MiniUptimeMonitorConfig) async -> MiniUptimeProbeResult

/// 等一段时间。测试注入立即返回/可控的版本，真实实现是 `Task.sleep`。
public typealias MiniUptimeSleeper = @Sendable (TimeInterval) async -> Void

// MARK: - 外部命令

/// 一次子进程调用的结果。
public struct MiniUptimeCommandOutcome: Sendable {
    public var launched: Bool
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
    public var launchFailure: String?

    public init(launched: Bool = true,
                status: Int32 = 0,
                stdout: String = "",
                stderr: String = "",
                timedOut: Bool = false,
                launchFailure: String? = nil) {
        self.launched = launched
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.launchFailure = launchFailure
    }

    /// 命令的输出合成一份。ping 的成功信息在 stdout，失败原因常在 stderr。
    public var combinedOutput: String {
        stdout + (stderr.isEmpty ? "" : (stdout.isEmpty ? "" : "\n") + stderr)
    }
}

public typealias MiniUptimeCommandRunner =
    @Sendable (_ executable: String, _ arguments: [String], _ timeout: TimeInterval) async
        -> MiniUptimeCommandOutcome

// MARK: - 工具定位

/// 从 PATH 解析系统命令的绝对路径。
///
/// 不写死 `/sbin/ping`：路径在这台机器上是这个，别的机器上不保证；
/// 也不走 `which`（那又是个子进程）。找不到就如实返回 nil，
/// 由探测层报「这台机器上没有 X」，而不是猜一个路径去启动。
public enum MiniUptimeToolLocator {

    public static let defaultSearchPaths: [String] = {
        let fromEnvironment = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let parsed = fromEnvironment.split(separator: ":").map(String.init)
        let fallback = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        return parsed.isEmpty ? fallback : parsed + fallback
    }()

    public static func locate(_ name: String,
                              searchPaths: [String] = MiniUptimeToolLocator.defaultSearchPaths) -> String? {
        let manager = FileManager.default
        for directory in searchPaths where !directory.isEmpty {
            let candidate = (directory as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: candidate, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  manager.isExecutableFile(atPath: candidate) else { continue }
            return candidate
        }
        return nil
    }
}

// MARK: - 地址解析

/// 把域名解析成指定地址族的字面地址。
///
/// 只在「用户明确选了仅 IPv4 / 仅 IPv6，而目标写的是域名」时才需要：
/// URLSession 和 NWConnection 自己解析时不做地址族限定，
/// 选「仅 IPv6」却连上了 IPv4 地址会让监控结果和用户的理解对不上。
public enum MiniUptimeAddressResolver {

    public static func firstAddress(for host: String,
                                    family: MiniUptimeAddressFamily) -> String? {
        let af: Int32
        switch family {
        case .ipv4: af = AF_INET
        case .ipv6: af = AF_INET6
        case .automatic: return nil
        }

        var hints = addrinfo(ai_flags: 0,
                             ai_family: af,
                             ai_socktype: SOCK_STREAM,
                             ai_protocol: 0,
                             ai_addrlen: 0,
                             ai_canonname: nil,
                             ai_addr: nil,
                             ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        defer { if let result { freeaddrinfo(result) } }
        guard status == 0, let first = result else { return nil }

        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let nameStatus = getnameinfo(first.pointee.ai_addr,
                                     first.pointee.ai_addrlen,
                                     &buffer,
                                     socklen_t(buffer.count),
                                     nil,
                                     0,
                                     NI_NUMERICHOST)
        guard nameStatus == 0 else { return nil }
        return String(cString: buffer)
    }
}

// MARK: - 探测实现

public enum MiniUptimeProbes {

    // MARK: 参数构造（纯函数，测试直接断言）

    /// IPv4 ping：`-c 1` 一个包，`-W` 等回包的毫秒数。
    ///
    /// 注意 macOS 的 `ping` **没有** `-6`（那是 Linux/goneric 的写法），
    /// 所以要留在 `ping6` 上；而 `ping6` 的 `-W` 是「Node Information 查询」，
    /// 不是超时 —— 传 `-W 1000` 会被当成主机名，报
    /// `ping6: nodename nor servname provided`。命令层的超时由
    /// `ExternalCommand` 的 timeout 兜底。
    public static func pingArguments(host: String,
                                     family: MiniUptimeAddressFamily,
                                     timeoutSeconds: Int,
                                     isLiteralIPv6: Bool) -> (tool: String, arguments: [String]) {
        let useIPv6 = isLiteralIPv6 || family == .ipv6
        if useIPv6 {
            return ("ping6", ["-c", "1", host])
        }
        let milliseconds = max(100, timeoutSeconds * 1000)
        return ("ping", ["-c", "1", "-W", String(milliseconds), host])
    }

    /// `dig` 查询：`+short` 只留答案行，`+time` 与 `+tries` 限制等待。
    public static func digArguments(host: String,
                                    recordType: String,
                                    timeoutSeconds: Int) -> [String] {
        [host, recordType,
         "+time=\(max(1, timeoutSeconds))",
         "+tries=1",
         "+short"]
    }

    /// 从 ping 输出里取往返毫秒。取不到返回 nil（失败或超时）。
    public static func parsePingLatency(_ output: String) -> Double? {
        guard let range = output.range(of: #"time=([0-9]+(?:\.[0-9]+)?)\s*ms"#,
                                       options: .regularExpression) else { return nil }
        let matched = String(output[range])
        guard let valueRange = matched.range(of: #"[0-9]+(?:\.[0-9]+)?"#,
                                             options: .regularExpression) else { return nil }
        return Double(matched[valueRange])
    }

    /// `+short` 的输出一行一个答案。空行与注释行会被丢掉。
    public static func parseShortAnswers(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix(";") }
    }

    // MARK: 默认命令执行器

    /// 走项目已有的 `ExternalCommand`：绝对路径 + 参数数组、输出落临时文件、
    /// 超时由专用串行队列兜底。三件事都已经在别处吃过亏，不再写第二份。
    public static let defaultCommandRunner: MiniUptimeCommandRunner = { executable, arguments, timeout in
        let result = await ExternalCommand.run(executable,
                                               arguments,
                                               timeout: timeout,
                                               captureOutput: true)
        return MiniUptimeCommandOutcome(launched: result.launchFailure == nil,
                                        status: result.status,
                                        stdout: result.stdout,
                                        stderr: result.stderr,
                                        timedOut: result.timedOut,
                                        launchFailure: result.launchFailure)
    }

    // MARK: 总入口

    public static func probe(
        _ config: MiniUptimeMonitorConfig,
        commandRunner: @escaping MiniUptimeCommandRunner = MiniUptimeProbes.defaultCommandRunner,
        searchPaths: [String] = MiniUptimeToolLocator.defaultSearchPaths
    ) async -> MiniUptimeProbeResult {
        let startedAt = Date()
        let clock = DispatchTime.now().uptimeNanoseconds

        func elapsed() -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - clock) / 1_000_000
        }

        func failure(_ detail: String) -> MiniUptimeProbeResult {
            MiniUptimeProbeResult(monitorID: config.id,
                                  timestamp: startedAt,
                                  kind: config.kind,
                                  succeeded: false,
                                  latencyMilliseconds: elapsed(),
                                  detail: detail)
        }

        guard let target = MiniUptimeTargetParser.parse(config) else {
            return failure(L10n.t("目标无法解析"))
        }
        guard MiniUptimeValidator.isValid(config) else {
            let issues = MiniUptimeValidator.validate(config).map(\.message).joined(separator: "，")
            return failure(issues)
        }

        switch config.kind {
        case .http:
            return await probeHTTP(config: config, target: target,
                                   startedAt: startedAt, elapsed: elapsed)
        case .tcp:
            let connectHost = resolvedHost(for: target, family: config.addressFamily)
            guard let connectHost, let port = target.port else {
                return failure(L10n.t("该地址族没有可用的地址"))
            }
            return await probeTCP(config: config, host: connectHost, port: port,
                                  startedAt: startedAt, elapsed: elapsed)
        case .ping:
            return await probePing(config: config, target: target, runner: commandRunner,
                                   searchPaths: searchPaths, startedAt: startedAt,
                                   elapsed: elapsed)
        case .dns:
            return await probeDNS(config: config, target: target, runner: commandRunner,
                                  searchPaths: searchPaths, startedAt: startedAt,
                                  elapsed: elapsed)
        }
    }

    /// 目标主机：字面量直接用，域名按地址族解析（自动时交给系统）。
    static func resolvedHost(for target: MiniUptimeResolvedTarget,
                             family: MiniUptimeAddressFamily) -> String? {
        if target.isLiteralIPv6 || family == .automatic { return target.host }
        if target.host.allSatisfy({ $0.isNumber || $0 == "." }) { return target.host }
        if target.host.contains(":") { return target.host }
        return MiniUptimeAddressResolver.firstAddress(for: target.host, family: family) ?? target.host
    }

    // MARK: HTTP

    static func probeHTTP(config: MiniUptimeMonitorConfig,
                          target: MiniUptimeResolvedTarget,
                          startedAt: Date,
                          elapsed: () -> Double) async -> MiniUptimeProbeResult {
        var urlString = target.urlString ?? ""
        if config.addressFamily != .automatic, !target.isLiteralIPv6,
           let literal = MiniUptimeAddressResolver.firstAddress(
            for: target.host, family: config.addressFamily) {
            let hostPart = literal.contains(":") ? "[\(literal)]" : literal
            let defaultPort = target.scheme == "https" ? 443 : 80
            let portPart = (target.port ?? defaultPort) == defaultPort
                ? "" : ":\(target.port ?? defaultPort)"
            urlString = "\(target.scheme)://\(hostPart)\(portPart)\(target.path)"
        }

        guard let url = URL(string: urlString) else {
            return MiniUptimeProbeResult(monitorID: config.id, timestamp: startedAt,
                                         kind: .http, succeeded: false,
                                         latencyMilliseconds: elapsed(),
                                         detail: L10n.t("URL 不合法"))
        }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = TimeInterval(max(1, config.timeoutSeconds))
        configuration.timeoutIntervalForResource = TimeInterval(max(1, config.timeoutSeconds))
        // 不复用缓存、不带 cookie：监控要的是「现在能不能打开」。
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        // 本机站点常见自签证书；监控报的是「能不能连上」，不是证书审计。
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = TimeInterval(max(1, config.timeoutSeconds))
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("MiniUptime/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (_, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            let ok = (200..<400).contains(code)
            return MiniUptimeProbeResult(
                monitorID: config.id,
                timestamp: startedAt,
                kind: .http,
                succeeded: ok,
                latencyMilliseconds: elapsed(),
                detail: code > 0
                    ? L10n.f("HTTP {0}", code)
                    : L10n.t("没有拿到 HTTP 状态码"))
        } catch {
            return MiniUptimeProbeResult(
                monitorID: config.id, timestamp: startedAt, kind: .http,
                succeeded: false,
                latencyMilliseconds: elapsed(),
                detail: Self.shortReason(error))
        }
    }

    // MARK: TCP

    static func probeTCP(config: MiniUptimeMonitorConfig,
                         host: String,
                         port: Int,
                         startedAt: Date,
                         elapsed: () -> Double) async -> MiniUptimeProbeResult {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            return MiniUptimeProbeResult(monitorID: config.id, timestamp: startedAt,
                                         kind: .tcp, succeeded: false,
                                         latencyMilliseconds: elapsed(),
                                         detail: L10n.t("端口不合法"))
        }

        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let connection = NWConnection(host: NWEndpoint.Host(host),
                                      port: nwPort,
                                      using: parameters)

        let timeout = TimeInterval(max(1, config.timeoutSeconds))
        typealias Outcome = (succeeded: Bool, detail: String)

        let outcome: Outcome = await withCheckedContinuation {
            (continuation: CheckedContinuation<Outcome, Never>) in
            let once = OneShot()
            let queue = DispatchQueue(label: "com.skyc8266.deepsleep.miniuptime.tcp")

            let resolve: (Bool, String) -> Void = { succeeded, detail in
                guard once.claim() else { return }
                connection.cancel()
                continuation.resume(returning: (succeeded, detail))
            }

            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resolve(true, "")
                case .failed(let error):
                    resolve(false, error.localizedDescription)
                case .waiting(let error):
                    // `.waiting` 常见于端口没人监听 / 地址不可达。等下去也不会好，
                    // 直接当失败，把系统给的原因带回去。
                    resolve(false, error.localizedDescription)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                resolve(false, L10n.f("连接超时（{0} 秒）", config.timeoutSeconds))
            }
        }

        return MiniUptimeProbeResult(
            monitorID: config.id, timestamp: startedAt, kind: .tcp,
            succeeded: outcome.0,
            latencyMilliseconds: elapsed(),
            detail: outcome.0
                ? L10n.f("TCP {0} 端口可连接", port)
                : (outcome.1.isEmpty ? L10n.t("连接失败") : outcome.1))
    }

    // MARK: Ping

    static func probePing(config: MiniUptimeMonitorConfig,
                          target: MiniUptimeResolvedTarget,
                          runner: MiniUptimeCommandRunner,
                          searchPaths: [String],
                          startedAt: Date,
                          elapsed: () -> Double) async -> MiniUptimeProbeResult {
        let plan = pingArguments(host: target.host,
                                 family: config.addressFamily,
                                 timeoutSeconds: config.timeoutSeconds,
                                 isLiteralIPv6: target.isLiteralIPv6)
        guard let executable = MiniUptimeToolLocator.locate(plan.tool,
                                                            searchPaths: searchPaths) else {
            return MiniUptimeProbeResult(
                monitorID: config.id, timestamp: startedAt, kind: .ping,
                succeeded: false, latencyMilliseconds: elapsed(),
                detail: L10n.f("这台机器上没有 {0} 命令", plan.tool))
        }

        // 命令层超时比探测超时多留一秒：让 ping 自己先把结果打完。
        let outcome = await runner(executable, plan.arguments,
                                   TimeInterval(max(1, config.timeoutSeconds)) + 1)
        return pingResult(config: config, outcome: outcome, startedAt: startedAt,
                          elapsed: elapsed)
    }

    static func pingResult(config: MiniUptimeMonitorConfig,
                           outcome: MiniUptimeCommandOutcome,
                           startedAt: Date,
                           elapsed: () -> Double) -> MiniUptimeProbeResult {
        func failure(_ detail: String) -> MiniUptimeProbeResult {
            MiniUptimeProbeResult(monitorID: config.id, timestamp: startedAt,
                                  kind: .ping, succeeded: false,
                                  latencyMilliseconds: elapsed(), detail: detail)
        }

        if let launchFailure = outcome.launchFailure { return failure(launchFailure) }
        if outcome.timedOut {
            return failure(L10n.f("Ping 超时（{0} 秒）", config.timeoutSeconds))
        }
        guard outcome.status == 0 else {
            let reason = outcome.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            return failure(reason.isEmpty
                ? L10n.f("Ping 失败（退出码 {0}）", outcome.status)
                : shortText(reason))
        }
        guard let latency = parsePingLatency(outcome.combinedOutput) else {
            // 退出码 0 但没有 time= 行：多半是「0 packets received」之类，
            // 不算成功 —— 监控要说的是「通不通」，不是「命令跑没跑完」。
            return failure(L10n.t("没有收到回包"))
        }
        return MiniUptimeProbeResult(monitorID: config.id, timestamp: startedAt,
                                     kind: .ping, succeeded: true,
                                     latencyMilliseconds: latency,
                                     detail: L10n.f("往返 {0} ms", String(format: "%.1f", latency)))
    }

    // MARK: DNS

    static func probeDNS(config: MiniUptimeMonitorConfig,
                         target: MiniUptimeResolvedTarget,
                         runner: MiniUptimeCommandRunner,
                         searchPaths: [String],
                         startedAt: Date,
                         elapsed: () -> Double) async -> MiniUptimeProbeResult {
        let recordType = config.addressFamily.dnsRecordType
        guard let executable = MiniUptimeToolLocator.locate("dig",
                                                            searchPaths: searchPaths) else {
            return MiniUptimeProbeResult(
                monitorID: config.id, timestamp: startedAt, kind: .dns,
                succeeded: false, latencyMilliseconds: elapsed(),
                detail: L10n.t("这台机器上没有 dig 命令"))
        }

        let arguments = digArguments(host: target.host,
                                     recordType: recordType,
                                     timeoutSeconds: config.timeoutSeconds)
        let outcome = await runner(executable, arguments,
                                   TimeInterval(max(1, config.timeoutSeconds)) + 1)
        return dnsResult(config: config, recordType: recordType, outcome: outcome,
                         startedAt: startedAt, elapsed: elapsed)
    }

    static func dnsResult(config: MiniUptimeMonitorConfig,
                          recordType: String,
                          outcome: MiniUptimeCommandOutcome,
                          startedAt: Date,
                          elapsed: () -> Double) -> MiniUptimeProbeResult {
        func failure(_ detail: String) -> MiniUptimeProbeResult {
            MiniUptimeProbeResult(monitorID: config.id, timestamp: startedAt,
                                  kind: .dns, succeeded: false,
                                  latencyMilliseconds: elapsed(), detail: detail)
        }

        if let launchFailure = outcome.launchFailure { return failure(launchFailure) }
        if outcome.timedOut {
            return failure(L10n.f("DNS 查询超时（{0} 秒）", config.timeoutSeconds))
        }

        let answers = parseShortAnswers(outcome.stdout)
        guard !answers.isEmpty else {
            // dig 对 NXDOMAIN 也返回退出码 0，所以判据只能是「有没有答案行」。
            let reason = outcome.combinedOutput.trimmingCharacters(in: .whitespacesAndNewlines)
            return failure(L10n.f("没有解析到 {0} 记录", recordType)
                + (reason.isEmpty ? "" : "：" + shortText(reason)))
        }

        let preview = answers.prefix(2).joined(separator: "、")
        return MiniUptimeProbeResult(
            monitorID: config.id, timestamp: startedAt, kind: .dns,
            succeeded: true, latencyMilliseconds: elapsed(),
            detail: L10n.f("{0} 记录 {1} 条：{2}", recordType, answers.count, preview))
    }
}

// MARK: - 小工具

/// 只让第一个到的人通过。用来保证 continuation 只恢复一次。
final class OneShot: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if used { return false }
        used = true
        return true
    }
}

/// 把系统错误压成一句人话，太长的截断。
func shortText(_ text: String, limit: Int = 160) -> String {
    let collapsed = text
        .split(whereSeparator: \.isNewline)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
}

extension MiniUptimeProbes {
    static func shortReason(_ error: Error) -> String {
        let text = (error as NSError).localizedDescription
        return shortText(text.isEmpty ? L10n.t("请求失败") : text)
    }
}

// MARK: - 调度

/// 「现在该不该测」「下一条还有多久」。纯函数，全部是时间的算术。
public enum MiniUptimeSchedule {

    public static func isDue(_ monitor: MiniUptimeMonitor,
                             lastProbeAt: Date?,
                             now: Date) -> Bool {
        guard monitor.config.isEnabled else { return false }
        guard let last = lastProbeAt else { return true }
        return now.timeIntervalSince(last) >= Double(monitor.config.intervalSeconds)
    }

    /// 离最近一条到期还有多久。没有启用的监控返回 nil。
    public static func nextDelay(monitors: [MiniUptimeMonitor],
                                 lastProbeAt: [UUID: Date],
                                 now: Date) -> TimeInterval? {
        var shortest: TimeInterval?
        for monitor in monitors where monitor.config.isEnabled {
            let interval = Double(monitor.config.intervalSeconds)
            let due: TimeInterval
            if let last = lastProbeAt[monitor.id] {
                due = max(0, interval - now.timeIntervalSince(last))
            } else {
                due = 0
            }
            shortest = min(shortest ?? due, due)
        }
        return shortest
    }
}

// MARK: - 服务

/// Mini Uptime 的运行时。
///
/// 界面只跟它打交道：`start()` 幂等启动、`pause()` / `resume()` 暂停恢复、
/// 增删改监控、读 `monitors` 里的状态与历史。探测与落盘都在它内部完成。
@MainActor
public final class MiniUptimeService: ObservableObject {

    public static let shared = MiniUptimeService(
        expiryProvider: { await MiniUptimeExpiryProbe.probe($0) })

    /// 监控列表。UI 与 WebUI 都读它。
    @Published public private(set) var monitors: [MiniUptimeMonitor] = []
    /// 维护事件。窗口内的失败不算故障、不发通知。
    @Published public private(set) var maintenanceEvents: [MiniUptimeMaintenanceEvent] = []
    /// 循环是否在跑（与「用户暂停」是两回事）。
    @Published public private(set) var isRunning = false
    /// 用户暂停。暂停时不探测，但循环还在（恢复立刻继续）。
    @Published public private(set) var isPaused = false
    /// 最近一轮跑完的时刻。
    @Published public private(set) var lastTickAt: Date?
    /// 最近一次内部错误（落盘失败之类）。界面上如实显示。
    @Published public private(set) var lastError: String?

    /// 状态从非故障转成故障时回调，用来发本机通知。
    public var onTransitionToDown: ((MiniUptimeMonitor) -> Void)?

    /// 运行日志出口，由应用层接到 SleepController；测试里不设置。
    /// 记状态转换（故障 / 恢复）与落盘失败，不记每次正常探测。
    public var onLog: ((String, Bool) -> Void)?

    private let probeHandler: MiniUptimeProbeHandler
    private let sleeper: MiniUptimeSleeper
    private let store: MiniUptimeStoring?
    private let now: @Sendable () -> Date
    private let historyCapacity: Int
    private let expiryProvider: MiniUptimeExpiryProvider?

    private var loopTask: Task<Void, Never>?
    private var lastProbeAt: [UUID: Date] = [:]
    private var lastSavedAt: Date?
    private var didLoad = false
    private var restoredWasRunning = false

    public init(probe: MiniUptimeProbeHandler? = nil,
                sleeper: @escaping MiniUptimeSleeper = { seconds in
                    let clamped = max(0, seconds)
                    try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
                },
                store: MiniUptimeStoring? = MiniUptimePersistence(),
                now: @escaping @Sendable () -> Date = { Date() },
                historyCapacity: Int = MiniUptimeHistoryLimit.defaultCapacity,
                expiryProvider: MiniUptimeExpiryProvider? = nil) {
        self.probeHandler = probe ?? { await MiniUptimeProbes.probe($0) }
        self.sleeper = sleeper
        self.store = store
        self.now = now
        self.historyCapacity = MiniUptimeHistoryLimit.clamp(historyCapacity)
        self.expiryProvider = expiryProvider
    }

    // MARK: 生命周期

    /// 应用启动时调用：上次监控循环开着就自动恢复，不用先打开 Mini Uptime 页面。
    /// 上次暂停过的恢复后保持暂停；从未启动过则什么都不做。
    public func restoreAfterLaunch() {
        loadIfNeeded()
        guard restoredWasRunning else { return }
        start()
    }

    /// 幂等启动：已经在跑就什么都不做。
    ///
    /// 页面挂载时调用。**取消只由 `stop()` 或用户暂停触发**，视图消失不停止 ——
    /// 需求是「离开页面继续监控」。
    public func start() {
        loadIfNeeded()
        guard loopTask == nil else { return }
        isRunning = true
        persist(force: true)
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.tickDue()
                if Task.isCancelled { break }
                let delay = self.nextDelaySeconds()
                await self.sleeper(delay)
            }
        }
    }

    /// 停掉循环并落盘。应用退出或用户明确停止时调用。
    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
        persist(force: true)
    }

    public func pause() {
        guard !isPaused else { return }
        isPaused = true
        persist(force: true)
    }

    public func resume() {
        guard isPaused else { return }
        isPaused = false
        persist(force: true)
    }

    // MARK: 监控管理

    /// 新增一条。返回空数组表示加进去了；否则是校验问题（界面直接显示）。
    @discardableResult
    public func addMonitor(_ config: MiniUptimeMonitorConfig) -> [MiniUptimeValidationError] {
        let cleaned = MiniUptimeValidator.sanitized(config)
        let issues = MiniUptimeValidator.validate(cleaned)
        guard issues.isEmpty else { return issues }

        monitors.append(MiniUptimeMonitor(
            config: cleaned,
            history: MiniUptimeHistory(capacity: historyCapacity)))
        persist(force: true)
        return []
    }

    @discardableResult
    public func updateMonitor(_ config: MiniUptimeMonitorConfig) -> [MiniUptimeValidationError] {
        let cleaned = MiniUptimeValidator.sanitized(config)
        let issues = MiniUptimeValidator.validate(cleaned)
        guard issues.isEmpty else { return issues }
        guard let index = monitors.firstIndex(where: { $0.id == cleaned.id }) else {
            return [.emptyTarget]
        }
        monitors[index].config = cleaned
        // 间隔改了之后不该等旧间隔走完，下一次立刻按新节奏来。
        lastProbeAt.removeValue(forKey: cleaned.id)
        persist(force: true)
        return []
    }

    public func removeMonitor(id: UUID) {
        monitors.removeAll { $0.id == id }
        lastProbeAt.removeValue(forKey: id)
        persist(force: true)
    }

    public func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = monitors.firstIndex(where: { $0.id == id }) else { return }
        monitors[index].config.isEnabled = enabled
        if enabled {
            lastProbeAt.removeValue(forKey: id)
            monitors[index].transition.resetCounters()
        }
        persist(force: true)
    }

    /// 「立刻测一次」，不受间隔限制。界面上的「立即检测」走这条。
    public func probeNow(id: UUID) async {
        guard let index = monitors.firstIndex(where: { $0.id == id }) else { return }
        let config = monitors[index].config
        let result = await runWithRetries(config)
        apply(result, for: config.id)
        persist(force: false)
    }

    // MARK: 维护事件

    /// 发布或更新一条维护事件。返回空数组表示发布成功。
    @discardableResult
    public func publishMaintenanceEvent(_ event: MiniUptimeMaintenanceEvent)
        -> [MiniUptimeMaintenanceValidationError] {
        let cleaned = MiniUptimeMaintenanceValidator.sanitized(event)
        let issues = MiniUptimeMaintenanceValidator.validate(cleaned)
        guard issues.isEmpty else { return issues }
        if let index = maintenanceEvents.firstIndex(where: { $0.id == cleaned.id }) {
            var updated = cleaned
            updated.createdAt = maintenanceEvents[index].createdAt
            maintenanceEvents[index] = updated
        } else {
            maintenanceEvents.append(cleaned)
        }
        maintenanceEvents.sort { $0.startsAt < $1.startsAt }
        persist(force: true)
        return []
    }

    public func removeMaintenanceEvent(id: UUID) {
        maintenanceEvents.removeAll { $0.id == id }
        persist(force: true)
    }

    /// 某条监控此刻是否在维护窗口里。
    public func activeMaintenanceEvent(for id: UUID,
                                       at date: Date? = nil) -> MiniUptimeMaintenanceEvent? {
        MiniUptimeMaintenanceRules.activeEvent(for: id, in: maintenanceEvents,
                                               at: date ?? now())
    }

    // MARK: 一轮

    /// 跑一轮：所有到期的监控各测一次（含重试），再按需刷新域名/证书有效期。
    public func tickDue() async {
        guard !isPaused else { return }
        loadIfNeeded()

        let moment = now()
        let dueConfigs = monitors.filter {
            MiniUptimeSchedule.isDue($0, lastProbeAt: lastProbeAt[$0.id], now: moment)
        }.map(\.config)

        for config in dueConfigs {
            if Task.isCancelled { return }
            let result = await runWithRetries(config)
            apply(result, for: config.id)
        }

        await refreshExpiryIfNeeded()
        lastTickAt = now()
        persist(force: false)
    }

    /// 域名与证书有效期一天查一次。注入的 provider 为空时整段跳过（测试默认不联网）。
    private func refreshExpiryIfNeeded() async {
        guard let expiryProvider else { return }
        let moment = now()
        for monitor in monitors where monitor.config.isEnabled {
            if Task.isCancelled { return }
            guard MiniUptimeExpiryProbe.needsRefresh(monitor.config,
                                                     info: monitor.expiry,
                                                     now: moment) else { continue }
            let info = await expiryProvider(monitor.config)
            if let index = monitors.firstIndex(where: { $0.id == monitor.id }) {
                monitors[index].expiry = info
            }
        }
    }

    /// 单轮内部的重试：失败按 `MiniUptimeRetryPolicy` 再来几次。
    ///
    /// 重试发生在一轮之内，所以界面上看到的仍然只有一条历史记录 ——
    /// 这是刻意的：重试是「这一轮到底通不通」的实现细节，
    /// 把每次重试都记成一条历史会让成功率看起来比实际更差。
    private func runWithRetries(_ config: MiniUptimeMonitorConfig) async -> MiniUptimeProbeResult {
        let attempts = MiniUptimeRetryPolicy.maxAttempts(retries: config.retries)
        var last = await probeHandler(config)
        var attempt = 1
        while MiniUptimeRetryPolicy.shouldRetry(attempt: attempt,
                                                succeeded: last.succeeded,
                                                retries: config.retries),
              attempt < attempts {
            let delay = MiniUptimeRetryPolicy.delaySeconds(
                attempt: attempt,
                retryDelaySeconds: config.retryDelaySeconds)
            if delay > 0 { await sleeper(TimeInterval(delay)) }
            if Task.isCancelled { return last }
            attempt += 1
            last = await probeHandler(config)
        }
        return last
    }

    private func apply(_ result: MiniUptimeProbeResult, for id: UUID) {
        guard let index = monitors.firstIndex(where: { $0.id == id }) else { return }
        let moment = now()
        let maintenance = MiniUptimeMaintenanceRules.activeEvent(
            for: id, in: maintenanceEvents, at: moment)
        let before = monitors[index].status
        monitors[index].ingest(result, maintenanceActive: maintenance != nil)
        let after = monitors[index].status
        lastProbeAt[id] = moment

        if maintenance == nil, before != .down, after == .down {
            let name = monitors[index].config.name
            let detail = result.detail.isEmpty ? L10n.t("探测失败") : result.detail
            onLog?("Mini Uptime：\(name) 不可用：\(detail)", true)
            if monitors[index].config.notifyOnDown {
                onTransitionToDown?(monitors[index])
            }
        } else if maintenance == nil, before == .down, after == .up {
            let name = monitors[index].config.name
            onLog?("Mini Uptime：\(name) 已恢复（\(Int(result.latencyMilliseconds.rounded())) ms）", false)
        }
    }

    private func nextDelaySeconds() -> TimeInterval {
        let moment = now()
        guard let delay = MiniUptimeSchedule.nextDelay(monitors: monitors,
                                                       lastProbeAt: lastProbeAt,
                                                       now: moment) else {
            // 没有启用的监控：慢一点转一圈，等用户打开某条。
            return 30
        }
        return min(max(delay, 1), 30)
    }

    // MARK: 落盘

    private func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        guard let store, let archive = store.load() else { return }
        maintenanceEvents = archive.maintenanceEvents
        isPaused = archive.monitoringPaused
        restoredWasRunning = archive.monitoringWasRunning
        monitors = archive.monitors.map { monitor in
            var copy = monitor
            // 存档里的容量可能来自旧版本，按当前上限重建。
            var history = MiniUptimeHistory(capacity: historyCapacity)
            for sample in monitor.history.samples { history.append(sample) }
            copy.history = history
            return copy
        }
        for index in monitors.indices {
            monitors[index].transition.resetCounters()
        }
    }

    private func persist(force: Bool) {
        guard let store else { return }
        let moment = now()
        if !force, let last = lastSavedAt, moment.timeIntervalSince(last) < 10 {
            return
        }
        let archive = MiniUptimeArchive(savedAt: moment,
                                        monitors: monitors,
                                        maintenanceEvents: maintenanceEvents,
                                        monitoringWasRunning: isRunning,
                                        monitoringPaused: isPaused)
        if store.save(archive) {
            lastSavedAt = moment
            lastError = nil
        } else {
            let message = L10n.t("监控配置写盘失败")
            if lastError != message {
                onLog?("Mini Uptime：\(message)", true)
            }
            lastError = message
        }
    }

    /// 给 WebUI 与测试看的一份只读快照。
    public func snapshot() -> [MiniUptimeMonitor] { monitors }
}
