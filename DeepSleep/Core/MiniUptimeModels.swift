//
//  MiniUptimeModels.swift
//  Deep Sleep
//
//  Mini Uptime 的模型、校验与纯规则。**这一层不做任何 I/O**，
//  探测、循环、HTTP 服务都在别的文件里，测试也只在这里构造数据。
//
//  为什么把规则单独拆出来：状态判定（连续失败几次算故障、连续成功几次算恢复）、
//  重试次数、历史容量这些东西一旦写进循环里，就只能靠「起服务、等几十秒、
//  看界面对不对」来验证 —— 而这类 bug 的表现是「偶尔看起来正常」，
//  等出来的结论不可靠。拆成纯函数之后，给定输入必须给同样输出。
//
//  两种「不健康」要分开：`isEnabled == false` 是用户暂停（不探测、不算故障），
//  `status == .down` 是探测连续失败。界面上这两种的措辞不同，
//  混成一个布尔值会让「暂停的监控」看起来像「挂了」，那是给用户添麻烦。
//

import Foundation

// MARK: - 探测类型

/// 监控类型。
public enum MiniUptimeProbeKind: String, Codable, CaseIterable, Sendable {
    /// HTTP / HTTPS。`target` 可写完整 URL，也可写主机名，端口与路径走单独字段。
    case http
    /// TCP 端口连通性。`port` 必填。
    case tcp
    /// ICMP。按地址族选 `ping` 或 `ping6`。
    case ping
    /// DNS 查询。按地址族查 A 或 AAAA 记录。
    case dns

    public var displayName: String {
        switch self {
        case .http: return L10n.t("HTTP / HTTPS")
        case .tcp:  return L10n.t("TCP 端口")
        case .ping: return L10n.t("Ping")
        case .dns:  return L10n.t("DNS 记录")
        }
    }

    /// 这类探测是否需要端口。校验和界面都用它，避免两处各写一遍。
    public var requiresPort: Bool { self == .tcp }
}

// MARK: - 地址族

/// 地址族。`automatic` 交给系统解析（HTTP / TCP / DNS 默认行为）；
/// 明确选 v4 / v6 时只按那一族解析，失败就是失败，不偷偷换一族重试。
public enum MiniUptimeAddressFamily: String, Codable, CaseIterable, Sendable {
    case automatic
    case ipv4
    case ipv6

    public var displayName: String {
        switch self {
        case .automatic: return L10n.t("自动（IPv4 + IPv6）")
        case .ipv4:      return L10n.t("仅 IPv4")
        case .ipv6:      return L10n.t("仅 IPv6")
        }
    }

    /// DNS 查询的记录类型。自动时查 A，与系统解析器的默认偏好一致。
    public var dnsRecordType: String {
        self == .ipv6 ? "AAAA" : "A"
    }

    /// 给 URLSession / URLComponents 用的地址族限制。
    public var internetProtocol: Int? {
        switch self {
        case .automatic: return nil
        case .ipv4: return 4
        case .ipv6: return 6
        }
    }
}

// MARK: - 监控配置

/// 一条监控的配置。可编码，直接落盘。
public struct MiniUptimeMonitorConfig: Codable, Identifiable, Equatable, Sendable {

