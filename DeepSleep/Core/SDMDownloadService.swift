//
//  SDMDownloadService.swift
//  Deep Sleep
//
//  接入 SuperDownloadManager（SDM）的多线程下载。直接连 SDM 后端服务的本机
//  HTTP API（127.0.0.1:7958，Bearer token 来自 SDM 自己的 api.token），
//  不需要依赖 PATH 上的 sdm 命令行；SDM 后端没在跑时会尝试拉起已安装的
//  sdmd。SDM 不可用时由 DevToolsDownloader 退回内置下载器。
//
//  失败处理遵循：SDM 连续失败两次才回退到内置下载器；用户取消时直接取消。
//

import Foundation
import Darwin
import Security

public protocol DevSDMDownloading: Sendable {
    /// SDM 后端是否可用（必要时拉起）。返回 false 表示这台机器没有可用的 SDM。
    func isAvailable() async -> Bool
    /// 用 SDM 把一个文件下载到 destination。成功返回时文件已落盘；
    /// 失败抛错，由调用方计数并在两次失败后回退。
    func download(url: URL,
                  label: String,
                  channel: DevDownloadChannel,
                  destination: URL,
                  progress: (@Sendable (DevDownloadProgress) -> Void)?) async throws
}

public final class SDMDownloadService: DevSDMDownloading, @unchecked Sendable {

    public static let shared = SDMDownloadService()

    private let port: Int
    private let tokenURL: URL
    private let daemonCandidates: [String]
    private let session: URLSession
    private let lock = NSLock()
    private var launchAttempted = false

