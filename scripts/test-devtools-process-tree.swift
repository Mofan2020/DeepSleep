//
//  test-devtools-process-tree.swift
//  Deep Sleep 回归测试
//
//  端口占用进程树（DevProcessTree.swift）：
//  lsof 只列出持有监听套接字的 worker 时，要把同族 master 也找出来；
//  子进程排在父进程前面；别的进程树不误伤；受保护进程不进入目标；
//  root master + 普通用户 worker 的权限不同也能识别为同族。
//
//  运行：
//  swiftc -parse-as-library Shared/L10n.swift \
//         DeepSleep/Core/DevProcessTree.swift \
//         scripts/test-devtools-process-tree.swift -o /tmp/t_tree && /tmp/t_tree
//

import Foundation

@main
struct DevProcessTreeTests {
    static func main() {
        var failures = 0
        var checks = 0
        func expect(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition {
                print("FAIL: \(message)")
                failures += 1
            }
        }

        let nginxPath = "/Users/mofan/Library/Application Support/DeepSleep/DevTools/packages/nginx/1.30.9/sbin/nginx"
        var nodes: [DevProcessNode] = [
            DevProcessNode(pid: 79652, parentPID: 1, uid: 0, name: "nginx", executablePath: nginxPath),
        ]
        for pid in Int32(96102)...Int32(96109) {
            nodes.append(DevProcessNode(pid: pid, parentPID: 79652, uid: 501, name: "nginx", executablePath: nginxPath))
        }
        // 另一个用户的 nginx（例如系统装的），不应被卷进 nginx DevTools 的树
        nodes.append(DevProcessNode(pid: 555, parentPID: 1, uid: 0, name: "nginx", executablePath: "/opt/homebrew/bin/nginx"))
        nodes.append(DevProcessNode(pid: 556, parentPID: 555, uid: 501, name: "nginx", executablePath: "/opt/homebrew/bin/nginx"))

        let targets = DevProcessTree.killTargets(for: [96102, 96103], in: nodes)
        let targetPIDs = Set(targets.map(\.pid))
        expect(targetPIDs == Set([79652] + Array(Int32(96102)...Int32(96109))),
               "应把 root master 与全部 worker 纳入目标，实际：\(targetPIDs.sorted())")
        expect(!targetPIDs.contains(555) && !targetPIDs.contains(556), "不应代入另一个 nginx 进程树")
        if let masterIndex = targets.firstIndex(where: { $0.pid == 79652 }),
           let workerIndex = targets.firstIndex(where: { $0.pid == 96109 }) {
            expect(workerIndex < masterIndex, "子进程应排在 master 前面")
        } else {
            expect(false, "目标里应同时有 master 与 worker")
        }

        // 孤儿 worker（master 已经被杀，父进程变成 launchd）：只拿到自己
        let orphanNodes: [DevProcessNode] = [
            DevProcessNode(pid: 100, parentPID: 1, uid: 501, name: "nginx", executablePath: nginxPath),
            DevProcessNode(pid: 101, parentPID: 1, uid: 501, name: "nginx", executablePath: nginxPath),
        ]
        let orphanTargets = DevProcessTree.killTargets(for: [100], in: orphanNodes)
        expect(Set(orphanTargets.map(\.pid)) == [100], "单点孤儿 worker 只结束自己的树")

        // 受保护进程：即使名字相同、被当作占用者也不进入目标
        let protectedNodes: [DevProcessNode] = [
            DevProcessNode(pid: 1, parentPID: 0, uid: 0, name: "launchd", executablePath: "/sbin/launchd"),
            DevProcessNode(pid: 200, parentPID: 1, uid: 0, name: "Deep Sleep", executablePath: "/Applications/Deep Sleep.app/Contents/MacOS/Deep Sleep"),
        ]
        expect(DevProcessTree.killTargets(for: [1], in: protectedNodes).isEmpty, "launchd 不应被结束")
        expect(DevProcessTree.killTargets(for: [200], in: protectedNodes).isEmpty, "Deep Sleep 自己不应被结束")

        // descendants：不限定名字，带出整棵树
        let mixed: [DevProcessNode] = [
            DevProcessNode(pid: 10, parentPID: 1, uid: 501, name: "postgres", executablePath: "/x/postgres"),
            DevProcessNode(pid: 11, parentPID: 10, uid: 501, name: "postgres", executablePath: "/x/postgres"),
            DevProcessNode(pid: 12, parentPID: 11, uid: 501, name: "io worker", executablePath: "/x/postgres"),
            DevProcessNode(pid: 13, parentPID: 1, uid: 501, name: "other", executablePath: "/y/other"),
        ]
        let descendants = DevProcessTree.descendants(of: [10], in: mixed)
        expect(descendants == Set([10, 11, 12]), "应带出全部后代且不包含别的树，实际：\(descendants.sorted())")

        // roots：父进程不在候选集合里的才是根
        let candidates = [mixed[1], mixed[2], mixed[3]]
        let roots = DevProcessTree.roots(of: candidates)
        expect(Set(roots.map(\.pid)) == Set([11, 13]), "没有父进程的候选才作为根，实际：\(roots.map(\.pid).sorted())")
        expect(!roots.contains { $0.pid == 12 }, "有父进程挂在候选里的不是根")

        print("OK: test-devtools-process-tree \(checks - failures)/\(checks) passed")
        exit(failures == 0 ? 0 : 1)
    }
}