    public var id: UUID
    public var name: String
    public var kind: MiniUptimeProbeKind
    /// URL、主机名或 IP 字面量。IPv6 字面量可带方括号，解析时去掉。
    public var target: String
    /// TCP 必填；HTTP 可空（空则取 URL 里的端口，再空则按 scheme 默认）。
    public var port: Int?
    /// HTTP 路径。空表示 `/`。
    public var path: String
    public var addressFamily: MiniUptimeAddressFamily
    /// 探测间隔（秒）。
    public var intervalSeconds: Int
    /// 单次探测超时（秒）。必须小于间隔，否则一轮跑不完下一轮又开始。
    public var timeoutSeconds: Int
    /// 单轮失败后的立即重试次数（不含第一次）。
    public var retries: Int
    /// 重试之间的等待（秒）。
    public var retryDelaySeconds: Int
    /// 连续失败多少次算故障。
    public var failureThreshold: Int
    /// 连续成功多少次算恢复。
    public var recoveryThreshold: Int
    /// 用户暂停开关。暂停后不探测、不改状态。
    public var isEnabled: Bool
    /// 状态变成故障时要不要发本机通知。
    public var notifyOnDown: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        kind: MiniUptimeProbeKind,
        target: String,
        port: Int? = nil,
        path: String = "",
        addressFamily: MiniUptimeAddressFamily = .automatic,
        intervalSeconds: Int = 60,
        timeoutSeconds: Int = 10,
        retries: Int = 0,
        retryDelaySeconds: Int = 2,
        failureThreshold: Int = 2,
        recoveryThreshold: Int = 1,
        isEnabled: Bool = true,
        notifyOnDown: Bool = true
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.target = target
        self.port = port
        self.path = path
        self.addressFamily = addressFamily
        self.intervalSeconds = intervalSeconds
        self.timeoutSeconds = timeoutSeconds
        self.retries = retries
        self.retryDelaySeconds = retryDelaySeconds
        self.failureThreshold = failureThreshold
        self.recoveryThreshold = recoveryThreshold
        self.isEnabled = isEnabled
        self.notifyOnDown = notifyOnDown
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, kind, target, port, path, addressFamily
        case intervalSeconds, timeoutSeconds, retries, retryDelaySeconds
        case failureThreshold, recoveryThreshold, isEnabled, notifyOnDown
    }

    /// 手写解码：旧存档里缺字段时补默认值，而不是整份丢弃。
    ///
    /// 缺字段会让 `JSONDecoder` 抛错，而调用方通常只把错误写进日志 ——
    /// 表现就是「升级之后监控列表空了」。逐字段兜底比整份解码失败温和。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let fallback = MiniUptimeMonitorConfig.empty
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? fallback.name
        kind = try container.decodeIfPresent(MiniUptimeProbeKind.self, forKey: .kind) ?? fallback.kind
        target = try container.decodeIfPresent(String.self, forKey: .target) ?? fallback.target
        port = try container.decodeIfPresent(Int.self, forKey: .port)
        path = try container.decodeIfPresent(String.self, forKey: .path) ?? fallback.path
        addressFamily = try container.decodeIfPresent(
            MiniUptimeAddressFamily.self, forKey: .addressFamily) ?? fallback.addressFamily
        intervalSeconds = try container.decodeIfPresent(
            Int.self, forKey: .intervalSeconds) ?? fallback.intervalSeconds
        timeoutSeconds = try container.decodeIfPresent(
            Int.self, forKey: .timeoutSeconds) ?? fallback.timeoutSeconds
        retries = try container.decodeIfPresent(Int.self, forKey: .retries) ?? fallback.retries
        retryDelaySeconds = try container.decodeIfPresent(
            Int.self, forKey: .retryDelaySeconds) ?? fallback.retryDelaySeconds
        failureThreshold = try container.decodeIfPresent(
            Int.self, forKey: .failureThreshold) ?? fallback.failureThreshold
        recoveryThreshold = try container.decodeIfPresent(
            Int.self, forKey: .recoveryThreshold) ?? fallback.recoveryThreshold
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        notifyOnDown = try container.decodeIfPresent(Bool.self, forKey: .notifyOnDown) ?? true
    }

    /// 新建监控时的空壳（界面「添加」用）。
    public static let empty = MiniUptimeMonitorConfig(
        name: "",
        kind: .http,
        target: "",
        port: nil,
        path: "",
        addressFamily: .automatic,
        intervalSeconds: 60,
        timeoutSeconds: 10,
        retries: 0,
        retryDelaySeconds: 2,
        failureThreshold: 2,
        recoveryThreshold: 1,
        isEnabled: true,
        notifyOnDown: true)
}

// MARK: - 校验

/// 配置不合法的那一条。
public enum MiniUptimeValidationError: String, Error, Equatable, Sendable {
    case emptyName
    case nameTooLong
    case emptyTarget
    case targetContainsIllegalCharacters
    case invalidTarget
    case invalidPort
    case portRequired
    case invalidPath
    case intervalOutOfRange
    case timeoutOutOfRange
    case timeoutNotShorterThanInterval
    case retriesOutOfRange
    case retryDelayOutOfRange
    case failureThresholdOutOfRange
    case recoveryThresholdOutOfRange

    /// 给界面看的说明。写成句子而不是代号 —— 用户看到的是这句。
    public var message: String {
        switch self {
        case .emptyName: return L10n.t("名称不能为空")
        case .nameTooLong: return L10n.t("名称最多 60 个字符")
        case .emptyTarget: return L10n.t("目标不能为空")
        case .targetContainsIllegalCharacters: return L10n.t("目标只能包含字母、数字、点、连字符、下划线、冒号和方括号")
        case .invalidTarget: return L10n.t("目标不是合法的地址或域名")
        case .invalidPort: return L10n.t("端口必须在 1 到 65535 之间")
        case .portRequired: return L10n.t("TCP 监控必须填端口")
        case .invalidPath: return L10n.t("路径必须以 / 开头，且不含空格")
        case .intervalOutOfRange: return L10n.t("间隔必须在 5 到 86400 秒之间")
        case .timeoutOutOfRange: return L10n.t("超时必须在 1 到 120 秒之间")
        case .timeoutNotShorterThanInterval: return L10n.t("超时必须短于间隔")
        case .retriesOutOfRange: return L10n.t("重试次数必须在 0 到 5 之间")
        case .retryDelayOutOfRange: return L10n.t("重试间隔必须在 0 到 60 秒之间")
        case .failureThresholdOutOfRange: return L10n.t("失败阈值必须在 1 到 10 次之间")
        case .recoveryThresholdOutOfRange: return L10n.t("恢复阈值必须在 1 到 10 次之间")
        }
    }
}

/// 配置校验。全部是纯函数，界面与持久化两边都调同一份，
/// 免得「界面拦住了但存档里躺着非法值」这种两头不一致。
public enum MiniUptimeValidator {

