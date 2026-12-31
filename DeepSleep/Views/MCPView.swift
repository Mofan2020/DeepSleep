//
//  MCPView.swift
//  Deep Sleep
//
//  MCP 服务：把 deepsleep-mcp 一键接入各个 AI agent 的 MCP 配置，
//  也提供手动复制配置的片段。接入逻辑在 Core/MCPAgentInstaller.swift。
//

import SwiftUI
import AppKit

struct MCPView: View {

    @State private var agents: [MCPAgentDescriptor] = []
    @State private var installed: Set<String> = []
    @State private var detected: Set<String> = []
    @State private var message: String?
    @State private var errorText: String?
    @State private var copiedKey: String?

    /// 随应用打包的 MCP 服务器可执行文件路径。
    private var mcpPath: String {
        Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/deepsleep-mcp").path
    }

    private var installedCount: Int { installed.count }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                pathCard
                agentSection
                manualSection
            }
            .padding(20)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { refresh() }
    }

    // MARK: - 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(L10n.t("MCP 服务"))
                    .font(.title2.bold())
                if installedCount > 0 {
                    Text(L10n.f("已接入 {0} 个", installedCount))
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green.opacity(0.15)))
                        .foregroundStyle(.green)
                }
            }
            Text(L10n.t("把 Deep Sleep 的 MCP 服务器接到 AI agent 上，让 agent 调用 Deep Sleep 的全部操作（保持清醒、电源与计划、散热、监控、开发者工具、证书、DDNS、Mini Uptime 等）。"))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var pathCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L10n.t("MCP 服务器"))
                .font(.headline)
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                    .foregroundStyle(.secondary)
                Text(mcpPath)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button {
                    copy(mcpPath, key: "path")
                } label: {
                    Image(systemName: copiedKey == "path" ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .help(L10n.t("复制路径"))
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.08)))
            Text(L10n.t("agent 通过 stdio 启动它，它再把请求转给正在运行的 Deep Sleep；Deep Sleep 没在运行时第一次调用会自动拉起。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - agent 列表

    private var agentSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("一键接入"))
                .font(.headline)
            if let message {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            VStack(spacing: 0) {
                ForEach(agents) { agent in
                    agentRow(agent)
                    if agent.id != agents.last?.id {
                        Divider()
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.secondary.opacity(0.06)))
        }
    }

    private func agentRow(_ agent: MCPAgentDescriptor) -> some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(agent.name)
                        .font(.callout.weight(.medium))
                    if installed.contains(agent.id) {
                        Text(L10n.t("已接入"))
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.green.opacity(0.15)))
                            .foregroundStyle(.green)
                    } else if detected.contains(agent.id) {
                        Text(L10n.t("已检测到"))
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(shortPath(agent.configPath))
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(agent.configPath)
            }
            Spacer(minLength: 8)
            Button {
                copy(MCPAgentInstaller.manualSnippet(for: agent, mcpPath: mcpPath), key: agent.id)
            } label: {
                Image(systemName: copiedKey == agent.id ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help(L10n.t("复制这个 agent 的配置片段"))
            if installed.contains(agent.id) {
                Button(L10n.t("移除")) { uninstall(agent) }
                    .controlSize(.small)
            } else {
                Button(L10n.t("接入")) { install(agent) }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - 手动配置

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.t("手动配置"))
                .font(.headline)
            Text(L10n.t("把下面这段放进任何支持 MCP 的客户端的 mcpServers 配置里（不同客户端的位置和字段名略有差异，上面每个 agent 的复制按钮给的是对应格式）。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ZStack(alignment: .topTrailing) {
                ScrollView {
                    Text(MCPAgentInstaller.manualConfigJSON(mcpPath: mcpPath))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(height: 110)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.secondary.opacity(0.08)))
                Button {
                    copy(MCPAgentInstaller.manualConfigJSON(mcpPath: mcpPath), key: "manual")
                } label: {
                    Image(systemName: copiedKey == "manual" ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .padding(8)
                .help(L10n.t("复制配置"))
            }
        }
    }

    // MARK: - 动作

    private func refresh() {
        agents = MCPAgentInstaller.agents()
        var ins: Set<String> = []
        var det: Set<String> = []
        for agent in agents {
            if MCPAgentInstaller.isInstalled(agent) { ins.insert(agent.id) }
            if MCPAgentInstaller.isDetected(agent) { det.insert(agent.id) }
        }
        installed = ins
        detected = det
    }

    private func install(_ agent: MCPAgentDescriptor) {
        do {
            try MCPAgentInstaller.install(agent, mcpPath: mcpPath)
            errorText = nil
            message = L10n.f("已接入 {0}", agent.name)
        } catch {
            message = nil
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        refresh()
    }

    private func uninstall(_ agent: MCPAgentDescriptor) {
        do {
            try MCPAgentInstaller.uninstall(agent)
            errorText = nil
            message = L10n.f("已从 {0} 移除", agent.name)
        } catch {
            message = nil
            errorText = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        refresh()
    }

    private func copy(_ text: String, key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedKey = key
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if copiedKey == key { copiedKey = nil }
        }
    }

    private func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
