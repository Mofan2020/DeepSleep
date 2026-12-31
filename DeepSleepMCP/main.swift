//
//  main.swift
//  deepsleep-mcp
//
//  Deep Sleep 的 MCP 服务器（stdio 传输，newline-delimited JSON-RPC 2.0）。
//  由各个 AI agent 作为子进程拉起：读 stdin 上的 MCP 消息、写 stdout 上的响应；
//  真正执行操作是把工具调用转发给正在运行的 Deep Sleep 应用的本地控制 socket
//  （见 Shared/ControlProtocol.swift）。应用没在跑时先把它拉起来再等 socket。
//
//  诊断日志只写 stderr，且只在设置了 DEEPSLEEP_MCP_DEBUG 时写；stdout 只能有
//  JSON-RPC 消息。
//

import Foundation
import Darwin

// MARK: - 输出

private func writeLine(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

private func debugLog(_ text: String) {
    guard ProcessInfo.processInfo.environment["DEEPSLEEP_MCP_DEBUG"] != nil else { return }
    FileHandle.standardError.write(Data(("[deepsleep-mcp] " + text + "\n").utf8))
}

private let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
}()

private let prettyEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]
    return encoder
}()

private func jsonText(_ value: JSONValue, pretty: Bool = false) -> String {
    let coder = pretty ? prettyEncoder : encoder
    guard let data = try? coder.encode(value), let text = String(data: data, encoding: .utf8) else {
        return "null"
    }
    return text
}

// MARK: - JSON-RPC 响应

private func respond(id: JSONValue, result: JSONValue) {
    writeLine(jsonText(.object([
        "jsonrpc": .string("2.0"),
        "id": id,
        "result": result
    ])))
}

private func respondError(id: JSONValue, code: Int, message: String) {
    writeLine(jsonText(.object([
        "jsonrpc": .string("2.0"),
        "id": id,
        "error": .object([
            "code": .number(Double(code)),
            "message": .string(message)
        ])
    ])))
}

// MARK: - 控制 socket

private func appBundlePath() -> String? {
    // 本可执行文件在 <…>/Deep Sleep.app/Contents/MacOS/deepsleep-mcp 时，
    // 从路径本身能推出应用位置；不在 .app 里时看环境变量与常见安装位置。
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let macOSDir = executable.deletingLastPathComponent()
    if macOSDir.lastPathComponent == "MacOS" {
        let contents = macOSDir.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        if contents.lastPathComponent == "Contents", app.pathExtension == "app",
           FileManager.default.fileExists(atPath: app.path) {
            return app.path
        }
    }
    if let override = ProcessInfo.processInfo.environment["DEEPSLEEP_APP_PATH"], !override.isEmpty {
        return override
    }
    let home = NSHomeDirectory()
    for candidate in ["/Applications/Deep Sleep.app", "\(home)/Applications/Deep Sleep.app"] {
        if FileManager.default.fileExists(atPath: candidate) { return candidate }
    }
    return nil
}

private func launchAppIfPossible() -> Bool {
    guard let appPath = appBundlePath() else { return false }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    // -g：不把应用窗口带到前台，后台起来就行。
    process.arguments = ["-g", appPath]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    } catch {
        return false
    }
}

private func connectSocket(timeout: TimeInterval = 8) -> Int32? {
    let path = ControlEndpoint.socketPath()
    if let fd = try? UnixSocket.connect(to: path, timeout: timeout) { return fd }
    guard launchAppIfPossible() else { return nil }
    let deadline = Date().addingTimeInterval(20)
    while Date() < deadline {
        Thread.sleep(forTimeInterval: 0.3)
        if let fd = try? UnixSocket.connect(to: path, timeout: timeout) { return fd }
    }
    return nil
}

private func callControl(_ request: ControlRequest) -> Result<JSONValue, ControlErrorPayload> {
    guard let fd = connectSocket() else {
        return .failure(ControlErrorPayload(
            code: "app_not_running",
            message: "Deep Sleep 没有在运行，也没能自动启动它（socket：\(ControlEndpoint.socketPath())）。"))
    }
    defer { Darwin.close(fd) }
    // 有的操作要等一会儿（安装、扫描、测速）；给足读取时间，具体超时由应用的处理器决定。
    UnixSocket.setTimeout(fd, seconds: 240)
    do {
        try UnixSocket.sendFrame(fd, request)
        let response = try UnixSocket.readFrame(fd, as: ControlResponse.self)
        if response.ok {
            return .success(response.result ?? .null)
        }
        return .failure(response.error ?? ControlErrorPayload(code: "failed", message: "Deep Sleep 返回了失败，但没有附带原因"))
    } catch {
        return .failure(ControlErrorPayload(code: "failed", message: "调用 Deep Sleep 失败：\(error.localizedDescription)"))
    }
}

// MARK: - MCP 协议

private let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05", "2024-10-07"]

