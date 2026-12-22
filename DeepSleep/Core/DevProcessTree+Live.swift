//
//  DevProcessTree+Live.swift
//  Deep Sleep
//
//  DevProcessTree 的实时数据来源。
//
//  普通权限的进程读不到其他用户（比如 root）的 `proc_pidinfo`，返回 0/EPERM，
//  于是 root 启动的 nginx master 在 `ProcessInventory.snapshot()` 里完全消失，
//  只剩下一批 worker，每个 worker 的 parentPID 都指向看不见的 master。
//  这里根据 worker 的 parentPID 补一个占位节点（名字与可执行路径沿用子进程），
//  让上层能看到「master + 全部 worker」这一整组进程，并把它交给特权助手处理。
//

import Foundation

extension DevProcessTree {

    /// 当前进程快照，包含读不到详情但是某个已知进程父节点的占位项。
    static func liveNodes() -> [DevProcessNode] {
        let base = ProcessInventory.snapshot().map {
            DevProcessNode(pid: $0.pid, parentPID: $0.parentPID, uid: $0.uid,
                           name: $0.name, executablePath: $0.executablePath)
        }
        var known = Set(base.map(\.pid))
        var extra: [DevProcessNode] = []
        for node in base where node.parentPID > 1 && !known.contains(node.parentPID) {
            known.insert(node.parentPID)
            extra.append(DevProcessNode(pid: node.parentPID,
                                        parentPID: 1,
                                        uid: 0,
                                        name: node.name,
                                        executablePath: node.executablePath))
        }
        return base + extra
    }

    static func userName(for uid: UInt32) -> String {
        if uid == 0 { return "root" }
        if let pw = getpwuid(uid_t(uid)), let name = pw.pointee.pw_name {
            return String(cString: name)
        }
        return String(uid)
    }

    static func processSummary(pid: Int32, in nodes: [DevProcessNode]) -> String {
        if let node = nodes.first(where: { $0.pid == pid }) {
            return "\(node.name) (PID \(pid), \(userName(for: node.uid)))"
        }
        return "PID \(pid)"
    }

    /// 把端口占用者扩展成「要结束的一整组进程」（worker 反查出 master 与全部同族子进程）。
    /// 返回空数组表示占用者已经不在进程表里了。
    static func expandedOccupants(_ occupants: [DevPortOccupant], port: Int) -> [DevPortOccupant] {
        let nodes = liveNodes()
        let targets = killTargets(for: occupants.map(\.pid), in: nodes)
        guard !targets.isEmpty else { return [] }
        var result: [DevPortOccupant] = []
        var seen = Set<Int32>()
        for node in targets where seen.insert(node.pid).inserted {
            result.append(DevPortOccupant(pid: node.pid, name: node.name,
                                          user: userName(for: node.uid), port: port))
        }
        for occupant in occupants where seen.insert(occupant.pid).inserted {
            result.append(occupant)
        }
        return result
    }
}
