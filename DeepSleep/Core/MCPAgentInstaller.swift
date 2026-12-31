//
//  MCPAgentInstaller.swift
//  Deep Sleep
//
//  把 Deep Sleep 的 MCP 服务器（deepsleep-mcp）写进各个 AI agent 的配置：
//  一键安装 / 卸载、检测是否已安装、检测本机有没有这个 agent。
//
//  每个 agent 的配置文件格式都不一样（JSON / JSON5 / YAML / TOML），
//  这里只做「把 deepsleep 这一条合并进去、其余内容原样保留」这一件事：
//    - JSON 系：读成对象 → 改键 → 写回（pretty + sortedKeys）；
//    - OpenClaw 是 JSON5：先去掉注释和尾逗号再按 JSON 解析，写回标准 JSON；
//    - Hermes 是 YAML：按行找 mcp_servers 块，在里面插 / 换 2 空格缩进的条目；
//    - Codex 是 TOML：按 `[mcp_servers.deepsleep]` 小节追加 / 替换。
//  所有路径都可以传入 home / environment，测试用临时目录，不碰真实配置。
//

import Foundation

public enum MCPInstallError: LocalizedError, Equatable {
    case configNotJSON(String)
    case configNotObject(String)
    case readFailed(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .configNotJSON(let path):
            return L10n.f("配置文件不是有效的 JSON：{0}", path)
        case .configNotObject(let path):
            return L10n.f("配置文件顶层不是对象：{0}", path)
        case .readFailed(let path):
            return L10n.f("读取配置失败：{0}", path)
        case .writeFailed(let path):
            return L10n.f("写入配置失败：{0}", path)
        }
    }
}

public enum MCPConfigFormat: String, Sendable {
    case json, json5, yaml, toml
}

public struct MCPAgentDescriptor: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let configPath: String
    public let format: MCPConfigFormat
    /// 配置文件里给这条服务器用的键名（一般就是 deepsleep）。
    public let serverKey: String
}

public enum MCPAgentInstaller {

    public static let serverKey = ControlEndpoint.mcpServerName

    // MARK: - agent 清单

    /// 支持的一键安装目标。顺序就是界面上的展示顺序（Hermes、OpenClaw 在前）。
    public static func agents(home: String = NSHomeDirectory(),
                              environment: [String: String] = ProcessInfo.processInfo.environment) -> [MCPAgentDescriptor] {
        let claudeDesktopSupport = "\(home)/Library/Application Support/Claude"
        let vscodeSupport = "\(home)/Library/Application Support/Code/User"
        let hermesHome = hermesHomeDirectory(home: home, environment: environment)
        return [
            MCPAgentDescriptor(id: "hermes", name: "Hermes Agent",
                               configPath: "\(hermesHome)/config.yaml", format: .yaml, serverKey: serverKey),
            MCPAgentDescriptor(id: "openclaw", name: "OpenClaw",
                               configPath: "\(home)/.openclaw/openclaw.json", format: .json5, serverKey: serverKey),
            MCPAgentDescriptor(id: "claudeCode", name: "Claude Code",
                               configPath: "\(home)/.claude.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "claudeDesktop", name: "Claude Desktop",
                               configPath: "\(claudeDesktopSupport)/claude_desktop_config.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "cursor", name: "Cursor",
                               configPath: "\(home)/.cursor/mcp.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "windsurf", name: "Windsurf",
                               configPath: "\(home)/.codeium/windsurf/mcp_config.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "codex", name: "Codex CLI",
                               configPath: "\(home)/.codex/config.toml", format: .toml, serverKey: serverKey),
            MCPAgentDescriptor(id: "gemini", name: "Gemini CLI",
                               configPath: "\(home)/.gemini/settings.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "vscode", name: "VS Code",
                               configPath: "\(vscodeSupport)/mcp.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "cline", name: "Cline",
                               configPath: "\(vscodeSupport)/globalStorage/saoudrizwan.claude-dev/settings/cline_mcp_settings.json",
                               format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "zed", name: "Zed",
                               configPath: "\(home)/.config/zed/settings.json", format: .json, serverKey: serverKey),
            MCPAgentDescriptor(id: "opencode", name: "opencode",
                               configPath: "\(home)/.config/opencode/opencode.json", format: .json, serverKey: serverKey)
        ]
    }

