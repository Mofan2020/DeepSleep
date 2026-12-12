//
//  MiniUptimeWebServer.swift
//  Deep Sleep
//
//  Mini Uptime 的本机 WebUI：两个 `NWListener`，一个绑 `127.0.0.1`、
//  一个绑 `::1`，端口相同。
//
//  ## 为什么必须双栈、而且不许降级
//
//  只绑 IPv4 时，浏览器在优先 IPv6 的机器上打 `http://localhost:8787/`
//  会先试 `::1`、连不上、再回退 —— 用户看到的是「有时能开有时打不开」。
//  所以要两个监听器都在。
//
//  但两个监听器里只要有一个起不来（端口被占、IPv6 回环被系统关掉），
//  就必须**整体失败并把原因说出来**：悄悄只留一个栈，等于把「有故障」
//  伪装成「正常工作」，用户下次只会更莫名其妙。
//
//  ## 只读
//
//  只接受 `GET` / `HEAD`。没有 POST/PUT/DELETE 路由，也没有任何写入型接口 ——
//  这个页面的唯一作用是把状态读给人看。监听地址也只有回环，
//  不监听外网卡，不需要认证也不会把监控数据暴露到局域网。
//
//  ## 请求解析的限制
//
//  请求头最多 8 KB，超过就回 400 并断开；不读请求体（GET 不该有，有了也不处理）。
//  用户输入（监控名、目标）只出现在**响应体**里，而且经过 JSON / HTML 转义，
//  不会被拼进任何路径或命令。
//

import Foundation
import Network

// MARK: - 快照载荷

/// 一条监控在 WebUI 里的投影。只带页面要显示的东西。
public struct MiniUptimeWebMonitor: Sendable, Equatable {
    public var id: String
    public var name: String
    public var kind: String
    public var target: String
    /// 稳定的状态标记：`up` / `down` / `pending` / `paused`。
    public var status: String
    /// 当前语言下的状态文字。
    public var statusText: String
    public var latencyMilliseconds: Double?
    public var detail: String
    public var lastCheckAt: Date?
    public var successRate: Double?
    /// 最近若干条的结果，新的在最后。
    public var samples: [Bool]
    public var intervalSeconds: Int

    public init(id: String, name: String, kind: String, target: String,
                status: String, statusText: String,
                latencyMilliseconds: Double?, detail: String,
                lastCheckAt: Date?, successRate: Double?,
                samples: [Bool], intervalSeconds: Int) {
        self.id = id
        self.name = name
        self.kind = kind
        self.target = target
        self.status = status
        self.statusText = statusText
        self.latencyMilliseconds = latencyMilliseconds
        self.detail = detail
        self.lastCheckAt = lastCheckAt
        self.successRate = successRate
        self.samples = samples
        self.intervalSeconds = intervalSeconds
    }
}

/// 一次页面渲染用的全部数据。
public struct MiniUptimeWebPayload: Sendable, Equatable {
    public var generatedAt: Date
    public var monitors: [MiniUptimeWebMonitor]

    public init(generatedAt: Date = Date(), monitors: [MiniUptimeWebMonitor] = []) {
        self.generatedAt = generatedAt
        self.monitors = monitors
    }