    public static let intervalRange = 5...86400
    public static let timeoutRange = 1...120
    public static let retriesRange = 0...5
    public static let retryDelayRange = 0...60
    public static let thresholdRange = 1...10
    public static let nameMaxLength = 60
    public static let portRange = 1...65535

    /// 目标里不允许出现的字符：空白、控制字符，以及会在 shell 或 URL 拼接里
    /// 改变语义的符号。
    ///
    /// 这里不做「过滤危险字符」——那种做法总有漏的。真正拦住注入的是两件事：
    /// 子进程只用参数数组（从不经过 shell），以及主机名的白名单解析
    /// （见 `MiniUptimeTargetParser.normalizedHost`）。这一层只是提前把
    /// 明显不合法的输入挡在保存之前，让用户看到一句人话，而不是等探测失败。
    static let forbiddenTargetCharacters = CharacterSet(
        charactersIn: " \t\n\r\u{0B}\u{0C};|$`<>\"'\\")

    public static func validate(_ config: MiniUptimeMonitorConfig) -> [MiniUptimeValidationError] {
        var errors: [MiniUptimeValidationError] = []

        let trimmedName = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { errors.append(.emptyName) }
        if trimmedName.count > nameMaxLength { errors.append(.nameTooLong) }

        let trimmedTarget = config.target.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTarget.isEmpty {
            errors.append(.emptyTarget)
        } else if trimmedTarget.unicodeScalars.contains(where: {
            forbiddenTargetCharacters.contains($0)
        }) {
            errors.append(.targetContainsIllegalCharacters)
        } else if MiniUptimeTargetParser.parse(config) == nil {
            errors.append(.invalidTarget)
        }

        if config.kind.requiresPort {
            if let port = config.port {
                if !portRange.contains(port) { errors.append(.invalidPort) }
            } else {
                errors.append(.portRequired)
            }
        } else if let port = config.port, !portRange.contains(port) {
            errors.append(.invalidPort)
        }

        if !config.path.isEmpty, !isValidPath(config.path) { errors.append(.invalidPath) }

        if !intervalRange.contains(config.intervalSeconds) { errors.append(.intervalOutOfRange) }
        if !timeoutRange.contains(config.timeoutSeconds) { errors.append(.timeoutOutOfRange) }
        if config.timeoutSeconds >= config.intervalSeconds { errors.append(.timeoutNotShorterThanInterval) }
        if !retriesRange.contains(config.retries) { errors.append(.retriesOutOfRange) }
        if !retryDelayRange.contains(config.retryDelaySeconds) { errors.append(.retryDelayOutOfRange) }
        if !thresholdRange.contains(config.failureThreshold) { errors.append(.failureThresholdOutOfRange) }
        if !thresholdRange.contains(config.recoveryThreshold) { errors.append(.recoveryThresholdOutOfRange) }

        return errors
    }

    public static func isValid(_ config: MiniUptimeMonitorConfig) -> Bool {
        validate(config).isEmpty
    }

    /// 把越界值夹回合法范围。界面上滑动条已经在夹，但存档与导入的数据不保证，
    /// 落盘之前再夹一遍。
    public static func sanitized(_ config: MiniUptimeMonitorConfig) -> MiniUptimeMonitorConfig {
        var result = config
        result.name = String(
            config.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix(nameMaxLength))
        result.target = config.target.trimmingCharacters(in: .whitespacesAndNewlines)
        result.intervalSeconds = min(max(config.intervalSeconds, intervalRange.lowerBound),
                                     intervalRange.upperBound)
        result.timeoutSeconds = min(max(config.timeoutSeconds, timeoutRange.lowerBound),
                                    min(timeoutRange.upperBound,
                                        max(1, result.intervalSeconds - 1)))
        result.retries = min(max(config.retries, retriesRange.lowerBound), retriesRange.upperBound)
        result.retryDelaySeconds = min(max(config.retryDelaySeconds, retryDelayRange.lowerBound),
                                       retryDelayRange.upperBound)
        result.failureThreshold = min(max(config.failureThreshold, thresholdRange.lowerBound),
                                      thresholdRange.upperBound)
        result.recoveryThreshold = min(max(config.recoveryThreshold, thresholdRange.lowerBound),
                                       thresholdRange.upperBound)
        if let port = config.port {
            result.port = min(max(port, portRange.lowerBound), portRange.upperBound)
        }
        if !result.path.isEmpty, !isValidPath(result.path) {
            result.path = result.path.hasPrefix("/") ? "/" + sanitizedPathTail(result.path) : ""
        }
        return result
    }

    static func isValidPath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.contains(" ") else { return false }
        return !path.unicodeScalars.contains { forbiddenTargetCharacters.contains($0) }
    }

    static func sanitizedPathTail(_ path: String) -> String {
        path.filter { $0 != " " }
    }
}

// MARK: - 目标解析

