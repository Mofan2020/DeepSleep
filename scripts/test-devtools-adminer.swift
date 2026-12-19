//
//  test-devtools-adminer.swift
//  DeepSleep 回归测试
//
//  数据库管理（Adminer）：规格、安装状态识别、启动计划、登录页预填参数。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
    }
}

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

@main
struct DevToolsAdminerTests {
    static func main() {
        let release = DevAdminerSpec.release
        check("Adminer 版本号非空", !release.version.isEmpty)
        check("Adminer 校验和为 64 位十六进制", release.sha256.count == 64 && release.sha256.allSatisfy { $0.isHexDigit })
        check("Adminer 文件名带版本", release.fileName.contains(release.version) && release.fileName.hasSuffix(".php"))
        let part = DevAdminerSpec.part()
        checkEqual("Adminer 下载项是原始文件", .raw, part.archive)
        checkEqual("Adminer 下载项校验和一致", release.sha256, part.sha256 ?? "")
        check("Adminer 下载项有官方地址", part.urls.contains { $0.channel == .official && $0.url.hasPrefix("https://github.com/vrana/adminer/") })

        let root = URL(fileURLWithPath: "/tmp/ds_test_adminer_\(UUID().uuidString.prefix(6))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DevToolsPaths(root: root)
        let manager = DevAdminerManager(paths: paths)

        check("未安装时版本为 nil", manager.installedVersion() == nil)
        check("未安装时 isInstalled 为 false", !manager.isInstalled)
        check("未安装时生成启动计划会抛错", (try? manager.launchPlan(phpExecutable: URL(fileURLWithPath: "/usr/bin/php"), port: 18090)) == nil)

        // 伪造已安装状态
        try? FileManager.default.createDirectory(at: manager.directory, withIntermediateDirectories: true)
        try? "<?php echo 'Adminer';".write(to: manager.scriptURL, atomically: true, encoding: .utf8)
        try? "{\"version\":\"9.9.9\"}".write(to: manager.metaURL, atomically: true, encoding: .utf8)
        checkEqual("识别已安装版本", "9.9.9", manager.installedVersion())
        check("已安装后 isInstalled 为 true", manager.isInstalled)

        let php = URL(fileURLWithPath: "/opt/php/bin/php")
        if let plan = try? manager.launchPlan(phpExecutable: php, port: 18090) {
            checkEqual("启动计划用指定 PHP", php, plan.executable)
            checkEqual("启动计划参数带内置服务器与端口", ["-S", "127.0.0.1:18090", "-t", manager.directory.path], plan.arguments)
            checkEqual("启动计划工作目录是 Adminer 目录", manager.directory, plan.workingDirectory)
            if case .tcp(let host, let port, _) = plan.readiness {
                check("启动计划就绪探测 127.0.0.1:18090", host == "127.0.0.1" && port == 18090)
            } else {
                check("启动计划就绪探测是 TCP", false)
            }
        } else {
            check("已安装后生成启动计划成功", false)
        }

        checkEqual("首页地址", "http://127.0.0.1:8090/", manager.loginURL(port: 8090).absoluteString)
        checkEqual("MySQL 登录预填 server 参数",
                   "http://127.0.0.1:8090/?server=127.0.0.1:3306",
                   manager.loginURL(port: 8090, driver: "mysql", host: "127.0.0.1", port: 3306).absoluteString)
        checkEqual("PostgreSQL 登录预填 pgsql 参数",
                   "http://127.0.0.1:8090/?pgsql=127.0.0.1:5432",
                   manager.loginURL(port: 8090, driver: "pgsql", host: "127.0.0.1", port: 5432).absoluteString)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
