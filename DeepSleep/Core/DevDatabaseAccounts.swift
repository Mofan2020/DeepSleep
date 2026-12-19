//
//  DevDatabaseAccounts.swift
//  Deep Sleep
//
//  数据库账号安全操作：
//  - root / postgres 密码只保存在 macOS 钥匙串（独立 service，不写 JSON 与日志）；
//  - 查看密码、修改 root 密码、MySQL 用户与权限管理在服务层先要求生物识别确认；
//  - MySQL / PostgreSQL 的 SQL 构造与命令行执行集中在这里，便于测试与审计。
//

import Foundation
#if canImport(Security)
import Security
#endif

public typealias DevDatabaseAuthorizer = @Sendable (String) async -> Bool
public typealias DevDatabaseCommandRunner = @Sendable (URL, [String], [String: String], Data?, URL?, TimeInterval) async -> DevToolsCommandResult

public struct DevDatabaseAccountError: LocalizedError, Equatable, Sendable {
    public let message: String

    public init(_ message: String) { self.message = message }

    public var errorDescription: String? { message }
}

// MARK: - 凭据存储

public protocol DevDatabaseCredentialStoring: AnyObject {
    func password(for installationID: UUID) -> String?
    func savePassword(_ password: String, for installationID: UUID) throws
    func deletePassword(for installationID: UUID) throws
}

/// 数据库密码存 macOS 钥匙串的独立 service，不写 devtools.json 与日志。
public final class DevDatabaseKeychainStore: DevDatabaseCredentialStoring {

    public static let service = "com.skyc8266.deepsleep.database-credential"

    public init() {}

    private func baseQuery(id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: id.uuidString
        ]
    }

    public func password(for installationID: UUID) -> String? {
        var query = baseQuery(id: installationID)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    public func savePassword(_ password: String, for installationID: UUID) throws {
        guard !password.isEmpty else {
            try deletePassword(for: installationID)
            return
        }
        let query = baseQuery(id: installationID)
        let data = Data(password.utf8)
        let update = SecItemUpdate(query as CFDictionary,
                                   [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else {
            throw DevDatabaseAccountError(L10n.f("数据库密码写入钥匙串失败（状态 {0}）", Int(update)))
        }
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw DevDatabaseAccountError(L10n.f("数据库密码写入钥匙串失败（状态 {0}）", Int(status)))
        }
    }

    public func deletePassword(for installationID: UUID) throws {
        let status = SecItemDelete(baseQuery(id: installationID) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw DevDatabaseAccountError(L10n.f("数据库密码从钥匙串删除失败（状态 {0}）", Int(status)))
        }
    }
}

/// 内存实现：测试不碰真实钥匙串。
public final class DevDatabaseMemoryCredentialStore: DevDatabaseCredentialStoring {

    public var passwords: [UUID: String] = [:]
    public init(passwords: [UUID: String] = [:]) { self.passwords = passwords }

    public func password(for installationID: UUID) -> String? { passwords[installationID] }

    public func savePassword(_ password: String, for installationID: UUID) throws {
        if password.isEmpty {
            passwords.removeValue(forKey: installationID)
        } else {
            passwords[installationID] = password
        }
    }

    public func deletePassword(for installationID: UUID) throws {
        passwords.removeValue(forKey: installationID)
    }
}

// MARK: - 模型与 SQL

public enum DevMySQLPrivilege: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case select = "SELECT"
    case insert = "INSERT"
    case update = "UPDATE"
    case delete = "DELETE"
    case create = "CREATE"
    case alter = "ALTER"
    case drop = "DROP"
    case index = "INDEX"
    case references = "REFERENCES"
    case createView = "CREATE VIEW"
    case showView = "SHOW VIEW"
    case trigger = "TRIGGER"
    case execute = "EXECUTE"

    public var id: String { rawValue }
}

public struct DevMySQLUser: Identifiable, Hashable, Sendable {
    public var user: String
    public var host: String
    public var grants: String

    public var id: String { "\(user)@\(host)" }
    public var accountText: String { "\(user)@\(host)" }

    public init(user: String, host: String, grants: String = "") {
        self.user = user
        self.host = host
        self.grants = grants
    }
}

public enum DevDatabaseSQLBuilder {