    /// 从服务里的监控列表投影出来。纯函数，测试直接喂数据。
    public static func make(from monitors: [MiniUptimeMonitor],
                            now: Date = Date(),
                            sampleLimit: Int = 30) -> MiniUptimeWebPayload {
        let projected = monitors.map { monitor -> MiniUptimeWebMonitor in
            let status: String
            if !monitor.config.isEnabled {
                status = "paused"
            } else {
                status = monitor.status.rawValue
            }
            let target: String
            switch monitor.config.kind {
            case .http:
                target = MiniUptimeTargetParser.parse(monitor.config)?.urlString
                    ?? monitor.config.target
            case .tcp:
                target = "\(monitor.config.target):\(monitor.config.port.map(String.init) ?? "")"
            case .ping, .dns:
                target = monitor.config.target
            }
            return MiniUptimeWebMonitor(
                id: monitor.id.uuidString,
                name: monitor.config.name,
                kind: monitor.config.kind.rawValue,
                target: target,
                status: status,
                statusText: monitor.statusText,
                latencyMilliseconds: monitor.lastResult?.latencyMilliseconds,
                detail: monitor.lastResult?.detail ?? "",
                lastCheckAt: monitor.lastResult?.timestamp,
                successRate: monitor.history.successRate,
                samples: monitor.history.recentOutcomes(last: sampleLimit),
                intervalSeconds: monitor.config.intervalSeconds)
        }
        return MiniUptimeWebPayload(generatedAt: now, monitors: projected)
    }

    public var upCount: Int { monitors.filter { $0.status == "up" }.count }
    public var downCount: Int { monitors.filter { $0.status == "down" }.count }
    public var pausedCount: Int { monitors.filter { $0.status == "paused" }.count }
    public var pendingCount: Int { monitors.filter { $0.status == "pending" }.count }
}

// MARK: - 请求解析

/// 一行请求头的解析结果。解析失败的原因要能区分，否则只能回一句「400」。
public enum MiniUptimeWebRequestParser {

    public struct Request: Equatable, Sendable {
        public var method: String
        public var path: String
        public var version: String

        public init(method: String, path: String, version: String) {
            self.method = method
            self.path = path
            self.version = version
        }
    }

    public enum Failure: String, Error, Equatable, Sendable {
        /// 连请求行都没收到。
        case empty
        /// 请求行格式不对。
        case malformed
        /// 请求头超过上限。
        case tooLarge

        public var message: String {
            switch self {
            case .empty: return L10n.t("请求为空")
            case .malformed: return L10n.t("请求格式不对")
            case .tooLarge: return L10n.t("请求头过大")
            }
        }
    }

    /// 请求头字节上限。正常浏览器一条 GET 也就几百字节。
    public static let maximumHeaderBytes = 8 * 1024

    /// 从已收到的字节里解析请求行。够不到 `\r\n\r\n` 时返回 nil（还要继续读）。
    public static func parseHead(_ data: Data) -> Result<Request, Failure>? {
        if data.isEmpty { return nil }
        if data.count > maximumHeaderBytes { return .failure(.tooLarge) }

        guard let text = String(data: data, encoding: .utf8) else {
            return .failure(.malformed)
        }
        guard let lineEnd = text.range(of: "\r\n") ?? text.range(of: "\n") else {
            // 已经有内容但还没有换行：要么继续等，要么已经超长。
            return data.count >= maximumHeaderBytes ? .failure(.tooLarge) : nil
        }
        let requestLine = String(text[text.startIndex..<lineEnd.lowerBound])
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .failure(.malformed) }

        let method = String(parts[0]).uppercased()
        var path = String(parts[1])
        // 丢掉查询串：路由只按路径分，查询参数不参与任何判断。
        if let mark = path.firstIndex(of: "?") { path = String(path[path.startIndex..<mark]) }
        if let fragment = path.firstIndex(of: "#") { path = String(path[path.startIndex..<fragment]) }
        guard !method.isEmpty, path.hasPrefix("/") else { return .failure(.malformed) }

        let version = parts.count >= 3 ? String(parts[2]) : "HTTP/1.1"
        return .success(Request(method: method, path: path, version: version))
    }
}

// MARK: - 路由

public enum MiniUptimeWebRouter {

    public enum Route: Equatable, Sendable {
        case health
        case statusJSON
        case page
        case notFound
        case methodNotAllowed
    }

    public static func route(method: String, path: String) -> Route {
        let verb = method.uppercased()
        guard verb == "GET" || verb == "HEAD" else { return .methodNotAllowed }
        switch path {
        case "/healthz", "/health":
            return .health
        case "/api/status", "/api/status.json":
            return .statusJSON
        case "/", "/index.html":
            return .page
        default:
            return .notFound
        }
    }
}

