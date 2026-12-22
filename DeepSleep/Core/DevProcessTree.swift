//
//  DevProcessTree.swift
//  Deep Sleep
//
//  从进程快照里找出「要结束的那一组进程」。
//
//  为什么需要它：nginx 这类服务是 1 个 master 派 N 个 worker。监听端口的
//  套接字是 worker 持有的，lsof 只列得出 worker 的 PID；如果只杀 worker，
//  master 还在，会立刻再拉起一批新的 worker —— 端口看起来「杀完又被占」。
//  master 可能由特权助手以 root 启动，普通用户连 SIGTERM 都发不过去，
//  必须把它一起找出来，交给特权助手强杀。
//
//  另一个场景：root 启动过服务留下的 runtime/nginx/.../nginx.pid 属于 root，
//  普通用户启动 nginx 时写不动它（Permission denied）。清理它之前必须确认
//  对应的 master 已经停掉，否则新 master 起来后又会撞上端口占用。
//

import Foundation

/// 进程快照里的一个节点（对应 sysctl / proc_pidinfo 的字段，纯数据便于测试）。
public struct DevProcessNode: Equatable, Sendable {
    public var pid: Int32
    public var parentPID: Int32
    public var uid: UInt32
    public var name: String
    public var executablePath: String

    public init(pid: Int32, parentPID: Int32, uid: UInt32, name: String, executablePath: String) {
        self.pid = pid
        self.parentPID = parentPID
        self.uid = uid
        self.name = name
        self.executablePath = executablePath
    }
}

public enum DevProcessTree {

    /// 不允许进入结束目标的进程名（取 p_comm 小写）。与 ProcessGuard 的核心名单对齐，
    /// 这里只做最后一道兜底，真正的拒绝理由由 ProcessGuard 在助手侧给出。
    static let protectedNames: Set<String> = [
        "launchd", "kernel_task", "windowserver", "loginwindow", "dock", "finder",
        "systemuiserver", "powerd", "securityd", "tccd", "deep sleep",
        "deepsleep-helper", "deepsleep"
    ]

    public static func isProtected(_ node: DevProcessNode) -> Bool {
        node.pid <= 1 || protectedNames.contains(node.name.lowercased())
    }

    /// 同一组服务进程的判定：短名相同，或可执行文件路径完全一致。
    static func sameFamily(_ lhs: DevProcessNode, _ rhs: DevProcessNode) -> Bool {
        if !lhs.executablePath.isEmpty, lhs.executablePath == rhs.executablePath { return true }
        return !lhs.name.isEmpty && lhs.name.caseInsensitiveCompare(rhs.name) == .orderedSame
    }

    /// 给定端口占用者，找出真正的结束目标：
    /// 1. 沿 parentPID 往上找同族的父进程（worker → master），直到不同族、launchd 或受保护进程；
    /// 2. 从每个根往下收集同族的全部后代（master 的全部 worker），子进程排在父进程前面。
    /// 受保护进程及其子树不会进入结果。
    public static func killTargets(for occupantPIDs: [Int32],
                                   in processes: [DevProcessNode]) -> [DevProcessNode] {
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var children: [Int32: [DevProcessNode]] = [:]
        for node in processes where node.parentPID > 0 {
            children[node.parentPID, default: []].append(node)
        }

        var roots: [DevProcessNode] = []
        var seenRoots = Set<Int32>()
        for pid in occupantPIDs {
            guard var current = byPID[pid] else { continue }
            var visited = Set<Int32>([current.pid])
            var root = current
            while true {
                guard current.parentPID > 1,
                      let parent = byPID[current.parentPID],
                      !visited.contains(parent.pid),
                      !isProtected(parent),
                      sameFamily(parent, current) else { break }
                root = parent
                visited.insert(parent.pid)
                current = parent
            }
            if !isProtected(root), seenRoots.insert(root.pid).inserted {
                roots.append(root)
            }
        }

        var out: [DevProcessNode] = []
        var emitted = Set<Int32>()
        func emit(_ node: DevProcessNode, depth: Int) {
            guard !emitted.contains(node.pid), !isProtected(node) else { return }
            for child in (children[node.pid] ?? []).sorted(by: { $0.pid < $1.pid })
            where sameFamily(child, node) {
                emit(child, depth: depth + 1)
            }
            emitted.insert(node.pid)
            out.append(node)
        }
        for root in roots.sorted(by: { $0.pid < $1.pid }) {
            emit(root, depth: 0)
        }
        return out
    }

    /// 给定根进程，返回它们自己与全部后代（不限定进程名），用于管理归属判定与整棵树结束。
    public static func descendants(of rootPIDs: Set<Int32>,
                                   in processes: [DevProcessNode]) -> Set<Int32> {
        var children: [Int32: [Int32]] = [:]
        for node in processes where node.parentPID > 0 {
            children[node.parentPID, default: []].append(node.pid)
        }
        var result = Set(rootPIDs)
        var stack = Array(rootPIDs)
        while let pid = stack.popLast() {
            for child in children[pid] ?? [] where result.insert(child).inserted {
                stack.append(child)
            }
        }
        return result
    }

    /// 找出孤儿根：自己不在被管理集合里，父进程也不在候选集合里（父进程是 launchd 或别家进程）。
    public static func roots(of candidates: [DevProcessNode]) -> [DevProcessNode] {
        let candidatePIDs = Set(candidates.map(\.pid))
        return candidates.filter { node in
            node.parentPID <= 1 || !candidatePIDs.contains(node.parentPID)
        }.sorted(by: { $0.pid < $1.pid })
    }
}