    public static func mysqlLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "''")
        return "'\(escaped)'"
    }

    public static func mysqlIdentifier(_ value: String) -> String {
        "`" + value.replacingOccurrences(of: "`", with: "``") + "`"
    }

    public static func mysqlAccount(_ user: String, host: String) -> String {
        "\(mysqlLiteral(user))@\(mysqlLiteral(host))"
    }

    public static func mysqlScope(database: String) -> String {
        let trimmed = database.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "*.*" : "\(mysqlIdentifier(trimmed)).*"
    }

    public static func mysqlGrant(privileges: Set<DevMySQLPrivilege>,
                                  database: String,
                                  user: String,
                                  host: String) -> String? {
        guard !privileges.isEmpty else { return nil }
        let names = DevMySQLPrivilege.allCases
            .filter { privileges.contains($0) }
            .map(\.rawValue)
            .joined(separator: ", ")
        return "GRANT \(names) ON \(mysqlScope(database: database)) TO \(mysqlAccount(user, host: host));"
    }

    public static func mysqlAlterPassword(user: String, host: String, password: String) -> String {
        "ALTER USER \(mysqlAccount(user, host: host)) IDENTIFIED BY \(mysqlLiteral(password));"
    }

    public static func mysqlCreateUser(user: String, host: String, password: String) -> String {
        "CREATE USER \(mysqlAccount(user, host: host)) IDENTIFIED BY \(mysqlLiteral(password));"
    }

    public static func mysqlDropUser(user: String, host: String) -> String {
        "DROP USER \(mysqlAccount(user, host: host));"
    }

    public static func mysqlRevokeAll(user: String, host: String) -> String {
        "REVOKE ALL PRIVILEGES, GRANT OPTION FROM \(mysqlAccount(user, host: host));"
    }

    public static func postgresLiteral(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "''") + "'"
    }

    public static func postgresAlterPassword(user: String, password: String) -> String {
        "ALTER ROLE \(postgresIdentifier(user)) WITH PASSWORD \(postgresLiteral(password));"
    }

    public static func postgresIdentifier(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

// MARK: - 管理服务

public final class DevDatabaseAccountManager: @unchecked Sendable {

    private let paths: DevToolsPaths
    private let credentials: DevDatabaseCredentialStoring
    private let authorizer: DevDatabaseAuthorizer
    private let runner: DevDatabaseCommandRunner

    public init(paths: DevToolsPaths,
                credentialStore: DevDatabaseCredentialStoring,
                authorizer: @escaping DevDatabaseAuthorizer,
                runner: @escaping DevDatabaseCommandRunner = { executable, arguments, environment, input, workingDirectory, timeout in
                    await DevToolsProcessRunner.run(executable: executable,
                                                    arguments: arguments,
                                                    workingDirectory: workingDirectory,
                                                    environment: environment,
                                                    timeout: timeout,
                                                    standardInput: input)
                }) {
        self.paths = paths
        self.credentials = credentialStore
        self.authorizer = authorizer
        self.runner = runner
    }

    // MARK: 密码

    public func hasRootPassword(for installationID: UUID) -> Bool {
        guard let password = credentials.password(for: installationID) else { return false }
        return !password.isEmpty
    }

    /// 读取 root 密码前必须确认身份。
    public func revealRootPassword(for installationID: UUID, reason: String) async throws -> String {
        try await authenticate(reason)
        return credentials.password(for: installationID) ?? ""
    }

    public func changeRootPassword(installation: DevInstallation,
                                   port: Int,
                                   newPassword: String,
                                   reason: String) async throws {
        try await authenticate(reason)
        guard !newPassword.isEmpty else {
            throw DevDatabaseAccountError(L10n.t("新密码不能为空"))
        }
        switch installation.kind {
        case .mysql:
            try await changeMySQLRootPassword(installation: installation, newPassword: newPassword)
        case .postgres:
            try await changePostgresPassword(installation: installation, port: port, newPassword: newPassword)
        default:
            throw DevDatabaseAccountError(L10n.t("该数据库类型不支持密码管理"))
        }
    }

    // MARK: MySQL 用户

    public func mysqlUsers(installation: DevInstallation, reason: String) async throws -> [DevMySQLUser] {
        try await authenticate(reason)
        return try await loadMySQLUsers(installation: installation,
                                        rootPassword: credentials.password(for: installation.id) ?? "")
    }

    public func createMySQLUser(installation: DevInstallation,
                                user: String,
                                host: String,
                                password: String,
                                database: String,
                                privileges: Set<DevMySQLPrivilege>,
                                reason: String) async throws -> [DevMySQLUser] {
        try await authenticate(reason)
        try validateEditableAccount(user: user, host: host)
        guard !password.isEmpty else {
            throw DevDatabaseAccountError(L10n.t("密码不能为空"))
        }
        try validateDatabaseName(database)
        let rootPassword = credentials.password(for: installation.id) ?? ""
        var statements = [DevDatabaseSQLBuilder.mysqlCreateUser(user: user, host: host, password: password)]
        if let grant = DevDatabaseSQLBuilder.mysqlGrant(privileges: privileges,
                                                       database: database,
                                                       user: user,
                                                       host: host) {
            statements.append(grant)
        }
        _ = try await runMySQL(installation: installation,
                               password: rootPassword,
                               sql: statements.joined(separator: "\n"),
                               secrets: [password, rootPassword])
        return try await loadMySQLUsers(installation: installation, rootPassword: rootPassword)
    }

    public func updateMySQLUserPrivileges(installation: DevInstallation,
                                          user: String,
                                          host: String,
                                          database: String,
                                          privileges: Set<DevMySQLPrivilege>,
                                          reason: String) async throws -> [DevMySQLUser] {
        try await authenticate(reason)
        try validateEditableAccount(user: user, host: host)
        try validateDatabaseName(database)
        let rootPassword = credentials.password(for: installation.id) ?? ""
        var statements = [DevDatabaseSQLBuilder.mysqlRevokeAll(user: user, host: host)]
        if let grant = DevDatabaseSQLBuilder.mysqlGrant(privileges: privileges,
                                                       database: database,
                                                       user: user,
                                                       host: host) {
            statements.append(grant)
        }
        _ = try await runMySQL(installation: installation,
                               password: rootPassword,
                               sql: statements.joined(separator: "\n"),
                               secrets: [rootPassword])
        return try await loadMySQLUsers(installation: installation, rootPassword: rootPassword)
    }

    public func deleteMySQLUser(installation: DevInstallation,
                                user: String,
                                host: String,
                                reason: String) async throws -> [DevMySQLUser] {
        try await authenticate(reason)
        try validateEditableAccount(user: user, host: host)
        let rootPassword = credentials.password(for: installation.id) ?? ""
        _ = try await runMySQL(installation: installation,
                               password: rootPassword,
                               sql: DevDatabaseSQLBuilder.mysqlDropUser(user: user, host: host),
                               secrets: [rootPassword])
        return try await loadMySQLUsers(installation: installation, rootPassword: rootPassword)
    }

    // MARK: 内部实现

    private func authenticate(_ reason: String) async throws {
        guard await authorizer(reason) else {
            throw DevDatabaseAccountError(L10n.t("指纹验证未通过"))
        }
    }

    private func validateEditableAccount(user: String, host: String) throws {
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedUser.isEmpty else {
            throw DevDatabaseAccountError(L10n.t("用户名不能为空"))
        }
        guard trimmedUser.count <= 32 else {
            throw DevDatabaseAccountError(L10n.t("用户名过长"))
        }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            throw DevDatabaseAccountError(L10n.t("主机不能为空"))
        }
        guard trimmedHost.count <= 255 else {
            throw DevDatabaseAccountError(L10n.t("主机名过长"))
        }
        if user.contains("\0") || user.contains("\n") || host.contains("\0") || host.contains("\n") {
            throw DevDatabaseAccountError(L10n.t("用户名或主机包含无效字符"))
        }
        let protected: Set<String> = ["root", "mysql.sys", "mysql.session", "mysql.infoschema", "debian-sys-maint"]
        if protected.contains(user) {
            throw DevDatabaseAccountError(L10n.t("不能通过用户管理修改 root 或系统账号"))
        }
    }

    private func validateDatabaseName(_ database: String) throws {
        let trimmed = database.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count <= 64 else {
            throw DevDatabaseAccountError(L10n.t("数据库名过长"))
        }
        guard !trimmed.contains("\0") && !trimmed.contains("\n") else {
            throw DevDatabaseAccountError(L10n.t("数据库名包含无效字符"))
        }
    }

    private func installationDirectory(_ installation: DevInstallation) -> URL {
        paths.installationDirectory(for: installation)
    }

    private func mysqlExecutable(_ installation: DevInstallation) throws -> URL {
        let dir = installationDirectory(installation)
        for candidate in ["bin/mysql", "mysql"] {
            let url = dir.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw DevDatabaseAccountError(L10n.t("找不到 MySQL 命令行工具，请确认软件包完整"))
    }

    private func psqlExecutable(_ installation: DevInstallation) throws -> URL {
        let dir = installationDirectory(installation)
        for candidate in ["bin/psql", "psql"] {
            let url = dir.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw DevDatabaseAccountError(L10n.t("找不到 PostgreSQL 命令行工具，请确认软件包完整"))
    }

    private func mysqlArguments(_ installation: DevInstallation) -> [String] {
        let socket = paths.runtimeDirectory(kind: .mysql, version: installation.version)
            .appendingPathComponent("mysql.sock").path
        return ["--no-defaults",
                "--protocol=SOCKET",
                "--socket=\(socket)",
                "--user=root",
                "--batch",
                "--skip-column-names",
                "--default-character-set=utf8mb4",
                "--connect-timeout=10"]
    }

    private func psqlArguments(_ installation: DevInstallation, port: Int) -> [String] {
        ["-X", "-q", "-w", "-v", "ON_ERROR_STOP=1",
         "-h", "127.0.0.1", "-p", "\(port)", "-U", "postgres", "-d", "postgres"]
    }

    private func runMySQL(installation: DevInstallation,
                          password: String,
                          sql: String,
                          secrets: [String]) async throws -> String {
        let exe = try mysqlExecutable(installation)
        var env: [String: String] = [:]
        if !password.isEmpty { env["MYSQL_PWD"] = password }
        let result = await runner(exe, mysqlArguments(installation), env, Data(sql.utf8),
                                  installationDirectory(installation), 30)
        let safe = redact(result.output, secrets: secrets + [password])
        if result.cancelled {
            throw DevDatabaseAccountError(L10n.t("操作已取消"))
        }
        if result.timedOut {
            throw DevDatabaseAccountError(L10n.t("MySQL 命令执行超时"))
        }
        guard result.status == 0 else {
            throw DevDatabaseAccountError(L10n.f("MySQL 命令失败：{0}",
                                                 safe.isEmpty ? L10n.f("退出码 {0}", Int(result.status)) : safe))
        }
        return safe
    }

    private func runPsql(installation: DevInstallation,
                         port: Int,
                         password: String,
                         sql: String,
                         secrets: [String]) async throws -> String {
        let exe = try psqlExecutable(installation)
        var env: [String: String] = ["PGCONNECT_TIMEOUT": "10"]
        if !password.isEmpty { env["PGPASSWORD"] = password }
        let result = await runner(exe, psqlArguments(installation, port: port), env, Data(sql.utf8),
                                  installationDirectory(installation), 30)
        let safe = redact(result.output, secrets: secrets + [password])
        if result.cancelled {
            throw DevDatabaseAccountError(L10n.t("操作已取消"))
        }
        if result.timedOut {
            throw DevDatabaseAccountError(L10n.t("PostgreSQL 命令执行超时"))
        }
        guard result.status == 0 else {
            throw DevDatabaseAccountError(L10n.f("PostgreSQL 命令失败：{0}",
                                                 safe.isEmpty ? L10n.f("退出码 {0}", Int(result.status)) : safe))
        }
        return safe
    }

    private func redact(_ text: String, secrets: [String]) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        for secret in secrets where !secret.isEmpty {
            result = result.replacingOccurrences(of: secret, with: "***")
        }
        if result.count > 800 { result = String(result.suffix(800)) }
        return result
    }

    private func outputLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("mysql:") }
    }

    private func changeMySQLRootPassword(installation: DevInstallation,
                                         newPassword: String) async throws {
        let oldPassword = credentials.password(for: installation.id) ?? ""
        let hostsOutput = try await runMySQL(installation: installation,
                                             password: oldPassword,
                                             sql: "SELECT Host FROM mysql.user WHERE User = 'root';",
                                             secrets: [newPassword, oldPassword])
        var hosts = outputLines(hostsOutput)
        if hosts.isEmpty { hosts = ["localhost"] }

        var statements: [String] = []
        for host in hosts {
            statements.append(DevDatabaseSQLBuilder.mysqlAlterPassword(user: "root",
                                                                       host: host,
                                                                       password: newPassword))
        }
        if !hosts.contains("127.0.0.1") {
            statements.append(DevDatabaseSQLBuilder.mysqlCreateUser(user: "root", host: "127.0.0.1", password: newPassword))
            let loopback = DevDatabaseSQLBuilder.mysqlAccount("root", host: "127.0.0.1")
            statements.append("GRANT ALL PRIVILEGES ON *.* TO \(loopback) WITH GRANT OPTION;")
        }
        if !hosts.contains("localhost") {
            statements.append(DevDatabaseSQLBuilder.mysqlCreateUser(user: "root", host: "localhost", password: newPassword))
            let local = DevDatabaseSQLBuilder.mysqlAccount("root", host: "localhost")
            statements.append("GRANT ALL PRIVILEGES ON *.* TO \(local) WITH GRANT OPTION;")
        }
        _ = try await runMySQL(installation: installation,
                               password: oldPassword,
                               sql: statements.joined(separator: "\n"),
                               secrets: [newPassword, oldPassword])
        do {
            try credentials.savePassword(newPassword, for: installation.id)
        } catch {
            throw DevDatabaseAccountError(L10n.f("保存数据库密码失败：{0}", error.localizedDescription))
        }
    }

    private func changePostgresPassword(installation: DevInstallation,
                                        port: Int,
                                        newPassword: String) async throws {
        let oldPassword = credentials.password(for: installation.id) ?? ""
        let alterSQL = "SET standard_conforming_strings = on;\n"
            + DevDatabaseSQLBuilder.postgresAlterPassword(user: "postgres", password: newPassword)
            + "\n"
        _ = try await runPsql(installation: installation,
                              port: port,
                              password: oldPassword,
                              sql: alterSQL,
                              secrets: [newPassword, oldPassword])
        do {
            try credentials.savePassword(newPassword, for: installation.id)
        } catch {
            throw DevDatabaseAccountError(L10n.f("保存数据库密码失败：{0}", error.localizedDescription))
        }
        let hbaURL = paths.configDirectory(kind: .postgres, version: installation.version)
            .appendingPathComponent("pg_hba.conf")
        try FileManager.default.createDirectory(at: hbaURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try Data(DevToolsLaunchPlans.postgresHBA(requirePassword: true).utf8)
            .write(to: hbaURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hbaURL.path)
        _ = try await runPsql(installation: installation,
                              port: port,
                              password: newPassword,
                              sql: "SELECT pg_reload_conf();\n",
                              secrets: [newPassword, oldPassword])
    }

    private func loadMySQLUsers(installation: DevInstallation,
                                rootPassword: String) async throws -> [DevMySQLUser] {
        let query = "SELECT User, Host FROM mysql.user "
            + "WHERE User NOT IN ('root','mysql.sys','mysql.session','mysql.infoschema','debian-sys-maint') "
            + "ORDER BY User, Host;"
        let listOutput = try await runMySQL(installation: installation,
                                            password: rootPassword,
                                            sql: query,
                                            secrets: [rootPassword])
        var users: [DevMySQLUser] = []
        for line in outputLines(listOutput) {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 2, !fields[0].isEmpty, !fields[1].isEmpty else { continue }
            let account = DevDatabaseSQLBuilder.mysqlAccount(fields[0], host: fields[1])
            let grantsOutput = try await runMySQL(installation: installation,
                                                  password: rootPassword,
                                                  sql: "SHOW GRANTS FOR \(account);",
                                                  secrets: [rootPassword])
            users.append(DevMySQLUser(user: fields[0],
                                      host: fields[1],
                                      grants: outputLines(grantsOutput).joined(separator: "\n")))
        }
        return users
    }
}
