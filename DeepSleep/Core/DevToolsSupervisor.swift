//
//  DevToolsSupervisor.swift
//  Deep Sleep
//
//  常驻服务的进程管理：启动、就绪等待、优雅停止（SIGTERM → 等待 → SIGKILL）、
//  日志落盘与意外退出回调。全部在主线程上维护状态，Process 回调切回 MainActor。
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum DevReadiness: Sendable, Equatable {
    /// 启动后立即可用（没有端口要等）。
    case immediate
    /// 等 TCP 端口可连接才算就绪。
    case tcp(host: String, port: Int, timeout: TimeInterval)

    public var timeout: TimeInterval {
        switch self {
        case .immediate: return 0
        case .tcp(_, _, let timeout): return timeout
        }
    }
}

public struct DevProcessLaunch: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: URL
    public var logFile: URL
    public var readiness: DevReadiness
    /// 由特权助手以 root 身份启动（Web 服务器直接监听 80/443）。
    public var requiresPrivilegedServer: Bool

    public init(executable: URL,
                arguments: [String],
                environment: [String: String] = [:],
                workingDirectory: URL,
                logFile: URL,
                readiness: DevReadiness = .immediate,
                requiresPrivilegedServer: Bool = false) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.logFile = logFile
        self.readiness = readiness
        self.requiresPrivilegedServer = requiresPrivilegedServer
    }
}

@MainActor
public final class DevToolsSupervisor {

    public struct ExitRecord: Equatable, Sendable {
        public var code: Int32
        public var date: Date
        public var unexpected: Bool
    }

    private struct RunningEntry {
        let process: Process
        let logHandle: FileHandle
        let logFile: URL
        let label: String
        let startedAt: Date
    }

    private struct RemoteEntry {
        let pid: Int32
        let logFile: URL
        let label: String
        let startedAt: Date
    }

    private var running: [UUID: RunningEntry] = [:]
    private var remoteRunning: [UUID: RemoteEntry] = [:]
    private var remoteMonitors: [UUID: Task<Void, Never>] = [:]
    private var stopping: Set<UUID> = []
    public private(set) var lastExit: [UUID: ExitRecord] = [:]
    public var onUnexpectedExit: ((UUID, Int32) -> Void)?
    /// 由特权助手执行的外部进程启动/停止/查询（由 DevToolsService 注入，测试里可以不设置）。
    public var privilegedStart: ((UUID, DevProcessLaunch) async throws -> Int32)?
    public var privilegedStop: ((UUID, TimeInterval) async -> Void)?
    public var privilegedQuery: ((UUID) async -> (running: Bool, exitCode: Int32?)?)?

    public init() {}

    public func isRunning(_ id: UUID) -> Bool {
        if remoteRunning[id] != nil { return true }
        guard let entry = running[id] else { return false }
        return entry.process.isRunning
    }

    public func pid(for id: UUID) -> Int32? {
        if let remote = remoteRunning[id] { return remote.pid }
        guard let entry = running[id], entry.process.isRunning else { return nil }
        return entry.process.processIdentifier
    }

    public var runningIDs: [UUID] { Array(Set(running.keys).union(remoteRunning.keys)) }

    /// 启动服务。返回 PID；若就绪等待失败会停止进程并抛错。
    @discardableResult
    public func start(id: UUID,
                      label: String,
                      launch: DevProcessLaunch,
                      readinessTimeoutOverride: TimeInterval? = nil) async throws -> Int32 {
        if let existing = running[id], existing.process.isRunning {
            throw DevToolsError.launchFailed(L10n.f("{0} 已经在运行", label))
        }
        if remoteRunning[id] != nil {
            throw DevToolsError.launchFailed(L10n.f("{0} 已经在运行", label))
        }

        let manager = FileManager.default
        try manager.createDirectory(at: launch.logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: launch.logFile.path) {
            manager.createFile(atPath: launch.logFile.path, contents: nil)
        }
        let logHandle: FileHandle
        do {
            logHandle = try FileHandle(forWritingTo: launch.logFile)
            try logHandle.seekToEnd()
        } catch {
            throw DevToolsError.launchFailed(error.localizedDescription)
        }

        let stamp = ISO8601DateFormatter().string(from: Date())
        let commandLine = ([launch.executable.path] + launch.arguments).joined(separator: " ")
        let header = "\n=== \(stamp) 启动 \(label) ===\n\(commandLine)\n"
        try? logHandle.write(contentsOf: Data(header.utf8))

        if launch.requiresPrivilegedServer {
            try? logHandle.close()
            return try await startPrivileged(id: id, label: label, launch: launch,
                                             timeout: readinessTimeoutOverride ?? launch.readiness.timeout)
        }

        let process = Process()
        process.executableURL = launch.executable
        process.arguments = launch.arguments
        process.currentDirectoryURL = launch.workingDirectory
        var env = ProcessInfo.processInfo.environment
        for (key, value) in launch.environment { env[key] = value }
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle

        let serviceID = id
        process.terminationHandler = { finished in
            let code = finished.terminationStatus
            Task { @MainActor [weak self] in
                self?.handleExit(id: serviceID, code: code)
            }
        }

        do {
            try process.run()
        } catch {
            try? logHandle.close()
            throw DevToolsError.launchFailed(error.localizedDescription)
        }

        running[id] = RunningEntry(process: process,
                                   logHandle: logHandle,
                                   logFile: launch.logFile,
                                   label: label,
                                   startedAt: Date())

        let timeout = readinessTimeoutOverride ?? launch.readiness.timeout
        switch launch.readiness {
        case .immediate:
            return process.processIdentifier
        case .tcp(let host, let port, _):
            let ready = await DevToolsPortProbe.waitUntilOpen(host: host, port: port, timeout: timeout) {
                process.isRunning
            }
            if !ready {
                let exited = !process.isRunning
                let exitCode = exited ? process.terminationStatus : nil
                await stop(id: id, grace: 2.0)
                if let exitCode {
                    throw DevToolsError.launchFailed(
                        L10n.f("{0} 启动后立即退出（退出码 {1}），请查看日志：{2}", label, exitCode, launch.logFile.path)
                    )
                }
                throw DevToolsError.launchFailed(
                    L10n.f("{0} 在 {1} 秒内没有就绪（端口 {2}），请查看日志：{3}", label, Int(timeout), port, launch.logFile.path)
                )
            }
            return process.processIdentifier
        }
    }

