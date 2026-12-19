//
//  DevToolsProcess.swift
//  Deep Sleep
//
//  短命令执行（initdb、pip、源码编译步骤）与本地端口探测。
//  子进程只传参数数组，不经 shell。
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct DevToolsCommandResult: Sendable {
    public var status: Int32
    public var output: String
    public var timedOut: Bool
    public var cancelled: Bool = false

    public var succeeded: Bool { status == 0 && !timedOut && !cancelled }
}

public enum DevToolsProcessRunner {

    /// 跑一个命令，stdout/stderr 合并写入 `logFile`（不给则写到临时文件并读回）。
    /// 超时或所属 Task 被取消时先 terminate，1 秒后 SIGKILL；取消单独标记为 cancelled。
    public static func run(executable: URL,
                           arguments: [String],
                           workingDirectory: URL? = nil,
                           environment: [String: String]? = nil,
                           timeout: TimeInterval = 600,
                           logFile: URL? = nil,
                           appendLog: Bool = true,
                           standardInput: Data? = nil) async -> DevToolsCommandResult {
        let manager = FileManager.default
        let captureURL: URL
        let temporary: Bool
        if let logFile {
            captureURL = logFile
            temporary = false
            try? manager.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !appendLog { try? manager.removeItem(at: logFile) }
            if !manager.fileExists(atPath: logFile.path) {
                manager.createFile(atPath: logFile.path, contents: nil)
            }
        } else {
            captureURL = manager.temporaryDirectory
                .appendingPathComponent("deepsleep-devtools-cmd-\(UUID().uuidString).log")
            temporary = true
            manager.createFile(atPath: captureURL.path, contents: nil)
        }

        let outputHandle = try? FileHandle(forWritingTo: captureURL)
        if let outputHandle { try? outputHandle.seekToEnd() }
        if Task.isCancelled {
            try? outputHandle?.close()
            if temporary { try? manager.removeItem(at: captureURL) }
            return DevToolsCommandResult(status: -1, output: "", timedOut: false, cancelled: true)
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let workingDirectory { process.currentDirectoryURL = workingDirectory }
        if let environment {
            var merged = ProcessInfo.processInfo.environment
            for (key, value) in environment { merged[key] = value }
            process.environment = merged
        }
        let inputPipe: Pipe? = standardInput == nil ? nil : Pipe()
        process.standardInput = inputPipe ?? FileHandle.nullDevice
        process.standardOutput = outputHandle ?? FileHandle.nullDevice
        process.standardError = outputHandle ?? FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            try? inputPipe?.fileHandleForWriting.close()
            try? outputHandle?.close()
            if temporary { try? manager.removeItem(at: captureURL) }
            return DevToolsCommandResult(status: -1, output: error.localizedDescription, timedOut: false)
        }
        if let inputPipe, let standardInput {
            do {
                try inputPipe.fileHandleForWriting.write(contentsOf: standardInput)
            } catch {
                // 子进程提前退出时写入会失败，退出状态照常从 process 读。
            }
            try? inputPipe.fileHandleForWriting.close()
        }

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        var cancelled = false
        while process.isRunning {
            if Task.isCancelled {
                cancelled = true
                process.terminate()
                break
            }
            if Date() >= deadline {
                timedOut = true
                process.terminate()
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        if timedOut || cancelled {
            // terminate 之后仍不退出就 SIGKILL。取消后的 Task.sleep 会立即返回，
            // 这里用 usleep 等待，避免取消状态下空转。
            var waited = 0.0
            while process.isRunning && waited < 1.0 {
                usleep(50_000)
                waited += 0.05
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
        }
        // 等进程彻底结束，拿到退出码。
        var spins = 0
        while process.isRunning && spins < 40 {
            usleep(25_000)
            spins += 1
        }
        let status = process.isRunning ? -2 : process.terminationStatus
        try? outputHandle?.close()

        var text = ""
        if let data = try? Data(contentsOf: captureURL) {
            // 过长的构建日志只保留尾部，避免把几 MB 文本塞进错误提示。
            let limit = 64 * 1024
            let slice = data.count > limit ? data.suffix(limit) : data
            text = String(decoding: slice, as: UTF8.self)
        }
        if temporary { try? manager.removeItem(at: captureURL) }
        return DevToolsCommandResult(status: status, output: text, timedOut: timedOut, cancelled: cancelled)
    }
}

public enum DevToolsPortProbe {

    /// 非阻塞 connect 探测本机 TCP 端口是否可连接。
    public static func canConnect(host: String, port: Int, timeout: TimeInterval = 0.25) -> Bool {
        guard (1...65535).contains(port) else { return false }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &result) == 0, let first = result else {
            return false
        }
        defer { freeaddrinfo(result) }

        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let rc = connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if rc == 0 {
                    close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let waitMs = Int32(max(1, timeout * 1000))
                    let polled = poll(&pfd, 1, waitMs)
                    if polled > 0 {
                        var soError: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0 && soError == 0 {
                            close(fd)
                            return true
                        }
                    }
                }
                close(fd)
            }
            current = info.pointee.ai_next
        }
        return false
    }

    /// 轮询等端口打开（给服务启动就绪用）。
    public static func waitUntilOpen(host: String, port: Int, timeout: TimeInterval, processRunning: (() -> Bool)? = nil) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let processRunning, !processRunning() { return false }
            if canConnect(host: host, port: port) { return true }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return false
    }
}
