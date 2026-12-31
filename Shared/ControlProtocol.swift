//
//  ControlProtocol.swift
//  Shared
//
//  Deep Sleep 本地控制接口的数据格式：应用内的 ControlServer 监听
//  `~/Library/Application Support/DeepSleep/control.sock`，deepsleep-mcp
//  通过它把 MCP 工具调用转发给正在运行的应用。请求 / 响应都是 JSON，
//  一帧一个 JSON 对象（4 字节大端长度前缀，与 UnixSocket 的帧一致）。
//
//  这个文件只依赖 Foundation，应用与 deepsleep-mcp 两边编译同一份。
//

import Foundation
import Darwin

// MARK: - JSON 值

/// 控制接口用的通用 JSON 值。不依赖具体模型类型，新增方法不必改这里的编码。
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
            return
        }
        if let value = try? container.decode(Bool.self) {
            self = .bool(value)
            return
        }
        if let value = try? container.decode(Double.self) {
            self = .number(value)
            return
        }
        if let value = try? container.decode(String.self) {
            self = .string(value)
            return
        }
        if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
            return
        }
        if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
            return
        }
        throw DecodingError.dataCorruptedError(in: container, debugDescription: "无法识别的 JSON 值")
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

// MARK: - 取值

public extension JSONValue {

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        switch self {
        case .number(let value): return value
        case .string(let value): return Double(value)
        default: return nil
        }
    }

    var intValue: Int? {
        guard let value = doubleValue, value.isFinite, value == value.rounded() else { return nil }
        return Int(value)
    }

    var arrayValue: [JSONValue]? {
        if case .array(let value) = self { return value }
        return nil
    }

    var objectValue: [String: JSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    /// 对象取键。非对象返回 nil。
    subscript(key: String) -> JSONValue? {
        objectValue?[key]
    }

    /// 对象取键，找不到返回 `.null`。
    func field(_ key: String) -> JSONValue {
        objectValue?[key] ?? .null
    }

    /// 转回 Foundation 对象（JSONSerialization 用）。
    var rawValue: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .number(let value):
            if value == value.rounded(), abs(value) < 1e15 { return Int(value) }
            return value
        case .string(let value): return value
        case .array(let value): return value.map(\.rawValue)
        case .object(let value): return value.mapValues(\.rawValue)
        }
    }

    /// 从 Foundation 对象构造（字典、数组、数字、字符串、布尔、NSNull）。
    static func from(_ any: Any?) -> JSONValue {
        guard let any else { return .null }
        if any is NSNull { return .null }
        if let value = any as? JSONValue { return value }
        if let value = any as? String { return .string(value) }
        if let value = any as? Bool { return .bool(value) }
        if let value = any as? Int { return .number(Double(value)) }
        if let value = any as? Int64 { return .number(Double(value)) }
        if let value = any as? Double { return .number(value) }
        if let value = any as? Float { return .number(Double(value)) }
        if let number = any as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return .bool(number.boolValue)
            }
            return .number(number.doubleValue)
        }
        if let value = any as? [Any] { return .array(value.map { JSONValue.from($0) }) }
        if let value = any as? [String: Any] {
            return .object(value.mapValues { JSONValue.from($0) })
        }
        if let value = any as? [JSONValue] { return .array(value) }
        if let value = any as? [String: JSONValue] { return .object(value) }
        return .string(String(describing: any))
    }
}

// MARK: - 请求与响应

/// 发给应用的一条控制请求。
public struct ControlRequest: Codable, Sendable {
    public var id: Int
    public var method: String
    public var params: JSONValue?

    public init(id: Int = 0, method: String, params: JSONValue? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/// 控制接口的错误。`code` 是机器可读的分类，`message` 直接给调用方看。
public struct ControlErrorPayload: Codable, Equatable, Sendable, Error {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// 控制接口的响应。
public struct ControlResponse: Codable, Sendable {
    public var id: Int
    public var ok: Bool
    public var result: JSONValue?
    public var error: ControlErrorPayload?

    public init(id: Int, ok: Bool, result: JSONValue? = nil, error: ControlErrorPayload? = nil) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }

    public static func success(id: Int, result: JSONValue = .object([:])) -> ControlResponse {
        ControlResponse(id: id, ok: true, result: result)
    }

    public static func failure(id: Int, code: String, message: String) -> ControlResponse {
        ControlResponse(id: id, ok: false, error: ControlErrorPayload(code: code, message: message))
    }
}

/// 控制接口的错误码约定。
public enum ControlErrorCode {
    /// 没有这个方法。
    public static let unknownMethod = "unknown_method"
    /// 参数缺失或类型不对。
    public static let invalidParams = "invalid_params"
    /// 这个操作需要用户在应用界面里完成（生物识别、管理员密码、系统授权框等）。
    public static let needsUserPresence = "needs_user_presence"
    /// 当前状态下做不了（助手未就绪、功能被关掉、依赖未安装等）。
    public static let unsupported = "unsupported"
    /// 执行失败，message 里带原因。
    public static let failed = "failed"
    /// 应用还没准备好（启动中）。
    public static let notReady = "not_ready"
}

// MARK: - 端点约定

/// 应用与 MCP 桥共用的路径与命名约定。
public enum ControlEndpoint {

    public static let bundleIdentifier = "com.skyc8266.deepsleep"
    /// MCP 里登记的服务器名，也是配置文件里用的键名。
    public static let mcpServerName = "deepsleep"
    /// 随应用一起分发的 MCP 可执行文件名。
    public static let mcpBinaryName = "deepsleep-mcp"

    /// `~/Library/Application Support/DeepSleep`。
    public static func appSupportDirectory(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/DeepSleep", isDirectory: true)
    }

    /// 控制 socket 的路径。sockaddr_un 的路径上限约 104 字节，用户目录名太长时
    /// 退到 `/tmp` 下的固定文件（两边用同一套计算，见下）。
    public static func socketPath(home: String = NSHomeDirectory()) -> String {
        let preferred = appSupportDirectory(home: home).appendingPathComponent("control.sock").path
        if preferred.utf8.count < 100 { return preferred }
        return "/tmp/deepsleep-\(getuid()).sock"
    }
}