/// 解析后的目标。探测层只吃这个结构，不自己再拆字符串 ——
/// 三处各拆一遍的话，IPv6 方括号这类细节迟早有一处漏掉。
public struct MiniUptimeResolvedTarget: Equatable, Sendable {
    public var kind: MiniUptimeProbeKind
    /// 去掉方括号的主机名或 IP 字面量。
    public var host: String
    public var port: Int?
    public var path: String
    /// `http` / `https`；其余类型为空串。
    public var scheme: String
    /// 主机本身是不是 IPv6 字面量（含冒号）。
    public var isLiteralIPv6: Bool
    /// 完整 URL，仅 http 类型有。
    public var urlString: String?

    public init(kind: MiniUptimeProbeKind,
                host: String,
                port: Int? = nil,
                path: String = "",
                scheme: String = "",
                isLiteralIPv6: Bool = false,
                urlString: String? = nil) {
        self.kind = kind
        self.host = host
        self.port = port
        self.path = path
        self.scheme = scheme
        self.isLiteralIPv6 = isLiteralIPv6
        self.urlString = urlString
    }
}

public enum MiniUptimeTargetParser {

    /// 解析失败返回 nil（校验据此报 `invalidTarget`）。
    public static func parse(_ config: MiniUptimeMonitorConfig) -> MiniUptimeResolvedTarget? {
        let raw = config.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        switch config.kind {
        case .http:
            return parseHTTP(config: config, raw: raw)
        case .tcp:
            guard let port = config.port, MiniUptimeValidator.portRange.contains(port),
                  let host = normalizedHost(raw, allowBrackets: true) else { return nil }
            return MiniUptimeResolvedTarget(
                kind: .tcp, host: host, port: port,
                isLiteralIPv6: host.contains(":"))
        case .ping, .dns:
            guard let host = normalizedHost(raw, allowBrackets: true) else { return nil }
            return MiniUptimeResolvedTarget(
                kind: config.kind, host: host,
                isLiteralIPv6: host.contains(":"))
        }
    }

    private static func parseHTTP(config: MiniUptimeMonitorConfig,
                                  raw: String) -> MiniUptimeResolvedTarget? {
        var scheme = "http"
        var working = raw
        if let range = raw.range(of: "://") {
            scheme = String(raw[raw.startIndex..<range.lowerBound]).lowercased()
            guard scheme == "http" || scheme == "https" else { return nil }
            working = String(raw[range.upperBound...])
        }

        // 有路径写进 target 的情况：主机部分截到第一个 /。
        var tail = ""
        if let slash = working.firstIndex(of: "/") {
            tail = String(working[slash...])
            working = String(working[working.startIndex..<slash])
        }

        var explicitPort: Int?
        if working.hasPrefix("[") {
            // [::1]:8080
            guard let closing = working.firstIndex(of: "]") else { return nil }
            let inner = String(working[working.index(after: working.startIndex)..<closing])
            guard !inner.isEmpty else { return nil }
            let after = working[working.index(after: closing)...]
            if after.hasPrefix(":") {
                guard let value = Int(after.dropFirst()) else { return nil }
                explicitPort = value
            } else if !after.isEmpty {
                return nil
            }
            working = inner
        } else if working.filter({ $0 == ":" }).count == 1 {
            let parts = working.split(separator: ":", maxSplits: 1,
                                      omittingEmptySubsequences: false)
            guard parts.count == 2, let value = Int(parts[1]) else { return nil }
            explicitPort = value
            working = String(parts[0])
        }

        guard let host = normalizedHost(working, allowBrackets: false) else { return nil }

        let port = config.port ?? explicitPort ?? (scheme == "https" ? 443 : 80)
        guard MiniUptimeValidator.portRange.contains(port) else { return nil }

        var path = config.path
        if path.isEmpty { path = tail.isEmpty ? "/" : tail }
        if !path.hasPrefix("/") { return nil }
        if path.contains(" ") { return nil }

        let isV6 = host.contains(":")
        let hostPart = isV6 ? "[\(host)]" : host
        let defaultPort = scheme == "https" ? 443 : 80
        let portPart = port == defaultPort ? "" : ":\(port)"
        let urlString = "\(scheme)://\(hostPart)\(portPart)\(path)"

        return MiniUptimeResolvedTarget(
            kind: .http,
            host: host,
            port: port,
            path: path,
            scheme: scheme,
            isLiteralIPv6: isV6,
            urlString: urlString)
    }