    private static func hermesHomeDirectory(home: String, environment: [String: String]) -> String {
        if let override = environment["HERMES_HOME"], !override.isEmpty { return override }
        return "\(home)/.hermes"
    }

    public static func agent(id: String, home: String = NSHomeDirectory(),
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> MCPAgentDescriptor? {
        agents(home: home, environment: environment).first { $0.id == id }
    }

    // MARK: - 检测

    /// 本机看起来装没装这个 agent（看它的配置目录 / 配置文件是否存在）。
    public static func isDetected(_ agent: MCPAgentDescriptor) -> Bool {
        let manager = FileManager.default
        let path = agent.configPath
        if manager.fileExists(atPath: path) { return true }
        let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
        if agent.id == "cline" {
            // Cline 的配置在 VS Code 的 globalStorage 深处，装没装 VS Code 看上一级。
            let vscode = "\(NSHomeDirectory())/Library/Application Support/Code"
            return manager.fileExists(atPath: vscode)
        }
        return manager.fileExists(atPath: parent)
    }

    /// 配置里是否已经有 deepsleep 这一条。
    public static func isInstalled(_ agent: MCPAgentDescriptor) -> Bool {
        guard let text = try? String(contentsOfFile: agent.configPath, encoding: .utf8), !text.isEmpty else {
            return false
        }
        switch agent.format {
        case .json, .json5:
            guard let object = try? readJSONObject(atPath: agent.configPath, json5: agent.format == .json5) else {
                return false
            }
            return jsonEntryPath(for: agent.id).reduce(Optional(object)) { current, key in
                (current?[key] as? [String: Any])
            }?[agent.serverKey] != nil
        case .yaml:
            return yamlHasServer(text, key: agent.serverKey)
        case .toml:
            return tomlSectionRange(text, header: tomlHeader(key: agent.serverKey)) != nil
        }
    }

    // MARK: - 安装 / 卸载

    public static func install(_ agent: MCPAgentDescriptor, mcpPath: String) throws {
        try ensureParentDirectory(agent.configPath)
        switch agent.format {
        case .json, .json5:
            var object = try readJSONObject(atPath: agent.configPath, json5: agent.format == .json5)
            let path = jsonEntryPath(for: agent.id)
            let entry = jsonEntryValue(for: agent.id, mcpPath: mcpPath)
            setJSONEntry(&object, path: path, key: agent.serverKey, value: entry)
            try writeJSONObject(object, to: agent.configPath)
        case .yaml:
            let text = (try? String(contentsOfFile: agent.configPath, encoding: .utf8)) ?? ""
            let updated = yamlSetServer(text, key: agent.serverKey, command: mcpPath)
            try writeText(updated, to: agent.configPath)
        case .toml:
            let text = (try? String(contentsOfFile: agent.configPath, encoding: .utf8)) ?? ""
            let updated = tomlSetServer(text, key: agent.serverKey, command: mcpPath)
            try writeText(updated, to: agent.configPath)
        }
    }

    public static func uninstall(_ agent: MCPAgentDescriptor) throws {
        guard FileManager.default.fileExists(atPath: agent.configPath) else { return }
        switch agent.format {
        case .json, .json5:
            var object = try readJSONObject(atPath: agent.configPath, json5: agent.format == .json5)
            let path = jsonEntryPath(for: agent.id)
            removeJSONEntry(&object, path: path, key: agent.serverKey)
            try writeJSONObject(object, to: agent.configPath)
        case .yaml:
            let text = try String(contentsOfFile: agent.configPath, encoding: .utf8)
            try writeText(yamlRemoveServer(text, key: agent.serverKey), to: agent.configPath)
        case .toml:
            let text = try String(contentsOfFile: agent.configPath, encoding: .utf8)
            try writeText(tomlRemoveServer(text, key: agent.serverKey), to: agent.configPath)
        }
    }

    // MARK: - 手动配置片段

    /// 给「手动复制配置」用的通用片段（Claude Desktop / Cursor 等 mcpServers 格式）。
    public static func manualConfigJSON(mcpPath: String) -> String {
        let object: [String: Any] = [
            "mcpServers": [
                serverKey: [
                    "command": mcpPath,
                    "args": [String]()
                ]
            ]
        ]
        if let data = try? JSONSerialization.data(withJSONObject: object,
                                                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return "{\"mcpServers\":{\"\(serverKey)\":{\"command\":\"\(mcpPath)\",\"args\":[]}}}"
    }

    /// 某个 agent 自己格式的配置片段，方便贴到对应的配置文件里。
    public static func manualSnippet(for agent: MCPAgentDescriptor, mcpPath: String) -> String {
        switch agent.format {
        case .yaml:
            return "mcp_servers:\n  \(agent.serverKey):\n    command: \(yamlScalar(mcpPath))\n    args: []"
        case .toml:
            return "[\(tomlHeader(key: agent.serverKey))]\ncommand = \"\(mcpPath)\"\nargs = []"
        case .json, .json5:
            let path = jsonEntryPath(for: agent.id)
            var leaf = jsonEntryValue(for: agent.id, mcpPath: mcpPath)
            var object = leaf
            leaf = object
            object = leaf
            var wrapped: Any = [agent.serverKey: object]
            for key in path.reversed() {
                wrapped = [key: wrapped]
            }
            if let data = try? JSONSerialization.data(withJSONObject: wrapped,
                                                      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
               let text = String(data: data, encoding: .utf8) {
                return text
            }
            return manualConfigJSON(mcpPath: mcpPath)
        }
    }

    // MARK: - JSON 系列

    /// 每种 agent 在 JSON 配置里把服务器表放在哪个键下面。
    private static func jsonEntryPath(for id: String) -> [String] {
        switch id {
        case "openclaw": return ["mcp", "servers"]
        case "vscode": return ["servers"]
        case "zed": return ["context_servers"]
        case "opencode": return ["mcp"]
        default: return ["mcpServers"]
        }
    }

    private static func jsonEntryValue(for id: String, mcpPath: String) -> [String: Any] {
        switch id {
        case "openclaw":
            return ["command": mcpPath, "args": [String](), "enabled": true]
        case "vscode", "claudeCode":
            return ["type": "stdio", "command": mcpPath, "args": [String]()]
        case "zed":
            return ["command": ["path": mcpPath, "args": [String]()]]
        case "opencode":
            return ["type": "local", "command": [mcpPath], "enabled": true]
        default:
            return ["command": mcpPath, "args": [String]()]
        }
    }

    private static func readJSONObject(atPath path: String, json5: Bool) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw MCPInstallError.readFailed(path)
        }
        if data.isEmpty { return [:] }
        let text = String(decoding: data, as: UTF8.self)
        let parseText = json5 ? stripJSON5(text) : text
        if parseText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
        guard let raw = try? JSONSerialization.jsonObject(with: Data(parseText.utf8)) else {
            throw MCPInstallError.configNotJSON(path)
        }
        guard let object = raw as? [String: Any] else {
            throw MCPInstallError.configNotObject(path)
        }
        return object
    }

    private static func writeJSONObject(_ object: [String: Any], to path: String) throws {
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            throw MCPInstallError.writeFailed(path)
        }
        var text = String(decoding: data, as: UTF8.self)
        if !text.hasSuffix("\n") { text += "\n" }
        try writeText(text, to: path)
    }

