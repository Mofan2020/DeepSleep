//
//  CLIClient.swift
//  deepsleep
//
//  把一条控制请求发给正在运行的 Deep Sleep 应用（Unix socket，协议见
//  Shared/ControlProtocol.swift）。应用没在运行时与 deepsleep-mcp 一样
//  用 `open -g` 把它拉起来，再等 socket 出现。
//

import Foundation
import Darwin

struct CLIClientConfig {
    let socketPath: String
    let appPath: String?
    let timeout: TimeInterval
    let launchIfNeeded: Bool

    init(socketPath: String,
         appPath: String? = nil,
         timeout: TimeInterval = 240,
         launchIfNeeded: Bool = true) {
        self.socketPath = socketPath
        self.appPath = appPath
        self.timeout = timeout
        self.launchIfNeeded = launchIfNeeded
    }
}

struct CLIClient {

    let config: CLIClientConfig

    init(config: CLIClientConfig) {
        self.config = config
    }

    func call(method: String, params: JSONValue) -> Result<JSONValue, CLIError> {
        guard let fd = connect() else {
            return .failure(.connection(
                "Deep Sleep 没有在运行，也没能自动启动它（socket：\(config.socketPath)）。"
                    + "请先打开 Deep Sleep，或检查应用路径是否正确。"
            ))
        }
        defer { Darwin.close(fd) }
        UnixSocket.setTimeout(fd, seconds: config.timeout)
        do {
            let request = ControlRequest(id: 1, method: method, params: params)
            try UnixSocket.sendFrame(fd, request)
            let response = try UnixSocket.readFrame(fd, as: ControlResponse.self)
            if response.ok {
                return .success(response.result ?? .null)
            }
            let error = response.error ?? ControlErrorPayload(code: "failed", message: "Deep Sleep 返回了失败，但没有附带原因")
            return .failure(.remote(code: error.code, message: error.message))
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            return .failure(.connection("调用 Deep Sleep 失败：\(message)"))
        }
    }

    // MARK: - 连接

    private func connect() -> Int32? {
        if let fd = try? UnixSocket.connect(to: config.socketPath, timeout: 8) { return fd }
        guard config.launchIfNeeded else { return nil }
        guard let appPath = Self.appBundlePath(override: config.appPath) else { return nil }
        guard Self.launchApp(appPath: appPath) else { return nil }
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.3)
            if let fd = try? UnixSocket.connect(to: config.socketPath, timeout: 8) { return fd }
        }
        return nil
    }

    /// 从可执行文件位置推断所在的应用包；不在 .app 里时看环境变量与常见安装位置。
    static func appBundlePath(override: String?) -> String? {
        if let override, !override.isEmpty {
            return FileManager.default.fileExists(atPath: override) ? override : nil
        }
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

    static func launchApp(appPath: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        // -g：后台起来，不把应用窗口抢到前台。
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
}