    /// 主机名白名单：字母、数字、点、连字符、下划线，以及 IPv6 的冒号与百分号
    /// （链路本地地址会带 `%en0` 这种 scope）。可选去掉方括号。
    static func normalizedHost(_ raw: String, allowBrackets: Bool) -> String? {
        var host = raw
        if host.hasPrefix("["), host.hasSuffix("]"), allowBrackets {
            host = String(host.dropFirst().dropLast())
        }
        guard !host.isEmpty, host.count <= 253 else { return nil }

        let allowed = CharacterSet(
            charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_%")
        let ipv6Allowed = allowed.union(CharacterSet(charactersIn: ":"))
        let charset = host.contains(":") ? ipv6Allowed : allowed
        guard !host.unicodeScalars.contains(where: { !charset.contains($0) }) else { return nil }

        // 纯数字但不是合法端口形状的（比如 999999999）当非法目标。
        if host.allSatisfy({ $0.isNumber }), Int(host) == nil { return nil }
        return host
    }
}

// MARK: - 探测结果

/// 一次探测的结果。
public struct MiniUptimeProbeResult: Codable, Equatable, Sendable {
    public var monitorID: UUID
    public var timestamp: Date
    public var kind: MiniUptimeProbeKind
    public var succeeded: Bool
    /// 往返毫秒。失败时也记录（等于超时或失败的耗时），界面据此显示「卡了多久」。
    public var latencyMilliseconds: Double
    /// 成功时是状态码 / 解析到的地址 / 记录条数；失败时是原因。
    public var detail: String

    public init(monitorID: UUID,
                timestamp: Date,
                kind: MiniUptimeProbeKind,
                succeeded: Bool,
                latencyMilliseconds: Double,
                detail: String) {
        self.monitorID = monitorID
        self.timestamp = timestamp
        self.kind = kind
        self.succeeded = succeeded
        self.latencyMilliseconds = latencyMilliseconds
        self.detail = detail
    }
}

// MARK: - 状态机

/// 监控状态。`pending` 是「还没测过」，与 `down` 不同 ——
/// 刚添加的监控不该立刻显示成故障。
public enum MiniUptimeStatus: String, Codable, Sendable {
    case pending
    case up
    case down

    public var displayName: String {
        switch self {
        case .pending: return L10n.t("等待首次探测")
        case .up:      return L10n.t("正常")
        case .down:    return L10n.t("故障")
        }
    }
}

/// 状态转换与连续计数。
///
/// 规则（这几条是需求里「失败重试 / 状态、恢复」的落点，改之前先看测试）：
///
///  - 成功：连续失败清零、连续成功 +1。`pending` 第一次成功直接转 `up`；
///    `down` 要连续成功到 `recoveryThreshold` 才转 `up`（避免抖动一次就宣布恢复）。
///  - 失败：连续成功清零、连续失败 +1。`up` 与 `pending` 都在连续失败达到
///    `failureThreshold` 时转 `down`；`down` 保持 `down`。
///  - 阈值小于 1 时按 1 处理（下一次就切换），不因为配置脏了就不切换。
public struct MiniUptimeTransition: Codable, Equatable, Sendable {

    public private(set) var status: MiniUptimeStatus
    public private(set) var consecutiveSuccesses: Int
    public private(set) var consecutiveFailures: Int

    public init(status: MiniUptimeStatus = .pending,
                consecutiveSuccesses: Int = 0,
                consecutiveFailures: Int = 0) {
        self.status = status
        self.consecutiveSuccesses = consecutiveSuccesses
        self.consecutiveFailures = consecutiveFailures
    }

    private enum CodingKeys: String, CodingKey {
        case status, consecutiveSuccesses, consecutiveFailures
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = try container.decodeIfPresent(MiniUptimeStatus.self, forKey: .status) ?? .pending
        consecutiveSuccesses = try container.decodeIfPresent(
            Int.self, forKey: .consecutiveSuccesses) ?? 0
        consecutiveFailures = try container.decodeIfPresent(
            Int.self, forKey: .consecutiveFailures) ?? 0
    }

    /// 记录一次结果，返回记录后的状态。
    @discardableResult
    public mutating func record(success: Bool,
                                failureThreshold: Int,
                                recoveryThreshold: Int) -> MiniUptimeStatus {
        let failLimit = max(1, failureThreshold)
        let recoverLimit = max(1, recoveryThreshold)

        if success {
            consecutiveSuccesses += 1
            consecutiveFailures = 0
            switch status {
            case .pending:
                status = .up
            case .down:
                if consecutiveSuccesses >= recoverLimit { status = .up }
            case .up:
                break
            }
        } else {
            consecutiveFailures += 1
            consecutiveSuccesses = 0
            switch status {
            case .pending, .up:
                if consecutiveFailures >= failLimit { status = .down }
            case .down:
                break
            }
        }
        return status
    }

    /// 用户暂停 / 恢复时复位连续计数：暂停期间的空白不参与判定。
    public mutating func resetCounters() {
        consecutiveSuccesses = 0
        consecutiveFailures = 0
    }

    public var isHealthy: Bool { status == .up }
}

// MARK: - 维护事件

/// 维护窗口。发布后窗口内该监控的失败不算故障、不发通知，历史样本标成黄色。
public struct MiniUptimeMaintenanceEvent: Codable, Identifiable, Equatable, Sendable {

    public var id: UUID
    public var title: String
    public var note: String
    public var startsAt: Date
    public var endsAt: Date
    /// 空数组表示应用到全部监控。
    public var monitorIDs: [UUID]
    public var createdAt: Date

    public init(id: UUID = UUID(),
                title: String,
                note: String = "",
                startsAt: Date,
                endsAt: Date,
                monitorIDs: [UUID] = [],
                createdAt: Date = Date()) {
        self.id = id
        self.title = title
        self.note = note
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.monitorIDs = monitorIDs
        self.createdAt = createdAt
    }