// MARK: - 渲染

public enum MiniUptimeWebRenderer {

    static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// 健康检查：不依赖监控列表，用来回答「服务活着吗、两个栈都绑上了吗」。
    public static func healthJSON(state: MiniUptimeWebServerState) -> Data {
        let body: [String: Any] = [
            "status": state.isRunning ? "ok" : "stopped",
            "ipv4": state.ipv4Bound,
            "ipv6": state.ipv6Bound,
            "port": Int(state.port),
            "requests": state.requestCount,
        ]
        return encode(body)
    }

    /// 状态 JSON。键名固定英文（给程序读），状态文字按当前界面语言。
    public static func statusJSON(payload: MiniUptimeWebPayload,
                                  state: MiniUptimeWebServerState) -> Data {
        let monitors: [[String: Any]] = payload.monitors.map { monitor in
            var entry: [String: Any] = [
                "id": monitor.id,
                "name": monitor.name,
                "kind": monitor.kind,
                "target": monitor.target,
                "status": monitor.status,
                "statusText": monitor.statusText,
                "detail": monitor.detail,
                "intervalSeconds": monitor.intervalSeconds,
                "samples": monitor.samples,
            ]
            if let latency = monitor.latencyMilliseconds {
                entry["latencyMs"] = (latency * 1000).rounded() / 1000
            }
            if let rate = monitor.successRate {
                entry["successRate"] = (rate * 10000).rounded() / 10000
            }
            if let last = monitor.lastCheckAt {
                entry["lastCheckAt"] = isoFormatter.string(from: last)
            }
            return entry
        }

        let body: [String: Any] = [
            "generatedAt": isoFormatter.string(from: payload.generatedAt),
            "port": Int(state.port),
            "summary": [
                "total": payload.monitors.count,
                "up": payload.upCount,
                "down": payload.downCount,
                "paused": payload.pausedCount,
                "pending": payload.pendingCount,
            ],
            "monitors": monitors,
        ]
        return encode(body)
    }

    static func encode(_ object: [String: Any]) -> Data {
        // `.sortedKeys` 让输出稳定（同样的数据永远同样的字节），
        // 测试与人工对照都省事。转义交给 JSONSerialization。
        if let data = try? JSONSerialization.data(withJSONObject: object,
                                                  options: [.sortedKeys]) {
            return data
        }
        return Data(#"{"error":"encode-failed"}"#.utf8)
    }

    /// 出错时的 JSON 体。
    public static func errorJSON(_ message: String) -> Data {
        encode(["error": message])
    }
}

// MARK: - 服务状态

public struct MiniUptimeWebServerState: Equatable, Sendable {
    public var isRunning: Bool
    public var port: UInt16
    public var ipv4Bound: Bool
    public var ipv6Bound: Bool
    /// 起不来时的人话原因。用户界面上直接显示这句。
    public var error: String?
    public var startedAt: Date?
    public var requestCount: Int

    public init(isRunning: Bool = false,
                port: UInt16 = 0,
                ipv4Bound: Bool = false,
                ipv6Bound: Bool = false,
                error: String? = nil,
                startedAt: Date? = nil,
                requestCount: Int = 0) {
        self.isRunning = isRunning
        self.port = port
        self.ipv4Bound = ipv4Bound
        self.ipv6Bound = ipv6Bound
        self.error = error
        self.startedAt = startedAt
        self.requestCount = requestCount
    }

    /// 界面上「本机地址」那一行。两个栈都通才算可用。
    public var localAddress: String? {
        guard isRunning, ipv4Bound, ipv6Bound else { return nil }
        return "http://127.0.0.1:\(port)/"
    }

