//
//  DevPortTerminationLive.swift
//  Deep Sleep
//
//  DevPortTerminationDriver 的真实实现。
//  普通退出阶段：本进程发 SIGTERM；强制退出阶段：优先走特权助手的
//  killProcesses（root 的 SIGKILL，相当于 sudo kill -9），助手不可用时
//  退回本进程 SIGKILL（只能结束自己的进程；权限不足会如实报告）。
//

import Foundation
import Darwin

extension DevPortTerminationDriver {

    static var live: DevPortTerminationDriver {
        DevPortTerminationDriver(
            sendNormalExit: { pid in
                let result = Darwin.kill(pid_t(pid), SIGTERM)
                if result == 0 { return true }
                return errno == ESRCH
            },
            isAlive: { pid in
                DevPortTerminationLive.processIsAlive(pid)
            },
            forceKill: { pids in
                await DevPortTerminationLive.forceKill(pids)
            },
            sleep: { seconds in
                guard seconds > 0 else { return }
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            },
            now: { Date() }
        )
    }
}

enum DevPortTerminationLive {

    /// 进程是否还活着。只靠 `kill(pid, 0)` 不够：已被 SIGKILL 但父进程
    /// 还没 wait 的僵尸进程仍然返回 0，会把「已退出」误判成失败。
    /// 返回 0 时再走 `sysctl(KERN_PROC_PID)` 读 `kinfo_proc`，状态为
    /// `SZOMB` 视为已退出。`proc_pidinfo` 对僵尸进程直接返回 0，不能用。
    static func processIsAlive(_ pid: Int32) -> Bool {
        let result = Darwin.kill(pid_t(pid), 0)
        let killErrno = errno
        if result != 0 && killErrno != EPERM {
            return false
        }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let rc = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        if rc == 0, size == MemoryLayout<kinfo_proc>.size {
            return info.kp_proc.p_stat != SZOMB
        }
        return result == 0 || killErrno == EPERM
    }

    /// 优先让特权助手发 SIGKILL（root 权限）；助手不可用或版本太旧时
    /// 退回本进程 SIGKILL。两条路径都走 PID，不拼 shell 命令。
    ///
    /// 传入的 PID 可能只是快照时刻的进程：在 5 秒正常退出等待期间，nginx 这类
    /// master 会给退出的 worker 重新拉起下一批 worker（新 PID 不在原目标里）。
    /// 真正发信号前按进程树重新展开一次：对每个目标做 `killTargets`（worker 反查
    /// master）并带上当前全部后代，整棵树交给助手一次清干净。
    static func forceKill(_ pids: [Int32]) async -> DevPortForceKillReport {
        guard !pids.isEmpty else { return DevPortForceKillReport() }

        let expanded = expandedTargets(for: pids)
        let effectivePIDs = expanded.isEmpty ? pids : expanded

        do {
            let report = try await ProcessStatsProvider.shared.kill(effectivePIDs.map { pid_t($0) })
            var result = DevPortForceKillReport()
            result.killed = report.killed.map { Int32($0.pid) }
            for item in report.refused {
                result.refused[Int32(item.pid)] = item.reason
            }
            for item in report.failed {
                result.failed[Int32(item.pid)] = item.reason
            }
            return result
        } catch {
            return localKill(effectivePIDs)
        }
    }

    /// 按当前进程表把目标进程展开成整棵同族进程树，并排除受保护进程。
    static func expandedTargets(for pids: [Int32]) -> [Int32] {
        let nodes = DevProcessTree.liveNodes()
        let byPID = Dictionary(nodes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var expanded = Set(pids)
        for pid in pids {
            for node in DevProcessTree.killTargets(for: [pid], in: nodes) {
                expanded.insert(node.pid)
            }
            expanded.formUnion(DevProcessTree.descendants(of: [pid], in: nodes))
        }
        return expanded.filter { pid in
            guard let node = byPID[pid] else { return true }
            return !DevProcessTree.isProtected(node)
        }.sorted()
    }

    /// 本进程权限下的 SIGKILL 兜底。只有同用户的进程能成功。
    static func localKill(_ pids: [Int32]) -> DevPortForceKillReport {
        var result = DevPortForceKillReport()
        for pid in pids {
            if Darwin.kill(pid_t(pid), SIGKILL) == 0 || errno == ESRCH {
                result.killed.append(pid)
            } else if errno == EPERM {
                result.refused[pid] = L10n.t("需要特权助手才能强制退出该进程")
            } else {
                result.failed[pid] = String(cString: strerror(errno))
            }
        }
        return result
    }
}
