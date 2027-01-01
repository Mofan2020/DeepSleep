//
//  PrivilegedServerManager.swift
//  DeepSleepHelper
//
//  以 root 身份直接启动 Web 服务器（nginx 直接监听 80/443）。
//  只允许启动调用方 DevTools 目录下的 nginx/httpd/caddy，并且参数里的绝对路径必须落在该目录内。
//
//  运行的进程记录会以 root-only JSON 存在 /var/run，助手重启（更新、被 launchd
//  重新拉起）后会按 PID + 可执行文件路径接管仍在运行的子进程。否则旧 nginx
//  master 会成为无人认领的 root 进程，继续占着 80/443，而新助手对它一无所知。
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

    private struct PersistedRecord: Codable {
        let id: String
        let pid: Int32
        let executablePath: String
        let label: String
    }

    private final class Entry {
        let pid: Int32
        let process: Process?
        let logHandle: FileHandle?
        let label: String
        let executablePath: String

        init(process: Process, logHandle: FileHandle?, label: String, executablePath: String) {
            self.pid = process.processIdentifier
            self.process = process
            self.logHandle = logHandle
            self.label = label
            self.executablePath = executablePath
        }

        init(adoptedPID: Int32, logHandle: FileHandle?, label: String, executablePath: String) {
            self.pid = adoptedPID
            self.process = nil
            self.logHandle = logHandle
            self.label = label
            self.executablePath = executablePath
        }

        var isRunning: Bool {
            if let process { return process.isRunning }
            return PrivilegedServerManager.processIsAlive(pid)
        }
    }

    private static let statePath = "/var/run/com.skyc8266.deepsleep.privilegedservers.json"
    private static let allowedNames = ["nginx", "httpd", "caddy"]

    private let lock = NSLock()
    private var running: [String: Entry] = [:]
    private var lastExit: [String: Int32] = [:]

    private init() {
        restorePersisted()
    }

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
        guard Self.allowedNames.contains(executable.lastPathComponent) else {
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
        if let existing = running[id] {
            if existing.isRunning {
                lock.unlock()
                return .success((existing.pid, existing.label))
            }
            running.removeValue(forKey: id)
            persistLocked()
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

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = working
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle ?? FileHandle.nullDevice
        process.standardError = logHandle ?? FileHandle.nullDevice
        let serviceID = id
        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.lock.lock()
            if let entry = self.running[serviceID], entry.process === finished {
                self.running.removeValue(forKey: serviceID)
                try? entry.logHandle?.close()
                self.lastExit[serviceID] = finished.terminationStatus
                self.persistLocked()
            }
            self.lock.unlock()
        }
        do {
            try process.run()
        } catch {
            try? logHandle?.close()
            return fail("启动失败：\(error.localizedDescription)")
        }
        let entry = Entry(process: process, logHandle: logHandle,
                          label: executable.lastPathComponent,
                          executablePath: executable.path)
        lock.lock()
        running[id] = entry
        lastExit.removeValue(forKey: id)
        persistLocked()
        lock.unlock()
        return .success((entry.pid, entry.label))
    }

    /// 停止指定进程：SIGTERM，等待 grace 秒后 SIGKILL。
    func stop(id: String, grace: TimeInterval) -> Result<Void, PrivilegedServerError> {
        lock.lock()
        guard let entry = running[id] else {
            lock.unlock()
            return .success(())
        }
        lock.unlock()
        var finalCode: Int32 = 0
        let waitLimit = max(0.1, min(grace, 30))
        if let process = entry.process {
            if process.isRunning {
                process.terminate()
                let deadline = Date().addingTimeInterval(waitLimit)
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
            finalCode = process.isRunning ? -9 : process.terminationStatus
        } else {
            if Self.processIsAlive(entry.pid) {
                kill(entry.pid, SIGTERM)
                if !waitUntilGone(entry.pid, timeout: waitLimit) {
                    kill(entry.pid, SIGKILL)
                    if !waitUntilGone(entry.pid, timeout: 2.0) {
                        finalCode = -9
                    }
                }
            }
        }
        lock.lock()
        if let current = running[id], current.pid == entry.pid {
            running.removeValue(forKey: id)
            lastExit[id] = finalCode
        }
        try? entry.logHandle?.close()
        persistLocked()
        lock.unlock()
        return .success(())
    }

    /// 查询状态；返回 running、pid，以及退出后的 exitCode。
    func status(id: String) -> Result<(running: Bool, pid: Int32?, exitCode: Int32?), PrivilegedServerError> {
        lock.lock()
        defer { lock.unlock() }
        if let entry = running[id] {
            if entry.isRunning {
                return .success((true, entry.pid, nil))
            }
            let code = entry.process.map { $0.isRunning ? -1 : $0.terminationStatus } ?? -1
            running.removeValue(forKey: id)
            lastExit[id] = code
            persistLocked()
            return .success((false, nil, code))
        }
        if let code = lastExit[id] {
            return .success((false, nil, code))
        }
        return fail("没有这个进程")
    }

    /// 停止全部（助手退出 / 卸载时调用）。
    func stopAll() {
        lock.lock()
        let ids = Array(running.keys)
        lock.unlock()
        for id in ids {
            _ = stop(id: id, grace: 2)
        }
    }

    // MARK: - 运行中进程的持久化与接管

    private func restorePersisted() {
        let url = URL(fileURLWithPath: Self.statePath)
        guard let data = try? Data(contentsOf: url),
              let records = try? JSONDecoder().decode([PersistedRecord].self, from: data) else {
            return
        }
        for record in records {
            guard let normalized = Self.normalizedExecutable(record.executablePath),
                  Self.looksLikeAllowedExecutable(normalized),
                  Self.processIsAlive(record.pid),
                  let actual = Self.executablePath(of: record.pid),
                  actual == normalized else {
                continue
            }
            running[record.id] = Entry(adoptedPID: record.pid, logHandle: nil,
                                       label: record.label, executablePath: normalized)
        }
        persistLocked()
    }

    private func persistLocked() {
        let records = running.map { key, entry in
            PersistedRecord(id: key, pid: entry.pid,
                            executablePath: entry.executablePath, label: entry.label)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(records) else { return }
        let url = URL(fileURLWithPath: Self.statePath)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            // 记录写失败不阻止服务运行；下次助手重启只是无法接管这个进程。
        }
    }

    private static func normalizedExecutable(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.contains("..") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
            .resolvingSymlinksInPath().path
    }

    private static func looksLikeAllowedExecutable(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        guard allowedNames.contains(name) else { return false }
        return path.contains("/Library/Application Support/DeepSleep/DevTools/")
    }

    private static func executablePath(of pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = buffer.withUnsafeMutableBytes { raw in
            proc_pidpath(pid, raw.baseAddress, UInt32(raw.count))
        }
        guard length > 0 else { return nil }
        return normalizedExecutable(String(cString: buffer))
    }

    private static func processIsAlive(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    private func waitUntilGone(_ pid: Int32, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Self.processIsAlive(pid) && Date() < deadline {
            usleep(80_000)
        }
        return !Self.processIsAlive(pid)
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