    private static func setJSONEntry(_ object: inout [String: Any], path: [String], key: String, value: [String: Any]) {
        guard let first = path.first else {
            object[key] = value
            return
        }
        var child = object[first] as? [String: Any] ?? [:]
        var rest = path
        rest.removeFirst()
        setJSONEntry(&child, path: rest, key: key, value: value)
        object[first] = child
    }

    private static func removeJSONEntry(_ object: inout [String: Any], path: [String], key: String) {
        guard let first = path.first else {
            object.removeValue(forKey: key)
            return
        }
        guard var child = object[first] as? [String: Any] else { return }
        var rest = path
        rest.removeFirst()
        removeJSONEntry(&child, path: rest, key: key)
        if child.isEmpty {
            object.removeValue(forKey: first)
        } else {
            object[first] = child
        }
    }

    /// 去掉 JSON5 的 `//`、`/* */` 注释和对象 / 数组末尾多余的逗号。
    static func stripJSON5(_ text: String) -> String {
        // 第一遍：去注释（字符串内部原样保留）。
        var withoutComments = ""
        let chars = Array(text)
        var index = 0
        var inString = false
        var escaped = false
        while index < chars.count {
            let char = chars[index]
            if inString {
                withoutComments.append(char)
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
                index += 1
                continue
            }
            if char == "\"" {
                inString = true
                withoutComments.append(char)
                index += 1
                continue
            }
            if char == "/", index + 1 < chars.count, chars[index + 1] == "/" {
                index += 2
                while index < chars.count, chars[index] != "\n" { index += 1 }
                continue
            }
            if char == "/", index + 1 < chars.count, chars[index + 1] == "*" {
                index += 2
                while index + 1 < chars.count, !(chars[index] == "*" && chars[index + 1] == "/") { index += 1 }
                index = min(chars.count, index + 2)
                continue
            }
            withoutComments.append(char)
            index += 1
        }
        // 第二遍：删掉 } 或 ] 前面多余的逗号（字符串内部不动）。
        var result = ""
        let cleaned = Array(withoutComments)
        inString = false
        escaped = false
        index = 0
        while index < cleaned.count {
            let char = cleaned[index]
            if inString {
                result.append(char)
                if escaped {
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    inString = false
                }
                index += 1
                continue
            }
            if char == "\"" {
                inString = true
                result.append(char)
                index += 1
                continue
            }
            if char == "," {
                var lookahead = index + 1
                while lookahead < cleaned.count, cleaned[lookahead].isWhitespace { lookahead += 1 }
                if lookahead < cleaned.count, cleaned[lookahead] == "}" || cleaned[lookahead] == "]" {
                    index += 1
                    continue
                }
            }
            result.append(char)
            index += 1
        }
        return result
    }