    /// 通过特权助手以 root 身份启动 Web 服务器（直接监听 80/443）。
    private func startPrivileged(id: UUID,
                                 label: String,
                                 launch: DevProcessLaunch,
                                 timeout: TimeInterval) async throws -> Int32 {
        guard let privilegedStart else {
            throw DevToolsError.launchFailed(L10n.t("特权助手不可用，无法直接监听 80/443"))
        }
        let pid: Int32
        do {
            pid = try await privilegedStart(id, launch)
        } catch {
            throw DevToolsError.launchFailed(error.localizedDescription)
        }
        remoteRunning[id] = RemoteEntry(pid: pid, logFile: launch.logFile, label: label, startedAt: Date())
        let monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, self.remoteRunning[id] != nil else { return }
                guard let query = await self.privilegedQuery?(id) else { continue }
                if !query.running {
                    self.handleRemoteExit(id: id, code: query.exitCode ?? -1)
                    return
                }
            }
        }
        remoteMonitors[id] = monitor

        switch launch.readiness {
        case .immediate:
            return pid
        case .tcp(let host, let port, _):
            let ready = await DevToolsPortProbe.waitUntilOpen(host: host, port: port, timeout: timeout) {
                self.remoteRunning[id] != nil
            }
            if !ready {
                await stop(id: id, grace: 2.0)
                throw DevToolsError.launchFailed(
                    L10n.f("{0} 在 {1} 秒内没有就绪（端口 {2}），请查看日志：{3}", label, Int(timeout), port, launch.logFile.path)
                )
            }
            return pid
        }
    }

    private func handleRemoteExit(id: UUID, code: Int32) {
        guard remoteRunning.removeValue(forKey: id) != nil else { return }
        remoteMonitors.removeValue(forKey: id)?.cancel()
        let wasStopping = stopping.contains(id)
        lastExit[id] = ExitRecord(code: code, date: Date(), unexpected: !wasStopping)
        if !wasStopping {
            onUnexpectedExit?(id, code)
        }
    }

    /// 优雅停止：SIGTERM，等 `grace` 秒，还在就 SIGKILL。
    public func stop(id: UUID, grace: TimeInterval = 5.0) async {
        if remoteRunning[id] != nil {
            stopping.insert(id)
            await privilegedStop?(id, grace)
            remoteMonitors.removeValue(forKey: id)?.cancel()
            if remoteRunning.removeValue(forKey: id) != nil {
                lastExit[id] = ExitRecord(code: 0, date: Date(), unexpected: false)
            }
            stopping.remove(id)
            return
        }
        guard let entry = running[id] else { return }
        stopping.insert(id)
        let process = entry.process
        if process.isRunning {
            process.terminate()
            let deadline = Date().addingTimeInterval(grace)
            while process.isRunning && Date() < deadline {
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                var waited = 0.0
                while process.isRunning && waited < 2.0 {
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    waited += 0.05
                }
            }
        }
        try? entry.logHandle.close()
        if let current = running[id], current.process === process {
            running.removeValue(forKey: id)
            let code = process.isRunning ? -9 : process.terminationStatus
            lastExit[id] = ExitRecord(code: code, date: Date(), unexpected: false)
        }
        stopping.remove(id)
    }

    public func stopAll(grace: TimeInterval = 5.0) async {
        let ids = Array(Set(running.keys).union(remoteRunning.keys))
        for id in ids {
            await stop(id: id, grace: grace)
        }
    }

    private func handleExit(id: UUID, code: Int32) {
        guard let entry = running[id] else { return }
        let wasStopping = stopping.contains(id)
        try? entry.logHandle.close()
        running.removeValue(forKey: id)
        lastExit[id] = ExitRecord(code: code, date: Date(), unexpected: !wasStopping)
        if !wasStopping {
            onUnexpectedExit?(id, code)
        }
    }

    public func logFile(for id: UUID) -> URL? {
        if let remote = remoteRunning[id] { return remote.logFile }
        return running[id]?.logFile
    }
}
