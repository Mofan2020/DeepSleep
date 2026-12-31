//
//  ControlRouter.swift
//  Deep Sleep
//
//  本地控制接口的方法路由：把 ControlRequest.method 分给各领域注册的处理器
//  （ControlSystemHandlers / ControlAutomationHandlers / ...），统一处理错误与
//  参数校验。处理器全部在 MainActor 上跑，直接调用应用的服务单例。
//
//  参数约定：params 是一个 JSON 对象；缺必填参数或类型不对返回 invalid_params；
//  需要用户在界面里完成的操作（生物识别、管理员密码、系统授权框）返回
//  needs_user_presence，并在 message 里写清楚该去哪里点。
//
//  方法清单与 MCP 那边的工具清单（DeepSleepMCP/ControlCatalog.swift）一一对应，
//  scripts/test-control-catalog.swift 会比对两边，漏一个就报红。
//

import Foundation

/// 控制接口里的业务错误，带机器可读的 code。
struct ControlError: Error {
    let code: String
    let message: String

    static func invalidParams(_ message: String) -> ControlError {
        ControlError(code: ControlErrorCode.invalidParams, message: message)
    }

    static func unsupported(_ message: String) -> ControlError {
        ControlError(code: ControlErrorCode.unsupported, message: message)
    }

    static func needsUserPresence(_ message: String) -> ControlError {
        ControlError(code: ControlErrorCode.needsUserPresence, message: message)
    }

    static func failed(_ message: String) -> ControlError {
        ControlError(code: ControlErrorCode.failed, message: message)
    }
}

@MainActor
final class ControlRouter {

    typealias Handler = @MainActor (JSONValue) async throws -> JSONValue

    static let shared = ControlRouter()

    /// 已注册的方法表。各领域文件的 `registerXxxHandlers()` 往这里加。
    var handlers: [String: Handler] = [:]

    private init() {
        registerSystemHandlers()
        registerAutomationHandlers()
        registerMonitorHandlers()
        registerToolboxHandlers()
        registerDevToolsHandlers()
        registerDevToolsSiteHandlers()
        registerCertificateHandlers()
        registerDDNSUptimeHandlers()
        registerPhotoHandlers()
    }

    func register(_ name: String, _ handler: @escaping Handler) {
        handlers[name] = handler
    }

    var methodNames: [String] { handlers.keys.sorted() }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        guard let handler = handlers[request.method] else {
            return .failure(
                id: request.id,
                code: ControlErrorCode.unknownMethod,
                message: "未知的方法：\(request.method)（共 \(handlers.count) 个方法，可用 mcp_methods 查看）")
        }
        let params = request.params ?? .object([:])
        guard params.isNull || params.objectValue != nil else {
            return .failure(
                id: request.id,
                code: ControlErrorCode.invalidParams,
                message: "params 必须是 JSON 对象")
        }
        do {
            let result = try await handler(params)
            return .success(id: request.id, result: result)
        } catch let error as ControlError {
            return .failure(id: request.id, code: error.code, message: error.message)
        } catch {
            return .failure(
                id: request.id,
                code: ControlErrorCode.failed,
                message: (error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }
}

// MARK: - 参数读取

extension JSONValue {

    private func missing(_ key: String) -> ControlError {
        ControlError.invalidParams("缺少必需参数「\(key)」")
    }

    private func wrongType(_ key: String, _ expected: String) -> ControlError {
        ControlError.invalidParams("参数「\(key)」应该是\(expected)")
    }

    func reqString(_ key: String) throws -> String {
        guard let value = self[key] else { throw missing(key) }
        guard let text = value.stringValue else { throw wrongType(key, "字符串") }
        return text
    }

    func optString(_ key: String) -> String? {
        self[key]?.stringValue
    }

    func reqInt(_ key: String) throws -> Int {
        guard let value = self[key] else { throw missing(key) }
        guard let number = value.intValue else { throw wrongType(key, "整数") }
        return number
    }

    func optInt(_ key: String) -> Int? {
        self[key]?.intValue
    }

    func optDouble(_ key: String) -> Double? {
        self[key]?.doubleValue
    }

    func reqDouble(_ key: String) throws -> Double {
        guard let value = self[key] else { throw missing(key) }
        guard let number = value.doubleValue else { throw wrongType(key, "数字") }
        return number
    }

    func reqBool(_ key: String) throws -> Bool {
        guard let value = self[key] else { throw missing(key) }
        guard let flag = value.boolValue else { throw wrongType(key, "布尔值") }
        return flag
    }

    func boolValue(_ key: String, default defaultValue: Bool) -> Bool {
        self[key]?.boolValue ?? defaultValue
    }

    func optStringArray(_ key: String) -> [String]? {
        self[key]?.arrayValue?.compactMap(\.stringValue)
    }

    func optIntArray(_ key: String) -> [Int]? {
        self[key]?.arrayValue?.compactMap(\.intValue)
    }

    func optObject(_ key: String) -> JSONValue? {
        guard let value = self[key] else { return nil }
        return value.objectValue == nil ? nil : value
    }
}

// MARK: - 模型转 JSON

enum ControlJSON {

    static let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    /// 任意 Encodable 模型 → JSONValue（日期一律编成 ISO8601 字符串）。
    static func encode<T: Encodable>(_ value: T) -> JSONValue {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return .null
        }
        return json
    }

    /// 编码一个数组（空数组也要保留成 `[]`，不能因为编码失败变成 null）。
    static func encodeArray<T: Encodable>(_ values: [T]) -> JSONValue {
        .array(values.map { encode($0) })
    }

    static func date(_ value: Date?) -> JSONValue {
        guard let value else { return .null }
        return .string(iso.string(from: value))
    }

    static func dateString(_ value: Date) -> String {
        iso.string(from: value)
    }
}

// MARK: - 日期解析

enum ControlDateParser {

    /// 接受 ISO8601（带或不带时区）、`yyyy-MM-dd HH:mm`、`HH:mm`（当天，已过就明天）。
    static func parse(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let date = ControlJSON.iso.date(from: trimmed) { return date }
        let calendar = Calendar.current
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: trimmed) { return date }
        }
        if trimmed.contains(":"), !trimmed.contains("-"), !trimmed.contains(" ") {
            let parts = trimmed.split(separator: ":")
            if parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
               (0..<24).contains(hour), (0..<60).contains(minute),
               let today = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) {
                return today > Date() ? today : calendar.date(byAdding: .day, value: 1, to: today)
            }
        }
        // 纯数字当作 Unix 秒时间戳。
        if let seconds = TimeInterval(trimmed), seconds > 0 {
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }

    /// 从参数里取一个日期：`at`（字符串）或 `in_minutes`（整数）二选一。
    static func date(from params: JSONValue, atKey: String = "at", inMinutesKey: String = "in_minutes") throws -> Date {
        if let raw = params.optString(atKey), !raw.isEmpty {
            guard let date = parse(raw) else {
                throw ControlError.invalidParams("无法解析时间「\(raw)」，可用 ISO8601、yyyy-MM-dd HH:mm 或 HH:mm")
            }
            return date
        }
        if let minutes = params.optInt(inMinutesKey) {
            guard minutes > 0 else { throw ControlError.invalidParams("\(inMinutesKey) 必须大于 0") }
            return Date().addingTimeInterval(TimeInterval(minutes * 60))
        }
        throw ControlError.invalidParams("需要 \(atKey)（时间）或 \(inMinutesKey)（分钟数）")
    }
}