    public func applies(to monitorID: UUID) -> Bool {
        monitorIDs.isEmpty || monitorIDs.contains(monitorID)
    }

    /// 起点包含在窗口里，终点不包含：相邻两个窗口不会重叠一秒。
    public func isActive(at date: Date) -> Bool {
        startsAt <= date && date < endsAt
    }

    public func phase(at date: Date) -> MiniUptimeMaintenancePhase {
        if date < startsAt { return .scheduled }
        if date >= endsAt { return .ended }
        return .active
    }
}

public enum MiniUptimeMaintenancePhase: String, Sendable {
    case scheduled
    case active
    case ended

    public var displayName: String {
        switch self {
        case .scheduled: return L10n.t("计划中")
        case .active: return L10n.t("进行中")
        case .ended: return L10n.t("已结束")
        }
    }
}

public enum MiniUptimeMaintenanceValidationError: String, Error, Equatable, Sendable {
    case emptyTitle
    case titleTooLong
    case noteTooLong
    case endsNotAfterStarts

    public var message: String {
        switch self {
        case .emptyTitle: return L10n.t("维护标题不能为空")
        case .titleTooLong: return L10n.t("维护标题最多 60 个字符")
        case .noteTooLong: return L10n.t("维护说明最多 200 个字符")
        case .endsNotAfterStarts: return L10n.t("结束时间必须晚于开始时间")
        }
    }
}

public enum MiniUptimeMaintenanceValidator {
    public static let titleMaxLength = 60
    public static let noteMaxLength = 200

    public static func sanitized(_ event: MiniUptimeMaintenanceEvent) -> MiniUptimeMaintenanceEvent {
        var result = event
        result.title = String(
            event.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(titleMaxLength))
        result.note = String(
            event.note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(noteMaxLength))
        return result
    }

    public static func validate(_ event: MiniUptimeMaintenanceEvent)
        -> [MiniUptimeMaintenanceValidationError] {
        var errors: [MiniUptimeMaintenanceValidationError] = []
        let title = event.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty { errors.append(.emptyTitle) }
        if title.count > titleMaxLength { errors.append(.titleTooLong) }
        if event.note.trimmingCharacters(in: .whitespacesAndNewlines).count > noteMaxLength {
            errors.append(.noteTooLong)
        }
        if event.endsAt <= event.startsAt { errors.append(.endsNotAfterStarts) }
        return errors
    }
}

public enum MiniUptimeMaintenanceRules {
    /// 当前生效的那条维护事件。多条重叠时取最晚开始的那条。
    public static func activeEvent(for monitorID: UUID,
                                   in events: [MiniUptimeMaintenanceEvent],
                                   at date: Date) -> MiniUptimeMaintenanceEvent? {
        events.filter { $0.applies(to: monitorID) && $0.isActive(at: date) }
            .max { $0.startsAt < $1.startsAt }
    }
}

// MARK: - 域名与证书有效期

public struct MiniUptimeExpiryInfo: Codable, Equatable, Sendable {
    public var domainExpiresAt: Date?
    public var certificateExpiresAt: Date?
    public var domainCheckedAt: Date?
    public var certificateCheckedAt: Date?
    public var domainError: String?
    public var certificateError: String?

    public init(domainExpiresAt: Date? = nil,
                certificateExpiresAt: Date? = nil,
                domainCheckedAt: Date? = nil,
                certificateCheckedAt: Date? = nil,
                domainError: String? = nil,
                certificateError: String? = nil) {
        self.domainExpiresAt = domainExpiresAt
        self.certificateExpiresAt = certificateExpiresAt
        self.domainCheckedAt = domainCheckedAt
        self.certificateCheckedAt = certificateCheckedAt
        self.domainError = domainError
        self.certificateError = certificateError
    }
}

public enum MiniUptimeExpiryState: String, Sendable {
    case unknown
    case valid
    case expiringSoon
    case expired
}

public enum MiniUptimeExpiryRules {
    /// 30 天内到期标黄。
    public static let expiringSoonDays = 30
    public static let expiringSoonSeconds: TimeInterval = Double(expiringSoonDays) * 86400
    /// 同一项一天最多查一次。
    public static let refreshInterval: TimeInterval = 24 * 3600

    public static func state(expiresAt: Date?, now: Date) -> MiniUptimeExpiryState {
        guard let expiresAt else { return .unknown }
        let remaining = expiresAt.timeIntervalSince(now)
        if remaining <= 0 { return .expired }
        if remaining <= expiringSoonSeconds { return .expiringSoon }
        return .valid
    }

    public static func daysRemaining(expiresAt: Date, now: Date) -> Int {
        Int(floor(expiresAt.timeIntervalSince(now) / 86400))
    }

