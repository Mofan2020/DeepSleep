//
//  test-devtools-diagnostics.swift
//  Deep Sleep 回归测试
//
//  开发者工具自动诊断与修复计划（DevToolsDiagnostics.swift）：
//  健康快照无问题、权限类问题分组修复、nginx 启动后立即退出的原因归类、
//  端口冲突先结束占用再启动、运行中但未监听要重启、hosts 同步与特权助手缺失、
//  手动问题不给自动修复按钮、修复清单覆盖每个问题引用的动作且顺序正确。
//
//  运行：
//  swiftc -parse-as-library Shared/L10n.swift \
//         DeepSleep/Core/DevToolsDiagnostics.swift \
//         scripts/test-devtools-diagnostics.swift -o /tmp/t_diag && /tmp/t_diag
//

import Foundation

@main
struct DevToolsDiagnosticsTests {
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

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nginxID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let phpID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let siteID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

        // 1. 健康快照：没有问题，也没有修复动作。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.checkedCount = 12
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            expect(report.issues.isEmpty, "健康快照不应产出问题")
            expect(report.repairs.isEmpty, "健康快照不应产出修复动作")
            expect(report.checkedCount == 12, "checkedCount 应原样传递")
            expect(report.summary.contains("没有发现问题"), "健康摘要应包含没有发现问题，实际：\(report.summary)")
        }

        // 2. 权限类问题：目录、PostgreSQL、可执行权限、软链接、zsh 区块。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.directories = [
                DevDiagnosticDirectoryProblem(path: "/tmp/ds/root", missing: true),
                DevDiagnosticDirectoryProblem(path: "/tmp/ds/logs", missing: false),
            ]
            snap.postgresPermissions = [
                DevDiagnosticNamedPath(name: "PostgreSQL 17", path: "/tmp/ds/pgdata", detail: "当前权限 755"),
            ]
            snap.nonExecutableBinaries = [
                DevDiagnosticNamedPath(name: "Nginx 1.27", path: "/tmp/ds/nginx", detail: "缺少执行权限"),
            ]
            snap.missingBinaries = [
                DevDiagnosticNamedPath(name: "Redis 7", path: "/tmp/ds/redis-server", detail: "找不到可执行文件"),
            ]
            snap.shimProblems = ["缺少命令软链接：/tmp/ds/bin/nginx → /tmp/ds/nginx"]
            snap.zshBlockProblem = DevDiagnosticNamedPath(name: ".zshrc", path: "/Users/test/.zshrc", detail: "托管区块缺失")
            snap.checkedCount = 21

            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids.contains("repair-directories"), "应列出目录修复")
            expect(ids.contains("fix-postgres-permissions"), "应列出 PostgreSQL 权限修复")
            expect(ids.contains("fix-binary-permissions"), "应列出可执行权限修复")
            expect(ids.contains("refresh-shims"), "应列出软链接重建")
            expect(ids.contains("repair-zsh-block"), "应列出 zsh 区块修复")

            let dirAction = report.repairs.first { $0.id == "repair-directories" }
            expect(dirAction?.detail.contains("/tmp/ds/root") == true, "目录修复详情应列出具体路径")
            expect(dirAction?.detail.contains("/tmp/ds/logs") == true, "目录修复详情应列出权限不对的目录")
            if case .createDirectories(let paths) = dirAction?.kind {
                expect(paths == ["/tmp/ds/root", "/tmp/ds/logs"], "目录修复目标应完整传递")
            } else {
                expect(false, "目录修复 kind 应携带路径")
            }
            let pgAction = report.repairs.first { $0.id == "fix-postgres-permissions" }
            if case .fixPostgresPermissions(let paths) = pgAction?.kind {
                expect(paths == ["/tmp/ds/pgdata"], "PostgreSQL 修复目标应为数据目录")
            } else {
                expect(false, "PostgreSQL 修复 kind 应携带路径")
            }
            let missingIssue = report.issues.first { $0.id == "permissions.missing-binaries" }
            expect(missingIssue != nil, "缺少主程序应单独报出")
            expect(missingIssue?.repairIDs.isEmpty == true, "缺少主程序无法自动修复，不应给修复按钮")
            expect(missingIssue?.severity == .critical, "缺少主程序应为严重问题")

            // 引用的修复 id 都必须在 repairs 里；每条修复都有非空说明。
            let repairIDs = Set(report.repairs.map(\.id))
            for issue in report.issues {
                for rid in issue.repairIDs {
                    expect(repairIDs.contains(rid), "问题 \(issue.id) 引用了不存在的修复 \(rid)")
                }
            }
            for repair in report.repairs {
                expect(!repair.title.isEmpty && !repair.detail.isEmpty, "修复 \(repair.id) 应有标题与详情")
            }
        }

        // 3. nginx 启动后立即退出：日志 Address already in use + 端口冲突。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            snap.serviceCrashes = [
                DevDiagnosticServiceCrash(
                    serviceID: nginxID,
                    serviceName: "Nginx 1.27",
                    errorText: "Nginx 1.27 启动后立即退出（退出码 1）",
                    logTail: "nginx: [emerg] bind() to 0.0.0.0:80 failed (48: Address already in use)"),
            ]
            snap.portConflicts = [
                DevDiagnosticPortConflict(serviceID: nginxID, serviceName: "Nginx 1.27", port: 80,
                                          occupants: ["other-http (PID 4242, mofan)"]),
            ]
            snap.checkedCount = 9

            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            keep: do {
                expect(ids.contains("terminate-port-occupants"), "端口冲突应列入结束占用进程")
                expect(ids.contains("start-services"), "修复后应列出自启动受影响服务")
                expect(!ids.contains("regenerate-service-configs"), "纯端口原因不应要求重建配置")
                let terminateIndex = ids.firstIndex(of: "terminate-port-occupants")!
                let startIndex = ids.firstIndex(of: "start-services")!
                expect(terminateIndex < startIndex, "先结束占用，再启动服务")
            }
            let portAction = report.repairs.first { $0.id == "terminate-port-occupants" }
            expect(portAction?.detail.contains("80") == true, "结束进程详情应写出端口")
            expect(portAction?.detail.contains("PID 4242") == true, "结束进程详情应写出占用者 PID")
            if case .terminatePortOccupants(let ports) = portAction?.kind {
                expect(ports == [80], "结束进程 kind 应携带端口 80")
            } else {
                expect(false, "结束进程 kind 应携带端口")
            }
            let startAction = report.repairs.first { $0.id == "start-services" }
            if case .startServices(let serviceIDs) = startAction?.kind {
                expect(serviceIDs == [nginxID], "启动服务 kind 应携带 nginx 安装 id")
            } else {
                expect(false, "启动服务 kind 应携带服务 id")
            }
            let crashIssue = report.issues.first { $0.id.hasPrefix("service.crash.") }
            expect(crashIssue?.severity == .critical, "启动后立即退出应为严重问题")
            expect(crashIssue?.title.contains("启动后立即退出") == true, "标题应说明启动后立即退出")
            expect(crashIssue?.detail.contains("Address already in use") == true, "详情应带出日志末尾")
            let portIssue = report.issues.first { $0.id == "service.port.80" }
            expect(portIssue != nil, "应单独列出被占用端口")
            expect(portIssue?.detail.contains("PID 4242") == true, "端口问题详情应列出占用者")
        }

        // 4. nginx 启动后立即退出：配置语法错误。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            snap.serviceCrashes = [
                DevDiagnosticServiceCrash(
                    serviceID: nginxID,
                    serviceName: "Nginx 1.27",
                    errorText: "Nginx 1.27 启动后立即退出（退出码 1）",
                    logTail: "nginx: [emerg] unknown directive \"sever_name\" in /tmp/nginx.conf:12"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids.contains("regenerate-service-configs"), "配置语法错误应重建配置文件")
            expect(ids.contains("start-services"), "重建配置后应重新启动服务")
            expect(!ids.contains("terminate-port-occupants"), "与端口无关不应结束进程")
            let regenerate = report.repairs.first { $0.id == "regenerate-service-configs" }
            if case .regenerateServiceConfigs(let serviceIDs) = regenerate?.kind {
                expect(serviceIDs == [nginxID], "配置文件重建应指向 nginx")
            } else {
                expect(false, "重建配置 kind 应携带服务 id")
            }
            let crash = report.issues.first { $0.id.hasPrefix("service.crash.") }
            expect(crash?.detail.contains("unknown directive") == true, "详情应包含日志里的具体错误")
        }

        // 5. nginx 启动后立即退出：权限不足 + 目录问题。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            snap.directories = [DevDiagnosticDirectoryProblem(path: "/tmp/ds/logs", missing: false)]
            snap.serviceCrashes = [
                DevDiagnosticServiceCrash(
                    serviceID: nginxID,
                    serviceName: "Nginx 1.27",
                    errorText: "Nginx 1.27 启动后立即退出（退出码 1）",
                    logTail: "nginx: [alert] could not open error log file: open() \"/tmp/logs/error.log\" failed (13: Permission denied)"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids.contains("repair-directories"), "权限原因应带目录权限修复")
            expect(ids.contains("start-services"), "修完权限后应重新启动")
            expect(!ids.contains("regenerate-service-configs"), "权限原因不应重建配置")
            expect(!report.repairs.isEmpty, "权限原因应有可执行修复")
        }

        // 6. 证书加载失败：先重新导出证书，再重建配置并启动。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            snap.serviceCrashes = [
                DevDiagnosticServiceCrash(
                    serviceID: nginxID,
                    serviceName: "Nginx 1.27",
                    errorText: "Nginx 1.27 启动后立即退出（退出码 1）",
                    logTail: "nginx: [emerg] cannot load certificate \"/tmp/certs/a.crt\": BIO_new_file() failed (SSL: error:80000002:system library::No such file or directory)"),
            ]
            snap.siteCertificateProblems = [
                DevDiagnosticSiteCertificateProblem(siteID: siteID, domain: "blog.test",
                                                    serverName: "Nginx 1.27", reason: "还没有签发证书"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids.contains("refresh-site-certificates"), "证书问题应列入重新导出证书")
            expect(ids.contains("start-services"), "证书修好后应重新启动服务")
            let certIndex = ids.firstIndex(of: "refresh-site-certificates")!
            let startIndex = ids.firstIndex(of: "start-services")!
            expect(certIndex < startIndex, "先修证书，再启动服务")
            let certIssue = report.issues.first { $0.id == "service.site-certificates" }
            expect(certIssue?.detail.contains("blog.test") == true, "证书问题应列出域名")
        }

        // 7. 运行中但端口没在监听：重启服务。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: true)]
            snap.runningButUnreachable = [
                DevDiagnosticUnreachableService(serviceID: nginxID, serviceName: "Nginx 1.27",
                                                message: "端口 8080 没有在监听（进程 PID 777）"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            expect(report.repairs.map(\.id) == ["restart-services"], "运行中未监听应只列出重启异常服务")
            if case .restartServices(let ids) = report.repairs.first?.kind {
                expect(ids == [nginxID], "重启目标应为该服务")
            } else {
                expect(false, "重启服务 kind 应携带服务 id")
            }
            let issue = report.issues.first { $0.id.hasPrefix("service.unreachable.") }
            expect(issue?.title.contains("端口没有在监听") == true, "问题标题应说明端口未监听")
        }

        // 8. hosts 同步：已装助手可自动修复；未装助手只能手动。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.helperInstalled = true
            snap.webServicesOrSitesPresent = true
            snap.hostsMismatchDomains = ["blog.test", "shop.test"]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            expect(report.repairs.map(\.id) == ["sync-hosts"], "已装助手时 hosts 不同步应列出同步动作")
            expect(report.repairs.first?.detail.contains("blog.test") == true, "同步详情应列出域名")
            expect(!report.issues.contains { $0.id == "network.helper-missing" }, "已装助手不应报缺少助手")

            var noHelper = snap
            noHelper.helperInstalled = false
            let report2 = DevToolsDiagnosticPlanner.plan(snapshot: noHelper, now: now)
            expect(report2.repairs.isEmpty, "未装助手时不应提供需要权限的自动修复")
            expect(report2.issues.contains { $0.id == "network.helper-missing" }, "应提示缺少特权助手")
            let hostsIssue = report2.issues.first { $0.id == "network.hosts-mismatch" }
            expect(hostsIssue?.repairIDs.isEmpty == true, "未装助手时 hosts 问题需要手动处理")
            expect(hostsIssue?.detail.contains("blog.test") == true, "hosts 问题应列出域名")
        }

        // 9. 配置错误分两类：可重建的给修复按钮；缺助手 / 没选 PHP 的手动问题不给。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [
                DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false),
                DevDiagnosticServiceRef(id: phpID, name: "PHP 8.4", isRunning: false),
            ]
            snap.serviceConfigErrors = [
                DevDiagnosticServiceConfigError(serviceID: nginxID, serviceName: "Nginx 1.27",
                                                message: "端口 80 需要管理员权限，请先在「完全控制」页安装特权助手。"),
                DevDiagnosticServiceConfigError(serviceID: phpID, serviceName: "PHP 8.4",
                                                message: "站点 blog.test 是 PHP 网站，但没有选择 PHP 版本"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            expect(report.repairs.isEmpty, "手动类配置错误不应产出修复动作，实际：\(report.repairs.map(\.id))")
            for issue in report.issues where issue.id.hasPrefix("service.config.") {
                expect(issue.repairIDs.isEmpty, "手动配置问题 \(issue.id) 不应带修复 id")
                expect(!(issue.suggestion ?? "").isEmpty, "手动配置问题应给出具体处理提示")
            }
            let helperIssue = report.issues.first { $0.detail.contains("特权助手") }
            expect(helperIssue?.suggestion?.contains("1024") == true, "缺助手提示应说明端口要高于 1024")
            let phpIssue = report.issues.first { $0.detail.contains("没有选择 PHP 版本") }
            expect(phpIssue?.suggestion?.contains("PHP 版本") == true, "PHP 站点提示应说明去网站页选择 PHP 版本")

            // 可修复的配置错误仍然给重建动作。
            var fixable = DevToolsDiagnosticSnapshot()
            fixable.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            fixable.serviceConfigErrors = [
                DevDiagnosticServiceConfigError(serviceID: nginxID, serviceName: "Nginx 1.27",
                                                message: "站点配置中存在无效的端口号"),
            ]
            let report2 = DevToolsDiagnosticPlanner.plan(snapshot: fixable, now: now)
            expect(report2.repairs.map(\.id) == ["regenerate-service-configs", "start-services"],
                   "可修复配置错误应给出重建配置 + 启动服务，实际：\(report2.repairs.map(\.id))")
        }

        // 10. 修复顺序固定：权限 → 证书 → 配置 → 结束端口占用 → 启动 → 重启 → hosts。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            snap.directories = [DevDiagnosticDirectoryProblem(path: "/tmp/ds/logs", missing: false)]
            snap.postgresPermissions = [DevDiagnosticNamedPath(name: "PostgreSQL", path: "/tmp/ds/pg", detail: "当前权限 755")]
            snap.nonExecutableBinaries = [DevDiagnosticNamedPath(name: "Nginx", path: "/tmp/ds/nginx", detail: "缺少执行权限")]
            snap.shimProblems = ["缺少命令软链接：/tmp/ds/bin/nginx → /tmp/ds/nginx"]
            snap.zshBlockProblem = DevDiagnosticNamedPath(name: ".zshrc", path: "/Users/test/.zshrc", detail: "缺失")
            snap.siteCertificateProblems = [
                DevDiagnosticSiteCertificateProblem(siteID: siteID, domain: "blog.test",
                                                    serverName: "Nginx 1.27", reason: "还没有签发证书"),
            ]
            snap.portConflicts = [
                DevDiagnosticPortConflict(serviceID: nginxID, serviceName: "Nginx 1.27", port: 8080,
                                          occupants: ["pid-99 (PID 99, mofan)"]),
            ]
            snap.helperInstalled = true
            snap.hostsMismatchDomains = ["blog.test"]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let order = report.repairs.map(\.id)
            let expected = ["repair-directories", "fix-postgres-permissions", "fix-binary-permissions",
                            "refresh-shims", "repair-zsh-block", "refresh-site-certificates",
                            "terminate-port-occupants", "start-services", "sync-hosts"]
            expect(order == expected, "修复动作顺序应为固定顺序，实际：\(order)")
        }

        // 11. 运行中但端口未监听 + 已运行服务的配置错误 → 用重启动作而不是启动。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: true)]
            snap.runningButUnreachable = [
                DevDiagnosticUnreachableService(serviceID: nginxID, serviceName: "Nginx 1.27",
                                                message: "端口 8080 没有在监听"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids == ["restart-services"], "运行中服务异常应重启，不应列入启动，实际：\(ids)")
            expect(!ids.contains("start-services"), "已在运行的服务不应被列进启动服务")
        }

        // 12. 崩溃原因分类的边界：英文错误文本（英文界面下 errorText 是英文）也要识别。
        do {
            let crash = DevDiagnosticServiceCrash(serviceID: nginxID, serviceName: "Nginx 1.27",
                                                  errorText: "Nginx 1.27 exited immediately after launch (exit code 1)",
                                                  logTail: "nginx: [emerg] bind() to 0.0.0.0:8080 failed (98: Address already in use)")
            expect(DevToolsDiagnosticPlanner.classifyCrash(crash) == .port([8080]),
                   "英文日志的端口占用应归类为端口问题")
            let crash2 = DevDiagnosticServiceCrash(serviceID: nginxID, serviceName: "Nginx 1.27",
                                                   errorText: "Nginx 1.27 exited unexpectedly",
                                                   logTail: "nginx: [emerg] invalid number of workers in /tmp/nginx.conf:2")
            expect(DevToolsDiagnosticPlanner.classifyCrash(crash2) == .config,
                   "invalid number 应归类为配置错误")
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.27", isRunning: false)]
            snap.serviceCrashes = [crash]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let issue = report.issues.first { $0.id.hasPrefix("service.crash.") }
            expect(issue?.severity == .critical, "英文 errorText 的立即退出也应为严重问题")
        }

        // 13. nginx.pid 属于 root（Permission denied）：给出清理遗留文件 + 重新启动。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.30.9", isRunning: false)]
            snap.blockedServiceFiles = [
                DevDiagnosticServiceFile(serviceID: nginxID, serviceName: "Nginx 1.30.9",
                                         path: "/tmp/DevTools/runtime/nginx/1.30.9/nginx.pid",
                                         detail: "属主 root（UID 0），当前用户不可写，权限 644"),
            ]
            snap.serviceCrashes = [
                DevDiagnosticServiceCrash(
                    serviceID: nginxID, serviceName: "Nginx 1.30.9",
                    errorText: "Nginx 1.30.9 启动后立即退出（退出码 1）",
                    logTail: "nginx: [emerg] open() \"/tmp/DevTools/runtime/nginx/1.30.9/nginx.pid\" failed (13: Permission denied)"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids.contains("remove-stale-service-files"), "root 遗留 pid 文件应列入清理动作")
            expect(ids.contains("start-services"), "清理完应重新启动服务")
            let staleIndex = ids.firstIndex(of: "remove-stale-service-files")!
            let startIndex = ids.firstIndex(of: "start-services")!
            expect(staleIndex < startIndex, "先清理遗留文件，再启动服务")
            let staleAction = report.repairs.first { $0.id == "remove-stale-service-files" }
            expect(staleAction?.detail.contains("nginx.pid") == true, "清理详情应列出具体文件")
            expect(staleAction?.detail.contains("root") == true, "清理详情应写明属主")
            if case .removeStaleServiceFiles(let paths) = staleAction?.kind {
                expect(paths == ["/tmp/DevTools/runtime/nginx/1.30.9/nginx.pid"], "清理目标应为该 pid 文件")
            } else {
                expect(false, "清理遗留文件 kind 应携带路径")
            }
            let fileIssue = report.issues.first { $0.id == "permissions.service-files" }
            expect(fileIssue?.repairIDs.contains("remove-stale-service-files") == true,
                   "文件权限问题应引用清理动作")
            let crash = report.issues.first { $0.id.hasPrefix("service.crash.") }
            expect(crash?.repairIDs.contains("remove-stale-service-files") == true,
                   "权限原因的崩溃应引用清理遗留文件动作")
        }

        // 14. 残留的 root nginx master：要能识别并结束整组进程。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.30.9", isRunning: false)]
            snap.orphanProcesses = [
                DevDiagnosticOrphanProcess(name: "nginx", user: "root",
                                           pids: [79652, 96102, 96103],
                                           executablePath: "/tmp/DevTools/packages/nginx/1.30.9/sbin/nginx",
                                           rootPID: 79652, descendantCount: 2),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids.contains("terminate-orphan-processes"), "残留进程应列入结束动作")
            let action = report.repairs.first { $0.id == "terminate-orphan-processes" }
            expect(action?.detail.contains("root") == true, "详情应写明 root 用户")
            expect(action?.detail.contains("79652") == true, "详情应列出 master PID")
            expect(action?.detail.contains("2 个子进程") == true, "详情应说明子进程数量")
            if case .terminateOrphanProcesses(let pids) = action?.kind {
                expect(Set(pids) == Set([79652, 96102, 96103]), "结束目标应覆盖整棵树")
            } else {
                expect(false, "结束残留进程 kind 应携带 pid")
            }
            let issue = report.issues.first { $0.id == "service.orphan-processes" }
            expect(issue?.severity == .critical, "残留进程应为严重问题")
            expect(issue?.repairIDs.contains("terminate-orphan-processes") == true,
                   "残留进程问题应引用结束动作")
        }

        // 15. 配置文件与当前设置不一致：给重新生成配置动作。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.30.9", isRunning: false)]
            snap.configDrift = [
                DevDiagnosticConfigDrift(serviceID: nginxID, serviceName: "Nginx 1.30.9",
                                         path: "/tmp/DevTools/config/nginx/1.30.9/nginx.conf",
                                         detail: "磁盘内容与当前设置不一致"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            expect(report.repairs.map(\.id) == ["regenerate-service-configs"], "配置漂移应只列出重建配置")
            let action = report.repairs.first
            expect(action?.detail.contains("nginx.conf") == true, "重建详情应列出配置文件")
            if case .regenerateServiceConfigs(let ids) = action?.kind {
                expect(ids == [nginxID], "重建目标应为该服务")
            } else {
                expect(false, "重建配置 kind 应携带服务 id")
            }
            let issue = report.issues.first { $0.id == "service.config-drift" }
            expect(issue?.repairIDs.contains("regenerate-service-configs") == true,
                   "配置漂移问题应引用重建动作")
        }

        // 16. 新动作的顺序：端口占用 → 残留进程 → 清理遗留文件 → 启动服务。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.30.9", isRunning: false)]
            snap.portConflicts = [
                DevDiagnosticPortConflict(serviceID: nginxID, serviceName: "Nginx 1.30.9", port: 80,
                                          occupants: ["other (PID 1, mofan)"]),
            ]
            snap.orphanProcesses = [
                DevDiagnosticOrphanProcess(name: "nginx", user: "root", pids: [79652],
                                           executablePath: "/tmp/DevTools/packages/nginx/1.30.9/sbin/nginx",
                                           rootPID: 79652, descendantCount: 0),
            ]
            snap.blockedServiceFiles = [
                DevDiagnosticServiceFile(serviceID: nginxID, serviceName: "Nginx 1.30.9",
                                         path: "/tmp/DevTools/runtime/nginx/1.30.9/nginx.pid",
                                         detail: "属主 root（UID 0），当前用户不可写，权限 644"),
            ]
            snap.serviceCrashes = [
                DevDiagnosticServiceCrash(
                    serviceID: nginxID, serviceName: "Nginx 1.30.9",
                    errorText: "Nginx 1.30.9 启动后立即退出（退出码 1）",
                    logTail: "nginx: [emerg] open() \"nginx.pid\" failed (13: Permission denied)"),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let order = report.repairs.map(\.id)
            let expected = ["remove-stale-service-files", "terminate-port-occupants",
                            "terminate-orphan-processes", "start-services"]
            expect(order == expected, "新动作顺序应为清理文件 → 结束端口进程 → 结束残留进程 → 启动，实际：\(order)")
        }

        // 17. 没有崩溃记录时：root 遗留 pid 文件 / 残留 nginx 进程也要能触发清理与启动。
        do {
            var snap = DevToolsDiagnosticSnapshot()
            snap.services = [DevDiagnosticServiceRef(id: nginxID, name: "Nginx 1.30.9", isRunning: false)]
            snap.blockedServiceFiles = [
                DevDiagnosticServiceFile(serviceID: nginxID, serviceName: "Nginx 1.30.9",
                                         path: "/tmp/DevTools/runtime/nginx/1.30.9/nginx.pid",
                                         detail: "属主 root（UID 0），当前用户不可写，权限 644"),
            ]
            snap.orphanProcesses = [
                DevDiagnosticOrphanProcess(name: "nginx", user: "root", pids: [79652, 96102],
                                           executablePath: "/tmp/DevTools/packages/nginx/1.30.9/sbin/nginx",
                                           rootPID: 79652, descendantCount: 1,
                                           matchingServiceID: nginxID),
            ]
            let report = DevToolsDiagnosticPlanner.plan(snapshot: snap, now: now)
            let ids = report.repairs.map(\.id)
            expect(ids == ["remove-stale-service-files", "terminate-orphan-processes", "start-services"],
                   "无崩溃记录时也应清理遗留文件、结束残留进程并启动服务，实际：\(ids)")
            let start = report.repairs.first { $0.id == "start-services" }
            expect(start?.detail.contains("Nginx 1.30.9") == true, "启动动作应点名对应服务")
            if case .startServices(let ids) = start?.kind {
                expect(ids == [nginxID], "启动目标应为该服务 id")
            } else {
                expect(false, "启动动作 kind 应携带服务 id")
            }
        }

        // 18. 确认弹窗必须可逐项勾选：默认全选、能取消、只把选中的动作交给执行层。
        do {
            let repo = URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent()
            let viewPath = repo.appendingPathComponent("DeepSleep/Views/DevToolsDiagnosticsView.swift")
            let source = (try? String(contentsOf: viewPath, encoding: .utf8)) ?? ""
            expect(!source.isEmpty, "应能读取诊断视图源码")
            expect(source.contains("selectedIDs"), "勾选状态应保存在 selectedIDs 中")
            expect(source.contains("全不选"), "弹窗应提供全不选")
            expect(source.contains("onConfirm(selectedActions)"), "确认时应只提交勾选的子集")
            expect(source.contains("selectedActions.isEmpty"), "没有勾选时确认按钮应禁用")
            expect(source.contains("applyDiagnosticRepairs(actions)"), "执行层应只收到选中的动作数组")
            expect(!source.contains("applyDiagnosticRepairs(report.repairs)"), "不应绕过勾选执行全部动作")
            let plannerPath = repo.appendingPathComponent("scripts/test-devtools-diagnostics.swift")
            expect(FileManager.default.fileExists(atPath: plannerPath.path), "测试文件路径解析应正确")
        }

        print("OK: test-devtools-diagnostics \(checks - failures)/\(checks) passed")
        exit(failures == 0 ? 0 : 1)
    }
}
