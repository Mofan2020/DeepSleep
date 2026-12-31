//
//  test-mcp-agent-installer.swift
//  DeepSleep 回归测试
//
//  MCP 接入器：支持的 agent 数量（≥10，含 Hermes 与 OpenClaw）、
//  JSON / JSON5 / YAML / TOML 四种配置里条目写入与移除、原有配置保留、
//  重复安装幂等、以及手动配置片段。
//  全部在临时目录里跑，不碰用户真实的 agent 配置。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
    }
}

@main
struct MCPAgentInstallerTests {
    static func main() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ds-mcp-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let homePath = home.path
        let env: [String: String] = ["HERMES_HOME": "\(homePath)/.hermes"]
        let mcpPath = "/Applications/Deep Sleep.app/Contents/MacOS/deepsleep-mcp"

        let agents = MCPAgentInstaller.agents(home: homePath, environment: env)
        check("支持的 agent 不少于 10 个", agents.count >= 10, "\(agents.count) 个")
        check("包含 Hermes", agents.contains { $0.id == "hermes" })
        check("包含 OpenClaw", agents.contains { $0.id == "openclaw" })
        check("全部 agent 的配置文件都在临时目录里", agents.allSatisfy { $0.configPath.hasPrefix(homePath) })
        check("每个 agent 都有名字和格式", agents.allSatisfy { !$0.name.isEmpty })

