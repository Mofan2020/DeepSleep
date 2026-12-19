//
//  PrivilegedServerManager.swift
//  DeepSleepHelper
//
//  以 root 身份直接启动 Web 服务器（nginx 直接监听 80/443）。
//  只允许启动调用方 DevTools 目录下的 nginx/httpd/caddy，并且参数里的绝对路径必须落在该目录内。
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

struct PrivilegedServerError: Error { let message: String }

final class PrivilegedServerManager {

    private func fail<T>(_ message: String) -> Result<T, PrivilegedServerError> {
        .failure(PrivilegedServerError(message: message))
    }

    static let shared = PrivilegedServerManager()

    private final class Entry {
        let process: Process
        let logHandle: FileHandle?
        let label: String
        init(process: Process, logHandle: FileHandle?, label: String) {
            self.process = process
            self.logHandle = logHandle
            self.label = label
        }
    }

    private let lock = NSLock()
    private var running: [String: Entry] = [:]
    private var lastExit: [String: Int32] = [:]

    private init() {}

    /// 启动一个特权 Web 服务器；返回 (pid, label)。
    func start(id: String,
               executablePath: String,
               arguments: [String],
               workingDirectory: String,
               logFile: String,
               callerUID: uid_t) -> Result<(pid: Int32, label: String), PrivilegedServerError> {
        guard let devToolsRoot = expectedDevToolsRoot(uid: callerUID) else {
            return fail("无法确定调用方的 DevTools 目录")
        }
        guard !id.isEmpty, id.count <= 128 else { return fail("进程 id 不合法") }
        guard let executable = validateExistingPath(executablePath, root: devToolsRoot) else {
            return fail("可执行文件必须位于 DevTools 目录内")
        }
        let allowedNames = ["nginx", "httpd", "caddy"]
        guard allowedNames.contains(executable.lastPathComponent) else {
            return fail("只允许启动 nginx、httpd 或 caddy")
        }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            return fail("可执行文件不存在或没有执行权限")
        }
        guard let working = validateExistingPath(workingDirectory, root: devToolsRoot) else {
            return fail("工作目录必须位于 DevTools 目录内")
        }
        let workingType = (try? FileManager.default.attributesOfItem(atPath: working.path))?[.type] as? FileAttributeType
        guard workingType == .typeDirectory else {
            return fail("工作目录不存在")
        }
        guard let logURL = validateExistingPath(logFile, root: devToolsRoot) else {
            return fail("日志文件必须位于 DevTools 目录内")
        }
        guard arguments.count <= 64 else { return fail("参数过多") }
        for arg in arguments {
            guard arg.count <= 4096, !arg.contains("\0") else { return fail("参数不合法") }
            if arg.hasPrefix("/") {
                guard let path = validateExistingPath(arg, root: devToolsRoot) else {
                    return fail("参数路径必须位于 DevTools 目录内")
                }
                _ = path
            }
        }

        lock.lock()
        if let existing = running[id], existing.process.isRunning {
            lock.unlock()
            return .success((existing.process.processIdentifier, existing.label))
        }
        lock.unlock()

        let manager = FileManager.default
        try? manager.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: logURL.path) {
            manager.createFile(atPath: logURL.path, contents: nil)
        }
        try? manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: logURL.path)
        let logHandle: FileHandle?
        do {
            let handle = try FileHandle(forWritingTo: logURL)
            try handle.seekToEnd()
            let stamp = ISO8601DateFormatter().string(from: Date())
            let header = "\n=== \(stamp) 助手直接启动 \(executable.lastPathComponent) ===\n"
            try handle.write(contentsOf: Data(header.utf8))
            logHandle = handle
        } catch {
            logHandle = nil
        }
        // 兼容 Swift 的错误处理：上面 do/catch 里如果打开失败就不重定向输出
        let outputHandle: FileHandle
        if let logHandle {
            outputHandle = logHandle
        } else {
            outputHandle = FileHandle.nullDevice
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = working
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outputHandle
        process.standardError = outputHandle
        let serviceID = id
        process.terminationHandler = { [weak self] finished in
            let code = finished.terminationStatus
            self?.lock.lock()
            if let entry = self?.running.removeValue(forKey: serviceID) {
                try? entry.logHandle?.close()
                self?.lastExit[serviceID] = code
            }
            self?.lock.unlock()
        }
        do {
            try process.run()
        } catch {
            try? logHandle?.close()
            return fail("启动失败：\(error.localizedDescription)")
        }
        lock.lock()
        running[id] = Entry(process: process, logHandle: logHandle, label: executable.lastPathComponent)
        lastExit.removeValue(forKey: id)
        lock.unlock()
        return .success((process.processIdentifier, executable.lastPathComponent))
    }

    /// 停止指定进程：SIGTERM，等待 grace 秒后 SIGKILL。
    func stop(id: String, grace: TimeInterval) -> Result<Void, PrivilegedServerError> {
        lock.lock()
        guard let entry = running[id] else {
            lock.unlock()
            return .success(())
        }
        let process = entry.process
        lock.unlock()
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(max(0.1, min(grace, 30)))
            while process.isRunning && Date() < deadline {
                usleep(80_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                var waited = 0.0
                while process.isRunning && waited < 2.0 {
                    usleep(50_000)
                    waited += 0.05
                }
            }
        }
        lock.lock()
        if let current = running[id], current.process === process {
            running.removeValue(forKey: id)
            lastExit[id] = process.isRunning ? -9 : process.terminationStatus
        }
        try? entry.logHandle?.close()
        lock.unlock()
        return .success(())
    }

    /// 查询状态；返回 running、pid，以及退出后的 exitCode。
    func status(id: String) -> Result<(running: Bool, pid: Int32?, exitCode: Int32?), PrivilegedServerError> {
        lock.lock()
        defer { lock.unlock() }
        if let entry = running[id] {
            if entry.process.isRunning {
                return .success((true, entry.process.processIdentifier, nil))
            }
            return .success((false, nil, entry.process.terminationStatus))
        }
        if let code = lastExit[id] {
            return .success((false, nil, code))
        }
        return fail("没有这个进程")
    }

    /// 停止全部（助手退出 / 卸载时调用）。
    func stopAll() {
        lock.lock()
        let entries = Array(running.values)
        lock.unlock()
        for entry in entries where entry.process.isRunning {
            entry.process.terminate()
        }
    }

    private func expectedDevToolsRoot(uid: uid_t) -> URL? {
        guard let pw = getpwuid(uid), let dir = pw.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        guard !home.isEmpty, home.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: home)
            .appendingPathComponent("Library/Application Support/DeepSleep/DevTools", isDirectory: true)
            .standardizedFileURL
    }

    private func validateExistingPath(_ path: String, root: URL) -> URL? {
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("..") else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        // 解析符号链接后再检查根目录，防止有人在 DevTools 目录内放一个指向 /bin/sh 的符号链接骗助手以 root 执行。
        let rootResolved = root.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPath = rootResolved.hasSuffix("/") ? rootResolved : rootResolved + "/"
        let resolved = url.resolvingSymlinksInPath()
        guard url.path.hasPrefix(rootPath) || resolved.path.hasPrefix(rootPath) else { return nil }
        guard resolved.path.hasPrefix(rootPath) else { return nil }
        return resolved
    }
}