    public var ipv6Address: String? {
        guard isRunning, ipv6Bound else { return nil }
        return "http://[::1]:\(port)/"
    }
}

// MARK: - 服务

/// 双栈本机 HTTP 服务。**只绑回环**，只读。
@MainActor
public final class MiniUptimeWebServer: ObservableObject {

    public static let shared = MiniUptimeWebServer()

    /// 默认端口。挑 8787 是因为它不像 8080/3000 那样容易和别人撞。
    nonisolated public static let defaultPort: UInt16 = 8787

    @Published public private(set) var state = MiniUptimeWebServerState()

    /// 页面数据来源。默认读 `MiniUptimeService.shared`；测试注入假数据。
    public var monitorsProvider: @MainActor () -> [MiniUptimeMonitor]
    /// 页面语言。默认跟界面语言一致。
    public var translator: @MainActor (String) -> String
    public var languageCode: @MainActor () -> String

    private var ipv4Listener: NWListener?
    private var ipv6Listener: NWListener?
    private var isStarting = false
    private var connections: Set<ObjectIdentifier> = []

    /// **必须是串行队列。** Network.framework 对 `start(queue:)` 传进来的队列
    /// 有硬要求：并发队列会让监听器直接在 `.failed` 里报
    /// `POSIXErrorCode(rawValue: 22): Invalid argument` —— 看起来像端口不合法，
    /// 实际是队列用错了。两个监听器共用这一条串行队列没有问题。
    private static let queue = DispatchQueue(
        label: "com.skyc8266.deepsleep.miniuptime.web",
        qos: .userInitiated)

    public init(
        monitorsProvider: @escaping @MainActor () -> [MiniUptimeMonitor] = {
            MiniUptimeService.shared.monitors
        },
        translator: @escaping @MainActor (String) -> String = { L10n.t($0) },
        languageCode: @escaping @MainActor () -> String = {
            L10n.shared.language.rawValue
        }
    ) {
        self.monitorsProvider = monitorsProvider
        self.translator = translator
        self.languageCode = languageCode
    }

    // MARK: 起停

    /// 幂等启动。端口传 0 表示由系统挑一个（两栈用同一个）。
    public func start(port: UInt16 = MiniUptimeWebServer.defaultPort) {
        guard !state.isRunning, !isStarting else { return }
        isStarting = true
        state = MiniUptimeWebServerState(port: port)

        Task { @MainActor in
            defer { self.isStarting = false }
            do {
                let bound = try await self.bindDualStack(requestedPort: port)
                self.ipv4Listener = bound.ipv4
                self.ipv6Listener = bound.ipv6
                self.state = MiniUptimeWebServerState(
                    isRunning: true,
                    port: bound.port,
                    ipv4Bound: true,
                    ipv6Bound: true,
                    error: nil,
                    startedAt: Date(),
                    requestCount: 0)
            } catch {
                // 一个栈起不来就整体失败：不留半个服务，也不留「其实能用」的错觉。
                self.stopListeners()
                self.state = MiniUptimeWebServerState(
                    port: port,
                    error: (error as? MiniUptimeWebServerFailure)?.message
                        ?? L10n.f("本机服务启动失败：{0}", shortText(error.localizedDescription)))
            }
        }
    }

    public func stop() {
        guard state.isRunning || isStarting else { return }
        stopListeners()
        state = MiniUptimeWebServerState()
    }

    private func stopListeners() {
        ipv4Listener?.cancel()
        ipv6Listener?.cancel()
        ipv4Listener = nil
        ipv6Listener = nil
    }

