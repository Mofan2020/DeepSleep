//
//  DDNSHTTP.swift
//  Deep Sleep
//
//  DDNS 的最小 HTTP 抽象：请求 / 响应结构、默认 URLSession 实现、
//  以及给各家服务商共用的 JSON 取值小工具。
//
//  - 测试注入 mock 客户端，不联网；应用用 ephemeral 会话（不缓存、不带 cookie）。
//  - 错误信息只带状态码与服务商返回的 message，**绝不带请求头 / 请求体**，
//    避免 API Key 顺着错误路径漏进界面或日志。
//

import Foundation

public struct DDNSHTTPRequest: Sendable {
    public var method: String
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String,
                url: URL,
                headers: [String: String] = [:],
                body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }
}

public struct DDNSHTTPResponse: Sendable {
    public var statusCode: Int
    public var headers: [String: String]
    public var body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public var isSuccess: Bool { (200..<300).contains(statusCode) }

    public var text: String { String(decoding: body, as: UTF8.self) }
}

public protocol DDNSHTTPClient: Sendable {
    func send(_ request: DDNSHTTPRequest) async throws -> DDNSHTTPResponse
}

public enum DDNSHTTPClientError: Error, LocalizedError, Sendable {
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .network(let reason):
            return L10n.f("网络请求失败：{0}", reason)
        }
    }
}

/// 默认实现：URLSession，ephemeral，不共享 cookie / 缓存。
public struct DDNSURLSessionHTTPClient: DDNSHTTPClient {

    public init() {}

    public func send(_ request: DDNSHTTPRequest) async throws -> DDNSHTTPResponse {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method
        urlRequest.timeoutInterval = 20
        urlRequest.httpBody = request.body
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: urlRequest)
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (key, value) in http?.allHeaderFields ?? [:] {
                if let key = key as? String, let value = value as? String {
                    headers[key] = value
                }
            }
            return DDNSHTTPResponse(statusCode: http?.statusCode ?? 0,
                                    headers: headers,
                                    body: data)
        } catch {
            throw DDNSHTTPClientError.network(
                shortDDNSText((error as NSError).localizedDescription))
        }
    }
}

public enum DDNSProviderError: Error, LocalizedError, Equatable, Sendable {
    case message(String)
    case http(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .message(let text):
            return text
        case .http(let status, let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return L10n.f("DNS 服务商返回 HTTP {0}", status)
            }
            return L10n.f("DNS 服务商返回 HTTP {0}：{1}", status, shortDDNSText(trimmed))
        }
    }
}

func shortDDNSText(_ text: String, limit: Int = 180) -> String {
    let collapsed = text.split(whereSeparator: \.isNewline)
        .joined(separator: " ")
        .trimmingCharacters(in: .whitespaces)
    return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
}

/// JSON 取值的小工具。各家返回结构里数字 / 字符串 ID 混用，统一按字符串取。
enum DDNSJSON {

    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func string(_ value: Any?) -> String? {
        switch value {
        case let text as String:
            return text
        case let number as NSNumber:
            // 布尔值不要当成 "1"/"0" 的字符串；调用方自己按 bool 取。
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
            return number.stringValue
        default:
            return nil
        }
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue
        }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        switch value {
        case let number as NSNumber:
            return number.boolValue
        case let text as String:
            let lower = text.lowercased()
            if ["true", "1", "yes", "enable", "enabled"].contains(lower) { return true }
            if ["false", "0", "no", "disable", "disabled"].contains(lower) { return false }
            return nil
        default:
            return nil
        }
    }

    static func dictionary(_ value: Any?) -> [String: Any]? {
        value as? [String: Any]
    }

    /// 数组或单个对象都收成数组（有的 RPC API 只有一条时仍给对象）。
    static func array(_ value: Any?) -> [[String: Any]] {
        if let array = value as? [[String: Any]] { return array }
        if let single = value as? [String: Any] { return [single] }
        return []
    }
}