        // MARK: JSON（Claude Code）：保留原有键、写入到 mcpServers、重复安装不变
        if let claude = MCPAgentInstaller.agent(id: "claudeCode", home: homePath, environment: env) {
            let initial = """
            {"numStartups": 3, "mcpServers": {"other": {"command": "/bin/other"}}}
            """
            try initial.write(toFile: claude.configPath, atomically: true, encoding: .utf8)
            check("初始未接入", !MCPAgentInstaller.isInstalled(claude))
            check("检测到已存在配置", MCPAgentInstaller.isDetected(claude))
            try MCPAgentInstaller.install(claude, mcpPath: mcpPath)
            check("JSON 接入后 isInstalled", MCPAgentInstaller.isInstalled(claude))
            let data = try Data(contentsOf: URL(fileURLWithPath: claude.configPath))
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
            check("原有顶层键保留", (obj["numStartups"] as? Int) == 3)
            let servers = obj["mcpServers"] as? [String: Any] ?? [:]
            check("原有服务器条目保留", servers["other"] != nil)
            let entry = servers["deepsleep"] as? [String: Any] ?? [:]
            check("command 指向 deepsleep-mcp", (entry["command"] as? String) == mcpPath)
            check("type 是 stdio", (entry["type"] as? String) == "stdio")
            try MCPAgentInstaller.install(claude, mcpPath: mcpPath)
            let again = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: claude.configPath))) as? [String: Any] ?? [:]
            let serversAgain = again["mcpServers"] as? [String: Any] ?? [:]
            check("重复安装不产生重复条目", serversAgain.count == 2)
            try MCPAgentInstaller.uninstall(claude)
            check("JSON 移除后 isInstalled 为 false", !MCPAgentInstaller.isInstalled(claude))
            let after = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: claude.configPath))) as? [String: Any] ?? [:]
            check("移除后其他配置还在", (after["numStartups"] as? Int) == 3)
        } else {
            check("找到 Claude Code 描述", false)
        }

        // MARK: JSON5（OpenClaw）：带注释与尾逗号的原文件
        if let openclaw = MCPAgentInstaller.agent(id: "openclaw", home: homePath, environment: env) {
            try fm.createDirectory(atPath: URL(fileURLWithPath: openclaw.configPath).deletingLastPathComponent().path,
                                   withIntermediateDirectories: true)
            let json5Text = """
            // OpenClaw 的配置允许注释
            {
              "gateway": {
                "bind": "127.0.0.1", // 本机
              },
              "mcp": {
                "servers": {
                  "existing": { "command": "/bin/existing", "args": [], },
                },
              },
            }
            """
            try json5Text.write(toFile: openclaw.configPath, atomically: true, encoding: .utf8)
            check("JSON5 初始未接入", !MCPAgentInstaller.isInstalled(openclaw))
            try MCPAgentInstaller.install(openclaw, mcpPath: mcpPath)
            check("JSON5 接入后 isInstalled", MCPAgentInstaller.isInstalled(openclaw))
            let raw = try Data(contentsOf: URL(fileURLWithPath: openclaw.configPath))
            let obj = try JSONSerialization.jsonObject(with: raw) as? [String: Any] ?? [:]
            let servers = ((obj["mcp"] as? [String: Any])?["servers"] as? [String: Any]) ?? [:]
            check("OpenClaw 写在 mcp.servers 下", servers["deepsleep"] != nil)
            check("OpenClaw 原有服务器保留", servers["existing"] != nil)
            let entry = servers["deepsleep"] as? [String: Any] ?? [:]
            check("OpenClaw 条目 enabled=true", (entry["enabled"] as? Bool) == true)
            check("OpenClaw 条目 command 正确", (entry["command"] as? String) == mcpPath)
            try MCPAgentInstaller.uninstall(openclaw)
            check("JSON5 移除后 isInstalled 为 false", !MCPAgentInstaller.isInstalled(openclaw))
        } else {
            check("找到 OpenClaw 描述", false)
        }

        // MARK: YAML（Hermes）：已有 mcp_servers 区块时插入条目，移除时只删自己
        if let hermes = MCPAgentInstaller.agent(id: "hermes", home: homePath, environment: env) {
            try fm.createDirectory(atPath: URL(fileURLWithPath: hermes.configPath).deletingLastPathComponent().path,
                                   withIntermediateDirectories: true)
            let yamlText = """
            model:
              default: deepseek-v4.1-flash
            mcp_servers:
              other:
                command: /bin/other
                args: []
            theme: dark
            """
            try yamlText.write(toFile: hermes.configPath, atomically: true, encoding: .utf8)
            check("YAML 初始未接入", !MCPAgentInstaller.isInstalled(hermes))
            try MCPAgentInstaller.install(hermes, mcpPath: mcpPath)
            check("YAML 接入后 isInstalled", MCPAgentInstaller.isInstalled(hermes))
            let text = try String(contentsOfFile: hermes.configPath, encoding: .utf8)
            check("YAML 保留了 model", text.contains("default: deepseek-v4.1-flash"))
            check("YAML 保留了 other 服务器", text.contains("other:"))
            check("YAML 保留了 theme", text.contains("theme: dark"))
            let deepsleepLines = text.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces) == "deepsleep:" }
            check("YAML 只有一个 deepsleep 条目", deepsleepLines.count == 1, "\(deepsleepLines.count) 个")
            check("YAML 的 command 正确", text.contains(mcpPath))
            try MCPAgentInstaller.install(hermes, mcpPath: mcpPath)
            let textAgain = try String(contentsOfFile: hermes.configPath, encoding: .utf8)
            let countAgain = textAgain.components(separatedBy: "\n").filter { $0.trimmingCharacters(in: .whitespaces) == "deepsleep:" }.count
            check("YAML 重复安装不重复写条目", countAgain == 1, "\(countAgain) 个")
            try MCPAgentInstaller.uninstall(hermes)
            check("YAML 移除后 isInstalled 为 false", !MCPAgentInstaller.isInstalled(hermes))
            let afterText = try String(contentsOfFile: hermes.configPath, encoding: .utf8)
            check("YAML 移除后 other 与 model 都在", afterText.contains("other:") && afterText.contains("default: deepseek-v4.1-flash"))
        } else {
            check("找到 Hermes 描述", false)
        }

        // MARK: TOML（Codex CLI）
        if let codex = MCPAgentInstaller.agent(id: "codex", home: homePath, environment: env) {
            try fm.createDirectory(atPath: URL(fileURLWithPath: codex.configPath).deletingLastPathComponent().path,
                                   withIntermediateDirectories: true)
            let tomlText = """
            model = "gpt-5"

            [tui]
            theme = "dark"
            """
            try tomlText.write(toFile: codex.configPath, atomically: true, encoding: .utf8)
            try MCPAgentInstaller.install(codex, mcpPath: mcpPath)
            check("TOML 接入后 isInstalled", MCPAgentInstaller.isInstalled(codex))
            let text = try String(contentsOfFile: codex.configPath, encoding: .utf8)
            check("TOML 新增 mcp_servers.deepsleep 小节", text.contains("[mcp_servers.deepsleep]"))
            check("TOML 原有键保留", text.contains("model = \"gpt-5\"") && text.contains("[tui]"))
            check("TOML command 正确", text.contains(mcpPath))
            try MCPAgentInstaller.install(codex, mcpPath: mcpPath)
            let textAgain = try String(contentsOfFile: codex.configPath, encoding: .utf8)
            check("TOML 重复安装不重复小节",
                  textAgain.components(separatedBy: "[mcp_servers.deepsleep]").count == 2)
            try MCPAgentInstaller.uninstall(codex)
            check("TOML 移除后 isInstalled 为 false", !MCPAgentInstaller.isInstalled(codex))
            let afterText = try String(contentsOfFile: codex.configPath, encoding: .utf8)
            check("TOML 移除后原有内容还在", afterText.contains("model = \"gpt-5\""))
        } else {
            check("找到 Codex 描述", false)
        }

        // MARK: 其他 JSON 变体各自的键路径
        let variants: [(String, String)] = [
            ("opencode", "mcp"), ("zed", "context_servers"), ("vscode", "servers")
        ]
        for (id, key) in variants {
            guard let agent = MCPAgentInstaller.agent(id: id, home: homePath, environment: env) else {
                check("找到 \(id) 描述", false)
                continue
            }
            try fm.createDirectory(atPath: URL(fileURLWithPath: agent.configPath).deletingLastPathComponent().path,
                                   withIntermediateDirectories: true)
            try MCPAgentInstaller.install(agent, mcpPath: mcpPath)
            let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: agent.configPath))) as? [String: Any] ?? [:]
            let table = obj[key] as? [String: Any] ?? [:]
            check("\(id) 写在 \(key).deepsleep 下", table["deepsleep"] != nil, String(describing: obj.keys))
            try MCPAgentInstaller.uninstall(agent)
            check("\(id) 移除后 isInstalled 为 false", !MCPAgentInstaller.isInstalled(agent))
        }

        // MARK: 手动配置片段
        let generic = MCPAgentInstaller.manualConfigJSON(mcpPath: mcpPath)
        check("通用片段含 mcpServers.deepsleep", generic.contains("\"mcpServers\"") && generic.contains("\"deepsleep\""))
        check("通用片段含 mcp 路径", generic.contains(mcpPath))
        if let claude = MCPAgentInstaller.agent(id: "claudeCode", home: homePath, environment: env) {
            let snippet = MCPAgentInstaller.manualSnippet(for: claude, mcpPath: mcpPath)
            check("Claude Code 片段可被解析成 JSON", (try? JSONSerialization.jsonObject(with: Data(snippet.utf8))) != nil)
        }
        if let hermes = MCPAgentInstaller.agent(id: "hermes", home: homePath, environment: env) {
            let snippet = MCPAgentInstaller.manualSnippet(for: hermes, mcpPath: mcpPath)
            check("Hermes 片段是 mcp_servers YAML", snippet.contains("mcp_servers:") && snippet.contains("command:"))
        }
        if let codex = MCPAgentInstaller.agent(id: "codex", home: homePath, environment: env) {
            let snippet = MCPAgentInstaller.manualSnippet(for: codex, mcpPath: mcpPath)
            check("Codex 片段是 mcp_servers.deepsleep TOML", snippet.contains("[mcp_servers.deepsleep]"))
        }

        print("通过 \(passed)，失败 \(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