    /// 绑两个监听器，两个都 ready 才算成功。
    private func bindDualStack(requestedPort: UInt16) async throws
        -> (ipv4: NWListener, ipv6: NWListener, port: UInt16) {

        // `newConnectionHandler` 必须在 start 之前挂上：挂之前 start 的监听器
        // 会直接在 `.failed` 里报 `EINVAL (22)`，看起来像端口参数不对。
        let onConnection: @Sendable (NWConnection) -> Void = { [weak self] connection in
            guard let self else {
                connection.cancel()
                return
            }
            Task { @MainActor in self.accept(connection) }
        }

        let ipv4 = try await Self.makeReadyListener(host: "127.0.0.1",
                                                    port: requestedPort,
                                                    onConnection: onConnection)
        let resolvedPort = requestedPort == 0
            ? (ipv4.listener.port?.rawValue ?? 0)
            : requestedPort

        let ipv6: ReadyListener
        do {
            ipv6 = try await Self.makeReadyListener(host: "::1",
                                                    port: resolvedPort,
                                                    onConnection: onConnection)
        } catch {
            ipv4.listener.cancel()
            throw MiniUptimeWebServerFailure.ipv6(error as? MiniUptimeWebServerFailure)
        }

        return (ipv4.listener, ipv6.listener, resolvedPort)
    }

    // MARK: 请求处理

    private func accept(_ connection: NWConnection) {
        let identifier = ObjectIdentifier(connection)
        connections.insert(identifier)
        connection.start(queue: Self.queue)

        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in self?.connections.remove(identifier) }
            default:
                break
            }
        }

        readRequest(connection, accumulated: Data())
    }

    private nonisolated func readRequest(_ connection: NWConnection, accumulated: Data) {
        // 捕获 self 是强引用：连接活多久就活多久（一次请求内）。
        // 用 weak 反而会因为外面这层闭包已经强引用而报「强弱不一致」。
        connection.receive(minimumIncompleteLength: 1,
                           maximumLength: MiniUptimeWebRequestParser.maximumHeaderBytes) {
            [self] data, _, isComplete, error in
            var buffer = accumulated
            if let data { buffer.append(data) }

            if let parsed = MiniUptimeWebRequestParser.parseHead(buffer) {
                switch parsed {
                case .success(let request):
                    Task { @MainActor in
                        let response = self.makeResponse(request, headOnly: request.method == "HEAD")
                        connection.send(content: response, completion: .contentProcessed { _ in
                            connection.cancel()
                        })
                    }
                case .failure(let failure):
                    let response = Self.rawResponse(status: 400,
                                                    reason: "Bad Request",
                                                    contentType: "application/json; charset=utf-8",
                                                    body: MiniUptimeWebRenderer.errorJSON(failure.message),
                                                    headOnly: false)
                    connection.send(content: response, completion: .contentProcessed { _ in
                        connection.cancel()
                    })
                }
                return
            }

            if error != nil || isComplete || buffer.count >= MiniUptimeWebRequestParser.maximumHeaderBytes {
                connection.cancel()
                return
            }
            self.readRequest(connection, accumulated: buffer)
        }
    }

    /// 拼响应。**在 MainActor 上跑**：它要读服务里的监控列表。
    private func makeResponse(_ request: MiniUptimeWebRequestParser.Request,
                              headOnly: Bool) -> Data {
        state.requestCount += 1
        let payload = MiniUptimeWebPayload.make(from: monitorsProvider())
        let route = MiniUptimeWebRouter.route(method: request.method, path: request.path)

        switch route {
        case .health:
            return Self.rawResponse(status: 200, reason: "OK",
                                    contentType: "application/json; charset=utf-8",
                                    body: MiniUptimeWebRenderer.healthJSON(state: state),
                                    headOnly: headOnly)
        case .statusJSON:
            return Self.rawResponse(status: 200, reason: "OK",
                                    contentType: "application/json; charset=utf-8",
                                    body: MiniUptimeWebRenderer.statusJSON(payload: payload,
                                                                           state: state),
                                    headOnly: headOnly)
        case .page:
            // U3 只有端点，页面在 U4 加。这里先回一行纯文本，
            // 保证路由与响应链路本身就是通的。
            return Self.rawResponse(status: 200, reason: "OK",
                                    contentType: "text/plain; charset=utf-8",
                                    body: Data("Mini Uptime".utf8),
                                    headOnly: headOnly)
        case .notFound:
            return Self.rawResponse(status: 404, reason: "Not Found",
                                    contentType: "application/json; charset=utf-8",
                                    body: MiniUptimeWebRenderer.errorJSON(L10n.t("没有这个页面")),
                                    headOnly: headOnly)
        case .methodNotAllowed:
            return Self.rawResponse(status: 405, reason: "Method Not Allowed",
                                    contentType: "application/json; charset=utf-8",
                                    body: MiniUptimeWebRenderer.errorJSON(L10n.t("只支持 GET 和 HEAD")),
                                    headOnly: headOnly,
                                    extraHeaders: ["Allow": "GET, HEAD"])
        }
    }

    /// 拼一份完整的 HTTP/1.1 响应。不缓存，回完就断。
    nonisolated static func rawResponse(status: Int,
                            reason: String,
                            contentType: String,
                            body: Data,
                            headOnly: Bool,
                            extraHeaders: [String: String] = [:]) -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: \(contentType)\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Cache-Control: no-store, max-age=0\r\n"
        head += "Connection: close\r\n"
        head += "X-Content-Type-Options: nosniff\r\n"
        for (key, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            head += "\(key): \(value)\r\n"
        }
        head += "\r\n"

        var response = Data(head.utf8)
        if !headOnly { response.append(body) }
        return response
    }
}

