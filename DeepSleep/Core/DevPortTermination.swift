//
//  DevPortTermination.swift
//  Deep Sleep
//
//  端口被占用时的退出流程：先请求普通退出（SIGTERM），最多等 5 秒；
//  仍在运行的进程再用特权助手发 SIGKILL（相当于 sudo kill -9）。
//
//  这一层只做「流程 + 结果裁定」，不直接调用 kill / 助手 / 计时器：
//  发信号、存活判断、强制退出与等待都是 `DevPortTerminationDriver` 注入的，
//  所以 5 秒边界、部分进程先退出、强制退出被拒绝等情形可以用假驱动单测。
//

import Foundation

// MARK: - 冲突描述

/// 占用某个本地端口的一个进程。
public struct DevPortOccupant: Codable, Hashable, Identifiable, Sendable {
    public let pid: Int32
    public let name: String
    public let user: String
    public let port: Int

    public var id: String { "\(port):\(pid)" }

    /// 界面与错误文案共用的描述。与修复前「命令 (PID, 用户)」的格式一致。
    public var summary: String {
        "\(name) (PID \(pid), \(user))"
    }

    public init(pid: Int32, name: String, user: String, port: Int) {
        self.pid = pid
        self.name = name
        self.user = user
        self.port = port
    }
}

/// 某个端口上的全部占用进程。
public struct DevPortConflict: Codable, Hashable, Identifiable, Sendable {
    public let port: Int
    public let occupants: [DevPortOccupant]

    public var id: String {
        "\(port):" + occupants.map(\.pid).sorted().map(String.init).joined(separator: ",")
    }

    /// 去重后的进程号（同一进程可能监听 IPv4 / IPv6 两个套接字）。
    public var pids: [Int32] {
        var seen = Set<Int32>()
        return occupants.map(\.pid).filter { seen.insert($0).inserted }
    }

    /// 错误文本里的占用者摘要：「nginx (PID 123, mofan) 等 8 个进程」。
    public var details: String {
        guard let first = occupants.first else { return "" }
        if occupants.count == 1 { return first.summary }
        return L10n.f("{0} 等 {1} 个进程", first.summary, occupants.count)
    }

    public init(port: Int, occupants: [DevPortOccupant]) {
        self.port = port
        var seen = Set<Int32>()
        self.occupants = occupants.filter { seen.insert($0.pid).inserted }
    }
}

// MARK: - 注入驱动

/// 强制退出（SIGKILL）阶段的结果。`killed` 里的进程由调用方保证已经/正在结束；
/// 失败与拒绝的进程带原因，不能算成功。
public struct DevPortForceKillReport: Equatable, Sendable {
    public var killed: [Int32]
    public var refused: [Int32: String]
    public var failed: [Int32: String]

    public init(killed: [Int32] = [],
                refused: [Int32: String] = [:],
                failed: [Int32: String] = [:]) {
        self.killed = killed
        self.refused = refused
        self.failed = failed
    }
}

/// 退出流程的所有外部动作。测试传假实现，应用传 `DevPortTerminationDriver.live`。
public struct DevPortTerminationDriver {
    /// 普通退出阶段发送 SIGTERM（或等价请求）。返回是否成功发出。
    public var sendNormalExit: (Int32) -> Bool
    /// 进程是否还活着（`kill(pid, 0)` 语义）。
    public var isAlive: (Int32) -> Bool
    /// 强制退出阶段：SIGKILL，真实实现优先走特权助手。
    public var forceKill: ([Int32]) async -> DevPortForceKillReport
    /// 等待一段实际时间。
    public var sleep: (TimeInterval) async -> Void
    /// 当前时间，用于精确计算 5 秒边界。
    public var now: () -> Date

    public init(sendNormalExit: @escaping (Int32) -> Bool,
                isAlive: @escaping (Int32) -> Bool,
                forceKill: @escaping ([Int32]) async -> DevPortForceKillReport,
                sleep: @escaping (TimeInterval) async -> Void,
                now: @escaping () -> Date) {
        self.sendNormalExit = sendNormalExit
        self.isAlive = isAlive
        self.forceKill = forceKill
        self.sleep = sleep
        self.now = now
    }
}

// MARK: - 进度与结果

public struct DevPortTerminationProgress: Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case normalExit
        case forceKill
        case finished
        case failed
    }

    public let phase: Phase
    /// 正常退出阶段从 0 走到 1（按已等待秒数 / 5 秒）；强制阶段保持 1。
    public let progress: Double
    /// 正常退出阶段剩余秒数；进入强制阶段后为 0。
    public let normalRemaining: TimeInterval
    /// 当前仍存活的进程号。
    public let alivePIDs: [Int32]

    public init(phase: Phase,
                progress: Double,
                normalRemaining: TimeInterval,
                alivePIDs: [Int32]) {
        self.phase = phase
        self.progress = progress
        self.normalRemaining = normalRemaining
        self.alivePIDs = alivePIDs
    }
}

public struct DevPortTerminationOutcome: Equatable, Sendable {
    /// 普通退出阶段结束的进程号。
    public let normalExited: [Int32]
    /// 强制退出阶段结束的进程号。
    public let forcedKilled: [Int32]
    /// 未能结束的进程号 -> 原因（受保护 / 权限不足 / SIGKILL 后仍在运行）。
    public let failed: [Int32: String]