    public init(port: Int? = nil,
                tokenURL: URL? = nil,
                daemonCandidates: [String]? = nil) {
        let env = ProcessInfo.processInfo.environment
        if let port {
            self.port = port
        } else if let raw = env["SDM_API_PORT"], let parsed = Int(raw) {
            self.port = parsed
        } else {
            self.port = 7958
        }
        let home = NSHomeDirectory()
        let configDir: String = {
            if let override = env["SDM_CONFIG_DIR"], !override.isEmpty { return override }
            return "\(home)/Library/Application Support/SuperDownloadManager"
        }()
        self.tokenURL = tokenURL ?? URL(fileURLWithPath: "\(configDir)/api.token")
        if let daemonCandidates {
            self.daemonCandidates = daemonCandidates
        } else {
            var candidates: [String] = []
            if let raw = env["SDM_BACKEND_CMD"], !raw.trimmingCharacters(in: .whitespaces).isEmpty {
                if let first = raw.split(separator: " ").first.map(String.init) { candidates.append(first) }
            }
            candidates += [
                "/Applications/SuperDownloadManager.app/Contents/Resources/sdmd-daemon/sdmd",
                "\(home)/Applications/SuperDownloadManager.app/Contents/Resources/sdmd-daemon/sdmd",
                "/usr/local/bin/sdmd",
                "\(home)/.local/bin/sdmd"
            ]
            self.daemonCandidates = candidates
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.waitsForConnectivity = false
        self.session = URLSession(configuration: configuration)
    }

    // MARK: - 可用性

    /// 后端在跑或用安装目录里的 sdmd 拉起来后返回 true。
    public func isAvailable() async -> Bool {
        if await health() { return true }
        guard let daemon = daemonCandidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            return false
        }
        let shouldLaunch = lock.withLock { () -> Bool in
            if launchAttempted { return false }
            launchAttempted = true
            return true
        }
        guard shouldLaunch else { return await health() }

        ensureAPIToken()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: daemon)
        var env = ProcessInfo.processInfo.environment
        env["SDM_DAEMON"] = "1"
        env["SDM_API_PORT"] = String(port)
        if env["SDM_CONFIG_DIR"] == nil {
            env["SDM_CONFIG_DIR"] = tokenURL.deletingLastPathComponent().path
        }
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        for _ in 0..<30 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if await health() { return true }
            if !process.isRunning { break }
        }
        return await health()
    }

    /// 与 SDM 的 ensure_api_token 相同的契约：api.token 至少 32 字节、0600。
    private func ensureAPIToken() {
        if readToken() != nil { return }
        let manager = FileManager.default
        try? manager.createDirectory(at: tokenURL.deletingLastPathComponent(),
                                     withIntermediateDirectories: true)
        let fd = Darwin.open(tokenURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if fd < 0 { return }
        let token = Self.randomToken()
        let data = Data(token.utf8)
        data.withUnsafeBytes { raw in
            _ = Darwin.write(fd, raw.baseAddress, raw.count)
        }
        Darwin.close(fd)
    }

    private func readToken() -> String? {
        guard let text = try? String(contentsOf: tokenURL, encoding: .utf8) else { return nil }
        let token = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.count >= 32 ? token : nil
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let base64 = Data(bytes).base64EncodedString()
        return base64.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: - HTTP API

    private func health() async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/health") else { return false }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return false
            }
            return object["ok"] as? Bool == true
        } catch {
            return false
        }
    }

    private func call(_ method: String, args: [Any]) async throws -> Any? {
        guard let token = readToken() else {
            throw DevToolsError.downloadFailed(L10n.t("SDM 的 api.token 不存在或过短"))
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/call") else {
            throw DevToolsError.downloadFailed(L10n.t("SDM 地址不合法"))
        }
        let body: [String: Any] = ["method": method, "args": args]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw DevToolsError.downloadFailed(L10n.t("SDM 返回了非 HTTP 响应"))
            }
            if http.statusCode == 401 {
                throw DevToolsError.downloadFailed(L10n.t("SDM 拒绝了访问：API token 不匹配"))
            }
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw DevToolsError.downloadFailed(L10n.t("SDM 返回了无法解析的响应"))
            }
            if object["ok"] as? Bool != true {
                let message = object["error"] as? String ?? "HTTP \(http.statusCode)"
                throw DevToolsError.downloadFailed(L10n.f("SDM 调用 {0} 失败：{1}", method, message))
            }
            return object["result"]
        } catch let error as DevToolsError {
            throw error
        } catch {
            throw DevToolsError.downloadFailed(L10n.f("连不上 SDM 后端：{0}", error.localizedDescription))
        }
    }

    // MARK: - 下载

    public func download(url: URL,
                         label: String,
                         channel: DevDownloadChannel,
                         destination: URL,
                         progress: (@Sendable (DevDownloadProgress) -> Void)?) async throws {
        let manager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        try? manager.removeItem(at: destination)

        let options: [String: Any] = [
            "filename": destination.lastPathComponent,
            "save_dir": directory.path
        ]
        let created = try await call("create_task", args: [url.absoluteString, options]) as? [String: Any]
        guard let created, created["ok"] as? Bool == true,
              let taskID = created["task_id"] as? String, !taskID.isEmpty else {
            let message = (created?["error"] as? String) ?? ""
            throw DevToolsError.downloadFailed(message.isEmpty ? L10n.t("SDM 没能创建下载任务") : message)
        }

        let routeLabel = "SDM · \(label)"
        var lastBytes: Int64 = -1
        var lastTotal: Int64?
        var completed = false
        while !completed {
            if Task.isCancelled {
                await cancelAndRemove(taskID: taskID)
                try? manager.removeItem(at: destination)
                throw DevToolsError.cancelled
            }
            let rawTasks = try await call("get_tasks", args: []) as? [[String: Any]] ?? []
            guard let task = rawTasks.first(where: { ($0["id"] as? String) == taskID }) else {
                try? manager.removeItem(at: destination)
                throw DevToolsError.downloadFailed(L10n.t("SDM 任务已从列表里消失"))
            }
            let state = task["state"] as? String ?? ""
            let done = (task["bytes_done"] as? NSNumber)?.int64Value ?? 0
            let total = (task["total_bytes"] as? NSNumber)?.int64Value
            if done != lastBytes || total != lastTotal {
                lastBytes = done
                lastTotal = total
                progress?(DevDownloadProgress(routeLabel: routeLabel,
                                              channel: channel,
                                              bytesReceived: done,
                                              totalBytes: (total ?? 0) > 0 ? total : nil))
            }
            switch state {
            case "completed":
                let reported = task["destination"] as? String ?? destination.path
                if reported != destination.path, manager.fileExists(atPath: reported) {
                    try? manager.removeItem(at: destination)
                    try manager.moveItem(atPath: reported, toPath: destination.path)
                }
                _ = try? await call("remove_task", args: [taskID, false])
                guard manager.fileExists(atPath: destination.path) else {
                    throw DevToolsError.downloadFailed(L10n.t("SDM 显示已完成，但目标文件不存在"))
                }
                completed = true
            case "failed", "cancelled":
                let message = task["error_message"] as? String ?? ""
                _ = try? await call("remove_task", args: [taskID, true])
                try? manager.removeItem(at: destination)
                throw DevToolsError.downloadFailed(
                    message.isEmpty ? L10n.f("SDM 任务状态：{0}", state)
                                    : L10n.f("SDM 下载失败：{0}", message))
            default:
                do {
                    try await Task.sleep(nanoseconds: 500_000_000)
                } catch {
                    await cancelAndRemove(taskID: taskID)
                    try? manager.removeItem(at: destination)
                    throw DevToolsError.cancelled
                }
            }
        }
    }

    private func cancelAndRemove(taskID: String) async {
        _ = try? await call("cancel_task", args: [taskID])
        _ = try? await call("remove_task", args: [taskID, true])
    }
}