    public static func needsRefresh(checkedAt: Date?, now: Date) -> Bool {
        guard let checkedAt else { return true }
        return now.timeIntervalSince(checkedAt) >= refreshInterval
    }
}

// MARK: - 历史

/// 一条历史样本的三档结果：正常（绿）、波动或维护（黄）、故障（红）。
public enum MiniUptimeSampleOutcome: String, Codable, Sendable {
    case ok
    case warning
    case failure

    public var displayName: String {
        switch self {
        case .ok: return L10n.t("正常")
        case .warning: return L10n.t("波动")
        case .failure: return L10n.t("故障")
        }
    }
}

/// 一条历史样本。存的是界面要显示的时间、成没成、花了多久，外加结果档位与维护标记。
public struct MiniUptimeSample: Codable, Equatable, Sendable {
    public var timestamp: Date
    public var isSuccess: Bool
    public var latencyMilliseconds: Double
    /// 失败原因。成功时为空串。
    public var detail: String
    /// 三档结果。旧存档没有这个字段时按成败补。
    public var outcome: MiniUptimeSampleOutcome
    /// 这次探测落在维护窗口里。
    public var isMaintenance: Bool

    public init(timestamp: Date,
                isSuccess: Bool,
                latencyMilliseconds: Double,
                detail: String = "",
                outcome: MiniUptimeSampleOutcome? = nil,
                isMaintenance: Bool = false) {
        self.timestamp = timestamp
        self.isSuccess = isSuccess
        self.latencyMilliseconds = latencyMilliseconds
        self.detail = detail
        self.outcome = outcome ?? (isSuccess ? .ok : .failure)
        self.isMaintenance = isMaintenance
    }

    private enum CodingKeys: String, CodingKey {
        case timestamp, isSuccess, latencyMilliseconds, detail
        case outcome, isMaintenance
    }

    /// 手写解码：早期存档里只有时间与成败，缺延迟、原因、档位与维护标记。
    /// 让整条样本解码失败会把整段历史丢掉,不如按缺省值补。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date()
        isSuccess = try container.decodeIfPresent(Bool.self, forKey: .isSuccess) ?? false
        latencyMilliseconds = try container.decodeIfPresent(
            Double.self, forKey: .latencyMilliseconds) ?? 0
        detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
        outcome = try container.decodeIfPresent(MiniUptimeSampleOutcome.self, forKey: .outcome)
            ?? (isSuccess ? .ok : .failure)
        isMaintenance = try container.decodeIfPresent(Bool.self, forKey: .isMaintenance) ?? false
    }

    public init(result: MiniUptimeProbeResult,
                outcome: MiniUptimeSampleOutcome? = nil,
                isMaintenance: Bool = false) {
        self.init(timestamp: result.timestamp,
                  isSuccess: result.succeeded,
                  latencyMilliseconds: result.latencyMilliseconds,
                  detail: result.detail,
                  outcome: outcome,
                  isMaintenance: isMaintenance)
    }
}

/// 有上限的历史。常驻监控跑一天就是几千条，不封顶会一直涨内存，
/// 而用户能看的历史只有最近这一屏。
public enum MiniUptimeHistoryLimit {
    public static let defaultCapacity = 120
    public static let maxCapacity = 600

    public static func clamp(_ capacity: Int) -> Int {
        min(max(capacity, 1), maxCapacity)
    }
}

public struct MiniUptimeHistory: Codable, Equatable, Sendable {

    public private(set) var samples: [MiniUptimeSample]
    public let capacity: Int

    public init(capacity: Int = MiniUptimeHistoryLimit.defaultCapacity) {
        self.capacity = MiniUptimeHistoryLimit.clamp(capacity)
        self.samples = []
    }

    private enum CodingKeys: String, CodingKey {
        case samples, capacity
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawCapacity = try container.decodeIfPresent(Int.self, forKey: .capacity)
            ?? MiniUptimeHistoryLimit.defaultCapacity
        capacity = MiniUptimeHistoryLimit.clamp(rawCapacity)
        let rawSamples = try container.decodeIfPresent(
            [MiniUptimeSample].self, forKey: .samples) ?? []
        samples = Array(rawSamples.suffix(capacity))
    }

    /// 追加一条，超出容量时丢最旧的。
    public mutating func append(_ sample: MiniUptimeSample) {
        samples.append(sample)
        if samples.count > capacity {
            samples.removeFirst(samples.count - capacity)
        }
    }

    public mutating func removeAll() {
        samples.removeAll()
    }

    public var isEmpty: Bool { samples.isEmpty }
    public var latest: MiniUptimeSample? { samples.last }

    /// 成功率。没有样本时返回 nil —— 0% 会被误读成「全挂了」。
    public var successRate: Double? {
        guard !samples.isEmpty else { return nil }
        let ok = samples.reduce(0) { $0 + ($1.isSuccess ? 1 : 0) }
        return Double(ok) / Double(samples.count)
    }

    /// 最近 N 条的平均延迟（只算成功的）。
    public func averageLatencyMilliseconds(last count: Int) -> Double? {
        let recent = samples.suffix(max(1, count)).filter { $0.isSuccess }
        guard !recent.isEmpty else { return nil }
        let total = recent.reduce(0.0) { $0 + $1.latencyMilliseconds }
        return total / Double(recent.count)
    }