    // MARK: - Hermes 的 YAML

    private static let yamlBlockIndent = "  "

    private static func yamlScalar(_ value: String) -> String {
        if value.contains(" ") || value.contains(":") || value.contains("#") || value.contains("\"") {
            return "\"\(value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\""
        }
        return value
    }

    /// mcp_servers 块在文件里的行范围（不含 `mcp_servers:` 这一行本身）。
    private static func yamlMCPServersRange(_ lines: [String]) -> (headerIndex: Int, endIndex: Int)? {
        guard let headerIndex = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "mcp_servers:" || $0.hasPrefix("mcp_servers:") }) else {
            return nil
        }
        let trimmed = lines[headerIndex].trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("mcp_servers:") && trimmed != "mcp_servers:" {
            // 行内写法（mcp_servers: {} 或带值的一行）：当作空块，header 之后没有内容。
            return (headerIndex, headerIndex + 1)
        }
        var end = headerIndex + 1
        while end < lines.count {
            let line = lines[end]
            if line.trimmingCharacters(in: .whitespaces).isEmpty { end += 1; continue }
            if line.hasPrefix(" ") || line.hasPrefix("\t") { end += 1; continue }
            if line.hasPrefix("#") { end += 1; continue }
            break
        }
        return (headerIndex, end)
    }

    private static func yamlBlockRange(_ lines: [String], start: Int, end: Int, key: String) -> Range<Int>? {
        let marker = yamlBlockIndent + key + ":"
        var index = start
        while index < end {
            if lines[index].hasPrefix(marker) {
                var blockEnd = index + 1
                while blockEnd < end {
                    let line = lines[blockEnd]
                    if line.trimmingCharacters(in: .whitespaces).isEmpty { blockEnd += 1; continue }
                    if line.hasPrefix("    ") || line.hasPrefix("\t") { blockEnd += 1; continue }
                    break
                }
                return index..<blockEnd
            }
            index += 1
        }
        return nil
    }

    static func yamlHasServer(_ text: String, key: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
        guard let range = yamlMCPServersRange(lines) else { return false }
        return yamlBlockRange(lines, start: range.headerIndex + 1, end: range.endIndex, key: key) != nil
    }

    static func yamlSetServer(_ text: String, key: String, command: String) -> String {
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        let entry = [
            "\(yamlBlockIndent)\(key):",
            "\(yamlBlockIndent)  command: \(yamlScalar(command))",
            "\(yamlBlockIndent)  args: []"
        ]
        guard let range = yamlMCPServersRange(lines) else {
            // 没有 mcp_servers 块：追加到文件末尾。
            var block = ["mcp_servers:"] + entry
            if !lines.isEmpty {
                if lines.last?.isEmpty == true { lines.removeLast() }
                block.insert("", at: 0)
            }
            lines.append(contentsOf: block)
            return lines.joined(separator: "\n") + "\n"
        }
        if let existing = yamlBlockRange(lines, start: range.headerIndex + 1, end: range.endIndex, key: key) {
            lines.replaceSubrange(existing, with: entry)
            return lines.joined(separator: "\n") + (text.hasSuffix("\n") ? "\n" : "")
        }
        // 插到 mcp_servers 块的最后一行非空内容之后。
        var insertAt = range.endIndex
        while insertAt > range.headerIndex + 1, lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty {
            insertAt -= 1
        }
        lines.insert(contentsOf: entry, at: insertAt)
        return lines.joined(separator: "\n") + (text.hasSuffix("\n") ? "\n" : "")
    }

    static func yamlRemoveServer(_ text: String, key: String) -> String {
        var lines = text.components(separatedBy: "\n")
        guard let range = yamlMCPServersRange(lines),
              let block = yamlBlockRange(lines, start: range.headerIndex + 1, end: range.endIndex, key: key) else {
            return text
        }
        lines.removeSubrange(block)
        // 块里没有别的条目了：把空掉的 mcp_servers 头也去掉（不留空壳）。
        let remaining = lines[(range.headerIndex + 1)..<min(lines.count, range.endIndex)]
        let hasOtherEntry = remaining.contains { line in
            line.hasPrefix(yamlBlockIndent) && !line.hasPrefix("    ") && line.contains(":")
        }
        if !hasOtherEntry {
            lines.remove(at: range.headerIndex)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Codex 的 TOML

    private static func tomlHeader(key: String) -> String {
        "mcp_servers.\(key)"
    }

    /// `[mcp_servers.deepsleep]` 小节在行数组里的范围（含标题行）。
    private static func tomlSectionRange(_ text: String, header: String) -> Range<Int>? {
        let lines = text.components(separatedBy: "\n")
        let marker = "[\(header)]"
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == marker }) else {
            return nil
        }
        var end = start + 1
        while end < lines.count {
            let trimmed = lines[end].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") { break }
            end += 1
        }
        return start..<end
    }

    static func tomlSetServer(_ text: String, key: String, command: String) -> String {
        var lines = text.isEmpty ? [] : text.components(separatedBy: "\n")
        let block = [
            "[\(tomlHeader(key: key))]",
            "command = \"\(command)\"",
            "args = []"
        ]
        if let range = tomlSectionRange(text, header: tomlHeader(key: key)) {
            var replacement = block
            if range.upperBound < lines.count { replacement.append("") }
            lines.replaceSubrange(range, with: replacement)
            return lines.joined(separator: "\n") + (text.hasSuffix("\n") || text.isEmpty ? "\n" : "")
        }
        if lines.last?.isEmpty == true { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append(contentsOf: block)
        return lines.joined(separator: "\n") + "\n"
    }

    static func tomlRemoveServer(_ text: String, key: String) -> String {
        guard let range = tomlSectionRange(text, header: tomlHeader(key: key)) else { return text }
        var lines = text.components(separatedBy: "\n")
        lines.removeSubrange(range)
        return lines.joined(separator: "\n")
    }

    // MARK: - 写文件

    private static func ensureParentDirectory(_ path: String) throws {
        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw MCPInstallError.writeFailed(path)
        }
    }

    private static func writeText(_ text: String, to path: String) throws {
        do {
            try text.write(toFile: path, atomically: true, encoding: .utf8)
        } catch {
            throw MCPInstallError.writeFailed(path)
        }
    }
}