// MARK: - 绑定

/// 已经 ready 的监听器。
private struct ReadyListener {
    let listener: NWListener
}

/// 启动失败时带人话原因的错误。
indirect enum MiniUptimeWebServerFailure: Error {
    case ipv4(MiniUptimeWebServerFailure?)
    case ipv6(MiniUptimeWebServerFailure?)
    case portInUse(UInt16)
    case permissionDenied(UInt16)
    case bind(String)

    var message: String {
        switch self {
        case .ipv4(let inner):
            return L10n.f("IPv4 回环监听失败：{0}", inner?.message ?? L10n.t("未知原因"))
        case .ipv6(let inner):
            return L10n.f("IPv6 回环监听失败：{0}", inner?.message ?? L10n.t("未知原因"))
        case .portInUse(let port):
            return L10n.f("端口 {0} 已被占用", port)
        case .permissionDenied(let port):
            return L10n.f("没有权限监听端口 {0}", port)
        case .bind(let reason):
            return reason
        }
    }
}

extension MiniUptimeWebServer {

    /// 建一个绑在指定回环地址上的监听器，等到 ready 才返回。
    fileprivate static func makeReadyListener(
        host: String,
        port: UInt16,
        onConnection: @escaping @Sendable (NWConnection) -> Void
    ) async throws -> ReadyListener {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host(host),
            port: NWEndpoint.Port(rawValue: port) ?? .any)

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            throw failure(for: error, port: port)
        }
        listener.newConnectionHandler = onConnection

        let outcome = await withCheckedContinuation {
            (continuation: CheckedContinuation<Result<Void, MiniUptimeWebServerFailure>, Never>) in
            let gate = OneShot()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if gate.claim() { continuation.resume(returning: .success(())) }
                case .failed(let error):
                    if gate.claim() {
                        continuation.resume(returning: .failure(failure(for: error, port: port)))
                    }
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }

        switch outcome {
        case .success:
            return ReadyListener(listener: listener)
        case .failure(let error):
            listener.cancel()
            throw error
        }
    }

    fileprivate nonisolated static func failure(for error: Error,
                                    port: UInt16) -> MiniUptimeWebServerFailure {
        if let nwError = error as? NWError, case .posix(let code) = nwError {
            switch code {
            case .EADDRINUSE: return .portInUse(port)
            case .EACCES: return .permissionDenied(port)
            default: break
            }
        }
        return .bind(L10n.f("监听失败：{0}", shortText(error.localizedDescription)))
    }
}