private func schema(for tool: ControlTool) -> JSONValue {
    var properties: [String: JSONValue] = [:]
    var required: [JSONValue] = []
    for param in tool.params {
        var field: [String: JSONValue] = [
            "type": .string(param.type),
            "description": .string(param.description)
        ]
        if let enumValues = param.enumValues, !enumValues.isEmpty {
            field["enum"] = .array(enumValues.map { .string($0) })
        }
        if let itemsType = param.itemsType {
            field["items"] = .object(["type": .string(itemsType)])
        }
        if let defaultValue = param.defaultValue {
            field["default"] = defaultValue
        }
        properties[param.name] = .object(field)
        if param.required {
            required.append(.string(param.name))
        }
    }
    return .object([
        "type": .string("object"),
        "properties": .object(properties),
        "required": .array(required)
    ])
}

private func toolsListResult() -> JSONValue {
    let tools: [JSONValue] = ControlCatalog.tools.map { tool in
        .object([
            "name": .string(tool.name),
            "title": .string(tool.title),
            "description": .string(tool.description),
            "inputSchema": schema(for: tool)
        ])
    }
    return .object(["tools": .array(tools)])
}

private func toolCallResult(_ params: JSONValue?) -> JSONValue {
    let name = params?["name"]?.stringValue ?? ""
    guard let tool = ControlCatalog.tool(named: name) else {
        return .object([
            "content": .array([.object([
                "type": .string("text"),
                "text": .string("未知工具：\(name)")
            ])]),
            "isError": .bool(true)
        ])
    }
    let arguments = params?["arguments"] ?? .object([:])
    let request = ControlRequest(id: 1, method: tool.name, params: arguments)
    debugLog("tools/call \(tool.name) \(jsonText(arguments))")
    switch callControl(request) {
    case .success(let value):
        let text: String
        switch value {
        case .string(let plain): text = plain
        case .null: text = "完成"
        default: text = jsonText(value, pretty: true)
        }
        return .object([
            "content": .array([.object([
                "type": .string("text"),
                "text": .string(text)
            ])]),
            "isError": .bool(false)
        ])
    case .failure(let failure):
        return .object([
            "content": .array([.object([
                "type": .string("text"),
                "text": .string(toolFailureMessage(failure))
            ])]),
            "isError": .bool(true)
        ])
    }
}

private func toolFailureMessage(_ failure: ControlErrorPayload) -> String {
    switch failure.code {
    case ControlErrorCode.needsUserPresence:
        return "需要你在 Deep Sleep 应用界面里完成：\(failure.message)"
    default:
        return failure.message
    }
}

private let serverInstructions = """
Deep Sleep 是 macOS 上的防睡眠与本地开发工具管理器（保持清醒 / 电源与定时 / 自动化 / 散热 / 系统监控 / 开发者工具 / 证书中心 / DDNS / Mini Uptime / 备份 / 信任修复 / 照片管理 等）。
这里的工具直接操作正在运行的 Deep Sleep；应用没在运行时第一次调用会自动把它拉起来。
需要生物识别、管理员密码或系统授权弹窗的操作无法从 MCP 完成，会返回 needs_user_presence 并说明要在界面哪里操作。
"""

private func handleRequest(id: JSONValue, method: String, params: JSONValue?) {
    switch method {
    case "initialize":
        let requested = params?["protocolVersion"]?.stringValue ?? ""
        let version = supportedProtocolVersions.contains(requested) ? requested : "2025-06-18"
        respond(id: id, result: .object([
            "protocolVersion": .string(version),
            "capabilities": .object([
                "tools": .object(["listChanged": .bool(false)])
            ]),
            "serverInfo": .object([
                "name": .string(ControlEndpoint.mcpServerName),
                "title": .string("Deep Sleep"),
                "version": .string("1.0.0")
            ]),
            "instructions": .string(serverInstructions)
        ]))

    case "ping":
        respond(id: id, result: .object([:]))

    case "tools/list":
        respond(id: id, result: toolsListResult())

    case "tools/call":
        respond(id: id, result: toolCallResult(params))

    default:
        respondError(id: id, code: -32601, message: "Method not found: \(method)")
    }
}

private func handleLine(_ line: String) {
    guard let data = line.data(using: .utf8),
          let message = try? JSONDecoder().decode(JSONValue.self, from: data),
          case .object(let object) = message else {
        debugLog("无法解析的输入行：\(line.prefix(200))")
        return
    }
    guard let method = object["method"]?.stringValue else {
        // 客户端发来的响应（我们不发请求）：忽略。
        return
    }
    let id = object["id"]
    let params = object["params"]
    if id == nil || id?.isNull == true {
        // 通知：notifications/initialized、notifications/cancelled 等不需要回应。
        return
    }
    handleRequest(id: id ?? .null, method: method, params: params)
}

// MARK: - 主循环

setvbuf(stdout, nil, _IONBF, 0)
debugLog("启动，socket=\(ControlEndpoint.socketPath())")

let stdinHandle = FileHandle.standardInput
var pending = Data()
while true {
    let chunk = stdinHandle.availableData
    if chunk.isEmpty { break }
    pending.append(chunk)
    while let newlineIndex = pending.firstIndex(of: 0x0A) {
        let lineData = pending.subdata(in: pending.startIndex..<newlineIndex)
        pending.removeSubrange(pending.startIndex...newlineIndex)
        guard let line = String(data: lineData, encoding: .utf8) else { continue }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        handleLine(trimmed)
    }
}
debugLog("stdin 结束，退出")