    public var succeeded: Bool { failed.isEmpty }

    public init(normalExited: [Int32], forcedKilled: [Int32], failed: [Int32: String]) {
        self.normalExited = normalExited
        self.forcedKilled = forcedKilled
        self.failed = failed
    }
}

// MARK: - 退出流程

@MainActor
public final class DevPortTerminationRunner {

    /// 普通退出阶段固定 5 秒（用户要求）。
    nonisolated public static let normalGraceSeconds: TimeInterval = 5
    nonisolated public static let defaultPollInterval: TimeInterval = 0.1
    /// 强制退出发送 SIGKILL 后等待进程真正消失的最长时间。
    nonisolated public static let defaultForceWaitSeconds: TimeInterval = 1.5

    private let driver: DevPortTerminationDriver
    public let graceSeconds: TimeInterval
    private let pollInterval: TimeInterval
    private let forceWaitSeconds: TimeInterval

    public init(driver: DevPortTerminationDriver,
                graceSeconds: TimeInterval = DevPortTerminationRunner.normalGraceSeconds,
                pollInterval: TimeInterval = DevPortTerminationRunner.defaultPollInterval,
                forceWaitSeconds: TimeInterval = DevPortTerminationRunner.defaultForceWaitSeconds) {
        self.driver = driver
        self.graceSeconds = graceSeconds
        self.pollInterval = pollInterval
        self.forceWaitSeconds = forceWaitSeconds
    }

    public func run(_ conflict: DevPortConflict,
                    onProgress: @escaping (DevPortTerminationProgress) -> Void) async -> DevPortTerminationOutcome {
        let allPIDs = conflict.pids
        guard !allPIDs.isEmpty else {
            onProgress(DevPortTerminationProgress(phase: .finished, progress: 1,
                                                  normalRemaining: 0, alivePIDs: []))
            return DevPortTerminationOutcome(normalExited: [], forcedKilled: [], failed: [:])
        }

        let started = driver.now()
        var alive = Set(allPIDs.filter { driver.isAlive($0) })
        onProgress(DevPortTerminationProgress(phase: .normalExit, progress: 0,
                                              normalRemaining: graceSeconds,
                                              alivePIDs: alive.sorted()))

        // 普通退出阶段：给仍然存活的进程发 SIGTERM。
        for pid in alive.sorted() {
            _ = driver.sendNormalExit(pid)
        }

        while true {
            alive = Set(alive.filter { driver.isAlive($0) })
            if alive.isEmpty {
                let outcome = DevPortTerminationOutcome(normalExited: allPIDs,
                                                        forcedKilled: [], failed: [:])
                onProgress(DevPortTerminationProgress(phase: .finished, progress: 1,
                                                      normalRemaining: 0, alivePIDs: []))
                return outcome
            }

            let now = driver.now()
            let elapsed = max(0, now.timeIntervalSince(started))
            let fraction = graceSeconds > 0 ? min(1, elapsed / graceSeconds) : 1
            if elapsed >= graceSeconds {
                onProgress(DevPortTerminationProgress(phase: .normalExit, progress: 1,
                                                      normalRemaining: 0,
                                                      alivePIDs: alive.sorted()))
                break
            }

            onProgress(DevPortTerminationProgress(
                phase: .normalExit,
                progress: fraction,
                normalRemaining: max(0, graceSeconds - elapsed),
                alivePIDs: alive.sorted()
            ))
            await driver.sleep(pollInterval)
        }

        // 5 秒到了：还没退出的进程进入强制退出阶段。
        let targets = alive.sorted()
        let normalExited = allPIDs.filter { !alive.contains($0) }
        onProgress(DevPortTerminationProgress(phase: .forceKill, progress: 1,
                                              normalRemaining: 0, alivePIDs: targets))

        let report = await driver.forceKill(targets)
        let pending = targets.filter { report.refused[$0] == nil && report.failed[$0] == nil }
        var survivors = Set(pending.filter { driver.isAlive($0) })
        if !survivors.isEmpty, forceWaitSeconds > 0 {
            let deadline = driver.now().addingTimeInterval(forceWaitSeconds)
            while !survivors.isEmpty, driver.now() < deadline {
                await driver.sleep(pollInterval)
                survivors = Set(survivors.filter { driver.isAlive($0) })
            }
        }

        var failed: [Int32: String] = [:]
        for pid in targets {
            if let reason = report.refused[pid] {
                failed[pid] = reason
            } else if let reason = report.failed[pid] {
                failed[pid] = reason
            } else if survivors.contains(pid) {
                failed[pid] = L10n.t("发送 SIGKILL 后进程仍在运行")
            }
        }
        let forcedKilled = targets.filter { failed[$0] == nil }
        let outcome = DevPortTerminationOutcome(normalExited: normalExited,
                                                forcedKilled: forcedKilled,
                                                failed: failed)
        onProgress(DevPortTerminationProgress(
            phase: outcome.succeeded ? .finished : .failed,
            progress: 1,
            normalRemaining: 0,
            alivePIDs: failed.keys.sorted()
        ))
        return outcome
    }
}