    /// 最近 N 条里失败的那部分（界面画竖条用）。
    public func recentOutcomes(last count: Int) -> [Bool] {
        Array(samples.suffix(max(1, count))).map(\.isSuccess)
    }
}

// MARK: - 重试策略

/// 单轮内的重试次数与退避。抽成纯函数是因为「重试 3 次」这种话
/// 落到代码里有三种写法（总共 3 次 / 1+3 次 / 只重试非超时错误），
/// 测试不写住就会各写各的。
public enum MiniUptimeRetryPolicy {

    /// 一轮最多尝试几次（含第一次）。
    public static func maxAttempts(retries: Int) -> Int {
        max(0, retries) + 1
    }

    /// 第 `attempt` 次失败之后是否还要再来一次。`attempt` 从 1 开始数。
    public static func shouldRetry(attempt: Int, succeeded: Bool, retries: Int) -> Bool {
        guard !succeeded else { return false }
        return attempt < maxAttempts(retries: retries)
    }

    /// 第 `attempt` 次失败之后等多久（秒）。线性退避：delay * attempt，上限 30 秒。
    public static func delaySeconds(attempt: Int,
                                    retryDelaySeconds: Int,
                                    maximum: Int = 30) -> Int {
        let base = max(0, retryDelaySeconds)
        guard base > 0, attempt > 0 else { return 0 }
        return min(base * attempt, max(0, maximum))
    }
}

// MARK: - 运行时状态

/// 一条监控的运行时全貌：配置 + 状态 + 最近一次结果 + 历史 + 域名/证书有效期。
public struct MiniUptimeMonitor: Codable, Identifiable, Equatable, Sendable {

    public var config: MiniUptimeMonitorConfig
    public var transition: MiniUptimeTransition
    public var lastResult: MiniUptimeProbeResult?
    public var history: MiniUptimeHistory
    public var expiry: MiniUptimeExpiryInfo

    public init(config: MiniUptimeMonitorConfig,
                transition: MiniUptimeTransition = MiniUptimeTransition(),
                lastResult: MiniUptimeProbeResult? = nil,
                history: MiniUptimeHistory = MiniUptimeHistory(),
                expiry: MiniUptimeExpiryInfo = MiniUptimeExpiryInfo()) {
        self.config = config
        self.transition = transition
        self.lastResult = lastResult
        self.history = history
        self.expiry = expiry
    }

    private enum CodingKeys: String, CodingKey {
        case config, transition, lastResult, history, expiry
    }

    /// 旧存档没有 `expiry`，按空值补，不让整条监控丢失。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        config = try container.decode(MiniUptimeMonitorConfig.self, forKey: .config)
        transition = try container.decodeIfPresent(
            MiniUptimeTransition.self, forKey: .transition) ?? MiniUptimeTransition()
        lastResult = try container.decodeIfPresent(
            MiniUptimeProbeResult.self, forKey: .lastResult)
        history = try container.decodeIfPresent(
            MiniUptimeHistory.self, forKey: .history) ?? MiniUptimeHistory()
        expiry = try container.decodeIfPresent(
            MiniUptimeExpiryInfo.self, forKey: .expiry) ?? MiniUptimeExpiryInfo()
    }

    public var id: UUID { config.id }
    public var status: MiniUptimeStatus { transition.status }

    /// 界面与 WebUI 共用的一句话状态。
    public var statusText: String {
        if !config.isEnabled { return L10n.t("已暂停") }
        return status.displayName
    }

    /// 把一次结果吃进去（状态转换 + 历史）。
    ///
    /// `maintenanceActive` 为真时保持原状态：窗口内的失败不算故障、成功也不算恢复，
    /// 历史样本标维护（失败记黄色），窗口结束后按真实探测结果继续判定。
    public mutating func ingest(_ result: MiniUptimeProbeResult, maintenanceActive: Bool = false) {
        lastResult = result
        if !maintenanceActive {
            transition.record(success: result.succeeded,
                              failureThreshold: config.failureThreshold,
                              recoveryThreshold: config.recoveryThreshold)
        }
        let after = status
        let outcome: MiniUptimeSampleOutcome
        if maintenanceActive {
            outcome = result.succeeded ? .ok : .warning
        } else if result.succeeded {
            // 故障后成功但还没达到恢复阈值：黄条，不算恢复。
            outcome = after == .down ? .warning : .ok
        } else {
            // 失败但还没达到故障阈值：黄条，不算故障。
            outcome = after == .down ? .failure : .warning
        }
        history.append(MiniUptimeSample(result: result,
                                        outcome: outcome,
                                        isMaintenance: maintenanceActive))
    }

    /// 当前是否落在某条维护事件的窗口里。
    public func activeMaintenance(in events: [MiniUptimeMaintenanceEvent],
                                  at date: Date) -> MiniUptimeMaintenanceEvent? {
        MiniUptimeMaintenanceRules.activeEvent(for: id, in: events, at: date)
    }
}
