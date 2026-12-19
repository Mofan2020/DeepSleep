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

private final class FakeDatabaseRunner: @unchecked Sendable {
    struct Call {
        let arguments: [String]
        let environment: [String: String]
        let input: String
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var handler: ((Call) -> (Int32, String))?

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return recorded
    }

    func run(_ executable: URL,
             _ arguments: [String],
             _ environment: [String: String],
             _ input: Data?,
             _ workingDirectory: URL?,
             _ timeout: TimeInterval) async -> DevToolsCommandResult {
        let call = Call(arguments: arguments,
                        environment: environment,
                        input: input.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        lock.lock()
        recorded.append(call)
        let handler = self.handler
        lock.unlock()
        let (status, output) = handler?(call) ?? (0, "")
        return DevToolsCommandResult(status: status, output: output, timedOut: false)
    }
}

private final class FakeDatabaseAuthorizer: @unchecked Sendable {
    private let lock = NSLock()
    private var allowed: Bool
    private var seen: [String] = []

    init(allowed: Bool) { self.allowed = allowed }

    var reasons: [String] {
        lock.lock(); defer { lock.unlock() }
        return seen
    }

    func authorize(_ reason: String) async -> Bool {
        lock.lock()
        seen.append(reason)
        let value = allowed
        lock.unlock()
        return value
    }
}

@main
struct DevToolsAdminerTests {
    static func main() async throws {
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
        let adminer = DevAdminerManager(paths: paths)

        check("未安装时版本为 nil", adminer.installedVersion() == nil)
        check("未安装时 isInstalled 为 false", !adminer.isInstalled)
        check("未安装时生成启动计划会抛错", (try? adminer.launchPlan(phpExecutable: URL(fileURLWithPath: "/usr/bin/php"), port: 18090)) == nil)

        // 伪造已安装状态
        try? FileManager.default.createDirectory(at: adminer.directory, withIntermediateDirectories: true)
        try? "<?php echo 'Adminer';".write(to: adminer.scriptURL, atomically: true, encoding: .utf8)
        try? "{\"version\":\"9.9.9\"}".write(to: adminer.metaURL, atomically: true, encoding: .utf8)
        checkEqual("识别已安装版本", "9.9.9", adminer.installedVersion())
        check("已安装后 isInstalled 为 true", adminer.isInstalled)

        let php = URL(fileURLWithPath: "/opt/php/bin/php")
        if let plan = try? adminer.launchPlan(phpExecutable: php, port: 18090) {
            checkEqual("启动计划用指定 PHP", php, plan.executable)
            checkEqual("启动计划参数带内置服务器与端口", ["-S", "127.0.0.1:18090", "-t", adminer.directory.path], plan.arguments)
            checkEqual("启动计划工作目录是 Adminer 目录", adminer.directory, plan.workingDirectory)
            if case .tcp(let host, let port, _) = plan.readiness {
                check("启动计划就绪探测 127.0.0.1:18090", host == "127.0.0.1" && port == 18090)
            } else {
                check("启动计划就绪探测是 TCP", false)
            }
        } else {
            check("已安装后生成启动计划成功", false)
        }

        checkEqual("首页地址", "http://127.0.0.1:8090/", adminer.loginURL(port: 8090).absoluteString)
        checkEqual("MySQL 登录预填 server 参数",
                   "http://127.0.0.1:8090/?server=127.0.0.1:3306",
                   adminer.loginURL(port: 8090, driver: "mysql", host: "127.0.0.1", port: 3306).absoluteString)
        checkEqual("PostgreSQL 登录预填 pgsql 参数",
                   "http://127.0.0.1:8090/?pgsql=127.0.0.1:5432",
                   adminer.loginURL(port: 8090, driver: "pgsql", host: "127.0.0.1", port: 5432).absoluteString)

        // MARK: - 数据库账号与密码

        let dbRoot = URL(fileURLWithPath: "/tmp/ds_test_dbaccounts_\(UUID().uuidString.prefix(6))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dbRoot) }
        let dbPaths = DevToolsPaths(root: dbRoot)

        func makeInstallation(_ kind: DevToolKind, _ version: String, binary: String) throws -> DevInstallation {
            let inst = DevInstallation(kind: kind, version: version, method: .prebuilt,
                                       relativePath: "packages/\(kind.rawValue)/\(version)")
            let dir = dbPaths.installationDirectory(for: inst)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("bin", isDirectory: true),
                                                    withIntermediateDirectories: true)
            let exe = dir.appendingPathComponent(binary)
            try "#!/bin/sh\nexit 0\n".write(to: exe, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
            return inst
        }

        let literal = DevDatabaseSQLBuilder.mysqlLiteral("a'b\\c")
        check("MySQL 字符串里的单引号和反斜杠转义", literal.contains("a''b") && literal.contains("\\\\"), literal)
        checkEqual("MySQL 账号转义", "'o''neil'@'%'",
                   DevDatabaseSQLBuilder.mysqlAccount("o'neil", host: "%"))
        checkEqual("MySQL 数据库范围转义", "`my db`.*", DevDatabaseSQLBuilder.mysqlScope(database: "my db"))
        checkEqual("MySQL 空数据库范围是全局", "*.*", DevDatabaseSQLBuilder.mysqlScope(database: "  "))
        let grant = DevDatabaseSQLBuilder.mysqlGrant(privileges: [.select, .insert],
                                                      database: "app", user: "alice", host: "%") ?? ""
        check("MySQL 授权语句只含所选权限",
              grant.contains("GRANT SELECT, INSERT ON `app`.* TO 'alice'@'%';"), grant)
        check("MySQL 无权限时不生成 GRANT",
              DevDatabaseSQLBuilder.mysqlGrant(privileges: [], database: "", user: "a", host: "%") == nil)
        check("PostgreSQL 未设置密码时保持 trust",
              DevToolsLaunchPlans.postgresHBA(requirePassword: false).contains(" trust"))
        check("PostgreSQL 设置密码后要求 scram-sha-256",
              DevToolsLaunchPlans.postgresHBA(requirePassword: true).contains("scram-sha-256")
                && !DevToolsLaunchPlans.postgresHBA(requirePassword: true).contains(" trust"))

        let memory = DevDatabaseMemoryCredentialStore()
        let denyAuth = FakeDatabaseAuthorizer(allowed: false)
        let denyRunner = FakeDatabaseRunner()
        let denyManager = DevDatabaseAccountManager(
            paths: dbPaths, credentialStore: memory,
            authorizer: { await denyAuth.authorize($0) },
            runner: { await denyRunner.run($0, $1, $2, $3, $4, $5) })
        let mysql = try makeInstallation(.mysql, "8.4.0", binary: "bin/mysql")
        check("未保存密码时 hasRootPassword 为假", !denyManager.hasRootPassword(for: mysql.id))
        do {
            _ = try await denyManager.revealRootPassword(for: mysql.id, reason: "查看")
            check("未通过验证不能查看密码", false)
        } catch {
            checkEqual("未通过验证返回明确错误", L10n.t("指纹验证未通过"), error.localizedDescription)
        }
        do {
            try await denyManager.changeRootPassword(installation: mysql, port: 3306,
                                                      newPassword: "new-secret", reason: "修改")
            check("未通过验证不能修改密码", false)
        } catch {
            checkEqual("未通过验证修改密码被拒绝", L10n.t("指纹验证未通过"), error.localizedDescription)
        }
        check("拒绝授权后没有执行任何数据库命令", denyRunner.calls.isEmpty)
        checkEqual("拒绝授权也先请求了指纹验证", ["查看", "修改"], denyAuth.reasons)

        try memory.savePassword("old-secret", for: mysql.id)
        check("保存密码后 hasRootPassword 为真", denyManager.hasRootPassword(for: mysql.id))

        let allowAuth = FakeDatabaseAuthorizer(allowed: true)
        let mysqlRunner = FakeDatabaseRunner()
        let manager = DevDatabaseAccountManager(
            paths: dbPaths, credentialStore: memory,
            authorizer: { await allowAuth.authorize($0) },
            runner: { await mysqlRunner.run($0, $1, $2, $3, $4, $5) })
        let revealed = try? await manager.revealRootPassword(for: mysql.id, reason: "查看密码")
        checkEqual("验证通过后返回密码", "old-secret", revealed ?? "")
        check("查看密码的验证原因带到了授权器", allowAuth.reasons.contains("查看密码"))

        let newMySQLPassword = "new'pass\\1"
        mysqlRunner.handler = { call in
            if call.input.contains("SELECT Host FROM mysql.user") { return (0, "localhost\n") }
            return (0, "")
        }
        let callsBeforeChange = mysqlRunner.calls.count
        try await manager.changeRootPassword(installation: mysql, port: 3306,
                                             newPassword: newMySQLPassword, reason: "修改密码")
        let changeCalls = Array(mysqlRunner.calls.dropFirst(callsBeforeChange))
        checkEqual("MySQL root 密码修改执行两步", 2, changeCalls.count)
        checkEqual("MySQL 修改前用旧密码连接", "old-secret", changeCalls.first?.environment["MYSQL_PWD"] ?? "")
        check("MySQL 先查询 root 主机",
              changeCalls.first?.input.contains("WHERE User = 'root'") == true)
        let alterMySQL = DevDatabaseSQLBuilder.mysqlAlterPassword(user: "root", host: "localhost",
                                                                    password: newMySQLPassword)
        check("MySQL 生成 ALTER USER 并补充 root@127.0.0.1",
              changeCalls.last?.input.contains(alterMySQL) == true
                && changeCalls.last?.input.contains("CREATE USER 'root'@'127.0.0.1'") == true)
        checkEqual("MySQL 新密码写入凭据存储", newMySQLPassword, memory.password(for: mysql.id) ?? "")

        mysqlRunner.handler = { call in
            if call.input.contains("SELECT User, Host FROM mysql.user") { return (0, "alice\t%\n") }
            if call.input.contains("SHOW GRANTS FOR") {
                return (0, "GRANT SELECT, INSERT ON `app`.* TO 'alice'@`%`")
            }
            return (0, "")
        }
        let listed = try? await manager.mysqlUsers(installation: mysql, reason: "管理用户")
        checkEqual("读取 MySQL 用户列表", "alice@%", listed?.first?.id ?? "")

        let beforeCreate = mysqlRunner.calls.count
        let created = try await manager.createMySQLUser(installation: mysql, user: "alice", host: "%",
                                                       password: "user-pass", database: "app",
                                                       privileges: [.select, .insert],
                                                       reason: "管理用户")
        let createCall = mysqlRunner.calls.dropFirst(beforeCreate)
            .first { $0.input.contains("CREATE USER 'alice'@'%'") }
        check("创建 MySQL 用户并授予所选权限",
              createCall?.input.contains("GRANT SELECT, INSERT ON `app`.* TO 'alice'@'%';") == true)
        checkEqual("创建用户后返回刷新列表", 1, created.count)

        let beforeUpdate = mysqlRunner.calls.count
        _ = try await manager.updateMySQLUserPrivileges(installation: mysql, user: "alice", host: "%",
                                                       database: "shop", privileges: [.update],
                                                       reason: "管理用户")
        let updateCall = mysqlRunner.calls.dropFirst(beforeUpdate)
            .first { $0.input.contains("REVOKE ALL PRIVILEGES") }
        check("更新权限先撤销全部权限再授予",
              updateCall?.input.contains("REVOKE ALL PRIVILEGES, GRANT OPTION FROM 'alice'@'%';") == true
                && updateCall?.input.contains("GRANT UPDATE ON `shop`.* TO 'alice'@'%';") == true)

        let beforeDelete = mysqlRunner.calls.count
        _ = try await manager.deleteMySQLUser(installation: mysql, user: "alice", host: "%", reason: "管理用户")
        let deleteCall = mysqlRunner.calls.dropFirst(beforeDelete)
            .first { $0.input.contains("DROP USER") }
        check("删除 MySQL 用户", deleteCall?.input.contains("DROP USER 'alice'@'%';") == true)

        let beforeRoot = mysqlRunner.calls.count
        do {
            _ = try await manager.createMySQLUser(installation: mysql, user: "root", host: "%",
                                                  password: "x", database: "", privileges: [.select],
                                                  reason: "管理用户")
            check("不能通过用户管理操作 root", false)
        } catch {
            check("拒绝通过用户管理修改 root",
                  error.localizedDescription == L10n.t("不能通过用户管理修改 root 或系统账号"))
        }
        check("拒绝 root 操作时没有执行命令", mysqlRunner.calls.count == beforeRoot)

        let pg = try makeInstallation(.postgres, "19.0", binary: "bin/psql")
        let pgMemory = DevDatabaseMemoryCredentialStore(passwords: [pg.id: "pg-old"])
        let pgRunner = FakeDatabaseRunner()
        let pgManager = DevDatabaseAccountManager(
            paths: dbPaths, credentialStore: pgMemory,
            authorizer: { await allowAuth.authorize($0) },
            runner: { await pgRunner.run($0, $1, $2, $3, $4, $5) })
        let newPGPassword = "pg'new\\1"
        try await pgManager.changeRootPassword(installation: pg, port: 5432,
                                               newPassword: newPGPassword, reason: "修改密码")
        checkEqual("PostgreSQL 改密码调用两次 psql", 2, pgRunner.calls.count)
        checkEqual("PostgreSQL 首次使用旧密码", "pg-old", pgRunner.calls.first?.environment["PGPASSWORD"] ?? "")
        let alterPG = DevDatabaseSQLBuilder.postgresAlterPassword(user: "postgres", password: newPGPassword)
        check("PostgreSQL 执行 ALTER ROLE", pgRunner.calls.first?.input.contains(alterPG) == true)
        checkEqual("PostgreSQL 重载使用新密码", newPGPassword, pgRunner.calls.last?.environment["PGPASSWORD"] ?? "")
        check("PostgreSQL 重载配置", pgRunner.calls.last?.input.contains("SELECT pg_reload_conf();") == true)
        let hbaURL = dbPaths.configDirectory(kind: .postgres, version: pg.version).appendingPathComponent("pg_hba.conf")
        let hbaText = (try? String(contentsOf: hbaURL, encoding: .utf8)) ?? ""
        check("PostgreSQL pg_hba 改为 scram-sha-256",
              hbaText.contains("scram-sha-256") && !hbaText.contains(" trust"), hbaText)
        checkEqual("PostgreSQL 新密码写入凭据存储", newPGPassword, pgMemory.password(for: pg.id) ?? "")

        let failMemory = DevDatabaseMemoryCredentialStore(passwords: [mysql.id: "old"])
        let failRunner = FakeDatabaseRunner()
        let secret = "S3cr3t-Pass!"
        failRunner.handler = { _ in (1, "ERROR near '\(secret)' (password \(secret))") }
        let failManager = DevDatabaseAccountManager(
            paths: dbPaths, credentialStore: failMemory,
            authorizer: { await allowAuth.authorize($0) },
            runner: { await failRunner.run($0, $1, $2, $3, $4, $5) })
        do {
            try await failManager.changeRootPassword(installation: mysql, port: 3306,
                                                     newPassword: secret, reason: "修改密码")
            check("数据库命令失败时抛错", false)
        } catch {
            let text = error.localizedDescription
            check("数据库错误输出里不含明文密码", !text.contains(secret), text)
            check("数据库命令失败带可读原因", text.contains("MySQL 命令失败"), text)
        }
        checkEqual("修改失败不覆盖原密码", "old", failMemory.password(for: mysql.id) ?? "")

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}