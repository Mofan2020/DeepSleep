//
//  DevDeployService.swift
//  Deep Sleep
//
//  一键部署（WordPress / Typecho）与 Hexo 博客接入。
//
//  设计约束：
//    - 不绕过 DevToolsService 的站点模型：部署结果就是一个普通 DevSite（PHP 或静态站点），
//      之后在「站点」页可以继续改域名、HTTPS、重写规则、删站。
//    - 数据库账号只建一次：缺库时用 mysql 客户端建库建用户并授权；凭据显示在部署结果里，
//      不写入日志（工具输出统一过 redact）。
//    - WordPress 下载包直接来自 wordpress.org；Typecho 取 GitHub Release 的 typecho.zip。
//    - Hexo：「生成」走本地 npx hexo generate；「预览」把它当静态站点挂到已安装的 Web 服务器；
//      「Git 部署」只做 add → commit → push，没有远端时明确报错而不是假装成功。
//

import Foundation

public struct WordPressDeployResult: Sendable {
    public let site: DevSite
    public let dbName: String
    public let dbUser: String
    public let dbPassword: String
    public let visitURL: String
    public let installURL: String
}

public struct TypechoDeployResult: Sendable {
    public let site: DevSite
    public let visitURL: String
}

public struct HexoRecord: Codable, Identifiable, Hashable, Sendable {
    public var path: String
    public var addedAt: Date
    public var lastGeneratedAt: Date?
    public var siteID: UUID?
    public var previewDomain: String?
    public var lastAction: String?

    public var id: String { path }
}

@MainActor
public final class DevDeployService: ObservableObject {

    public static let shared = DevDeployService()

    @Published public var hexoSites: [HexoRecord] = []
    @Published public var busy = false
    @Published public var statusMessage: String?
    @Published public var lastError: String?
    @Published public var lastWordPressResult: WordPressDeployResult?
    @Published public var lastTypechoResult: TypechoDeployResult?
    @Published public var hexoLogs: [String: String] = [:]

    private let service: DevToolsService
    private let paths: DevToolsPaths
    private let credentialStore: DevDatabaseCredentialStoring
    private let recordFile: URL
    private var hexoStore: [String: String] = [:]

    public init(service: DevToolsService = .shared,
                paths: DevToolsPaths = .default(),
                credentialStore: DevDatabaseCredentialStoring = DevDatabaseKeychainStore()) {
        self.service = service
        self.paths = paths
        self.credentialStore = credentialStore
        self.recordFile = paths.root.appendingPathComponent("hexo-sites.json")
        self.hexoSites = Self.loadRecords(from: recordFile)
    }

    // MARK: - 记录持久化

    private static func loadRecords(from url: URL) -> [HexoRecord] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([HexoRecord].self, from: data)) ?? []
    }

    private func saveRecords() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? FileManager.default.createDirectory(at: recordFile.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? encoder.encode(hexoSites) {
            try? data.write(to: recordFile, options: .atomic)
        }
    }

    // MARK: - WordPress / Typecho

    /// 选一个 Web 服务器（优先运行中），用于新站点。
    private func preferredServer() -> (DevToolKind, DevInstallation)? {
        let kinds: [DevToolKind] = [.nginx, .caddy, .apache]
        var installed: [(DevToolKind, DevInstallation)] = []
        for kind in kinds {
            for item in service.installedInstallations(of: kind) {
                if service.isRunning(item.id) { return (kind, item) }
                installed.append((kind, item))
            }
        }
        return installed.first
    }

    private func preferredInstallation(_ kind: DevToolKind, needRunning: Bool = true) -> DevInstallation? {
        let items = service.installedInstallations(of: kind)
        if let running = items.first(where: { service.isRunning($0.id) }) { return running }
        guard !needRunning else { return nil }
        return items.sorted {
            (SemanticVersion.compare($0.version, $1.version) ?? 0) > 0
        }.first
    }

    /// 确保某个服务在跑：没在跑就启动并等待结果，起不来直接抛错带上状态里的原因。
    private func ensureRunning(_ installation: DevInstallation, label: String) async throws {
        if service.isRunning(installation.id) { return }
        statusMessage = L10n.f("正在启动 {0}…", label)
        await service.start(installation.id)
        let state = service.state(for: installation.id)
        guard state.status == .running else {
            throw DevDeployError.message(state.lastError
                ?? L10n.f("{0} 启动失败，无法完成部署", label))
        }
    }

    private func requirePrerequisites(needDatabase: Bool) throws -> (server: DevInstallation, php: DevInstallation, mysql: DevInstallation?) {
        guard let server = preferredServer()?.1 else {
            throw DevDeployError.message(L10n.t("还没有安装 Web 服务器。请先在「软件包」里安装 Nginx、Caddy 或 Apache。"))
        }
        guard let php = preferredInstallation(.php, needRunning: false) else {
            throw DevDeployError.message(L10n.t("还没有安装 PHP。请先在「软件包」里安装 PHP。"))
        }
        let mysql: DevInstallation?
        if needDatabase {
            guard let db = preferredInstallation(.mysql, needRunning: false) else {
                throw DevDeployError.message(L10n.t("还没有安装 MySQL。请先在「软件包」里安装 MySQL。"))
            }
            mysql = db
        } else {
            mysql = nil
        }
        return (server, php, mysql)
    }

    /// 确保站点目录不覆盖已有内容；已存在非空目录时追加 -2/-3。
    private func allocateSiteDirectory(slug: String) -> URL {
        let fm = FileManager.default
        try? fm.createDirectory(at: paths.sitesDirectory, withIntermediateDirectories: true)
        var candidate = paths.sitesDirectory.appendingPathComponent(slug)
        var index = 2
        while fm.fileExists(atPath: candidate.path) {
            let contents = (try? fm.contentsOfDirectory(atPath: candidate.path)) ?? []
            if contents.isEmpty { break }
            candidate = paths.sitesDirectory.appendingPathComponent("\(slug)-\(index)")
            index += 1
        }
        return candidate
    }

    private func minimalWordPressDatabaseName(prefix: String) -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
        return "\(prefix)_\(hex)"
    }

    private func randomPassword(length: Int = 28) -> String {
        let alphabet = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#%^*-_")
        return String((0..<length).map { _ in alphabet.randomElement()! })
    }

    private func mysqlExecutable(_ installation: DevInstallation) throws -> URL {
        let dir = paths.installationDirectory(for: installation)
        for candidate in ["bin/mysql", "mysql"] {
            let url = dir.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        throw DevDeployError.message(L10n.t("找不到 MySQL 命令行工具，请确认软件包完整"))
    }

    /// 用 mysql 客户端跑一段 SQL（auth 用已保存的 root 密码，没有就空密码）。
    private func runMySQL(_ installation: DevInstallation, sql: String, secrets: [String]) async throws -> String {
        let exe = try mysqlExecutable(installation)
        let socket = paths.runtimeDirectory(kind: .mysql, version: installation.version)
            .appendingPathComponent("mysql.sock").path
        let args = ["--no-defaults",
                    "--protocol=SOCKET",
                    "--socket=\(socket)",
                    "--user=root",
                    "--batch",
                    "--skip-column-names",
                    "--default-character-set=utf8mb4",
                    "--connect-timeout=10"]
        let password = credentialStore.password(for: installation.id) ?? ""
        var env: [String: String] = [:]
        if !password.isEmpty { env["MYSQL_PWD"] = password }
        let result = await DevToolsProcessRunner.run(
            executable: exe, arguments: args,
            workingDirectory: paths.installationDirectory(for: installation),
            environment: env, timeout: 30,
            standardInput: Data(sql.utf8))
        let combined = redact(result.output, secrets: secrets + [password])
        if result.timedOut { throw DevDeployError.message(L10n.t("MySQL 命令执行超时")) }
        guard result.status == 0 else {
            throw DevDeployError.message(L10n.f("创建数据库失败：{0}",
                                                combined.isEmpty ? L10n.f("退出码 {0}", Int(result.status)) : combined))
        }
        return combined
    }

    private func redact(_ text: String, secrets: [String]) -> String {
        var out = text
        for secret in secrets where !secret.isEmpty {
            out = out.replacingOccurrences(of: secret, with: "***")
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func download(_ url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 180
        request.setValue("DeepSleep/1.18 (macOS)", forHTTPHeaderField: "User-Agent")
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw DevDeployError.message(L10n.f("下载失败：{0}", url.absoluteString))
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: tempURL, to: destination)
    }

    private func extractZip(_ zip: URL, into directory: URL) async throws {
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let result = await DevToolsProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/ditto"),
            arguments: ["-x", "-k", zip.path, directory.path], timeout: 180)
        guard result.status == 0 else {
            throw DevDeployError.message(L10n.f("解压失败：{0}", result.output))
        }
    }

    /// 把解压出来的「唯一顶层目录」内容搬到站点根目录；否则原样使用解压目录。
    private func flattenSingleRoot(_ directory: URL, into destination: URL) throws -> URL {
        let fm = FileManager.default
        let children = try fm.contentsOfDirectory(atPath: directory.path)
            .filter { !$0.hasPrefix(".") }
        let root: URL
        if children.count == 1 {
            let only = directory.appendingPathComponent(children[0])
            var isDir: ObjCBool = false
            root = (fm.fileExists(atPath: only.path, isDirectory: &isDir) && isDir.boolValue) ? only : directory
        } else {
            root = directory
        }
        try? fm.removeItem(at: destination)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        for name in try fm.contentsOfDirectory(atPath: root.path) {
            try fm.moveItem(at: root.appendingPathComponent(name),
                            to: destination.appendingPathComponent(name))
        }
        return destination
    }

    /// 一键部署 WordPress。
    public func deployWordPress(name: String, domain: String) async throws -> WordPressDeployResult {
        try await runExclusive {
            lastError = nil
            let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedDomain.isEmpty else { throw DevDeployError.message(L10n.t("请填写域名，例如 blog.test")) }
            let siteName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "WordPress" : name.trimmingCharacters(in: .whitespacesAndNewlines)
            let prereq = try requirePrerequisites(needDatabase: true)
            let mysql = prereq.mysql!

            statusMessage = L10n.t("正在启动 PHP、MySQL 与 Web 服务器…")
            try await ensureRunning(prereq.php, label: "PHP")
            try await ensureRunning(mysql, label: "MySQL")
            try await ensureRunning(prereq.server, label: prereq.server.kind.displayName)

            statusMessage = L10n.t("正在下载 WordPress…")
            let work = paths.root.appendingPathComponent("deploy-tmp-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let zip = work.appendingPathComponent("wordpress.zip")
            try await download(URL(string: "https://wordpress.org/latest.zip")!, to: zip)
            let extracted = work.appendingPathComponent("extracted")
            try await extractZip(zip, into: extracted)

            let slug = HexoProject.slug(trimmedDomain)
            let siteDir = allocateSiteDirectory(slug: slug)
            try flattenSingleRoot(extracted, into: siteDir)
            guard FileManager.default.fileExists(atPath: siteDir.appendingPathComponent("wp-config-sample.php").path)
                    || FileManager.default.fileExists(atPath: siteDir.appendingPathComponent("wp-settings.php").path) else {
                throw DevDeployError.message(L10n.t("WordPress 安装包结构不对，没有找到 wp-settings.php"))
            }

            statusMessage = L10n.t("正在创建数据库与账号…")
            let dbName = minimalWordPressDatabaseName(prefix: "wp")
            let dbUser = minimalWordPressDatabaseName(prefix: "wpuser").replacingOccurrences(of: "_", with: "_")
            let dbPassword = randomPassword()
            let sql = """
            CREATE DATABASE IF NOT EXISTS `\(dbName)` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
            CREATE USER IF NOT EXISTS '\(dbUser)'@'127.0.0.1' IDENTIFIED BY '\(dbPassword)';
            CREATE USER IF NOT EXISTS '\(dbUser)'@'localhost' IDENTIFIED BY '\(dbPassword)';
            GRANT ALL PRIVILEGES ON `\(dbName)`.* TO '\(dbUser)'@'127.0.0.1';
            GRANT ALL PRIVILEGES ON `\(dbName)`.* TO '\(dbUser)'@'localhost';
            FLUSH PRIVILEGES;
            """
            // mysql --batch 成功时不打印 QUERY OK；runMySQL 只以退出码判断成败。
            _ = try await runMySQL(mysql, sql: sql, secrets: [dbPassword])
            let mysqlReader = DevConfigReader(service.resolvedConfig(for: mysql))
            let mysqlPort = mysqlReader.int("port", 3306)
            let dbHost = mysqlPort == 3306 ? "127.0.0.1" : "127.0.0.1:\(mysqlPort)"
            return try await finishWordPress(siteName: siteName, domain: trimmedDomain,
                                             siteDir: siteDir, server: prereq.server, php: prereq.php,
                                             dbName: dbName, dbUser: dbUser, dbPassword: dbPassword,
                                             dbHost: dbHost)
        }
    }

    private func finishWordPress(siteName: String, domain: String, siteDir: URL,
                                 server: DevInstallation, php: DevInstallation,
                                 dbName: String, dbUser: String, dbPassword: String,
                                 dbHost: String) async throws -> WordPressDeployResult {
        statusMessage = L10n.t("正在写入配置并创建站点…")
        let config = wordPressConfig(dbName: dbName, dbUser: dbUser, dbPassword: dbPassword, dbHost: dbHost)
        try config.write(to: siteDir.appendingPathComponent("wp-config.php"), atomically: true, encoding: .utf8)

        let site = try await createSiteIfNeeded(name: siteName, domain: domain,
                                                documentRoot: siteDir.path,
                                                server: server, php: php,
                                                siteType: .php, rewriteFile: "wordpress")
        let serverPort = DevConfigReader(service.resolvedConfig(for: server)).int("httpPort", 80)
        let visit = serverPort == 80 ? "http://\(domain)" : "http://\(domain):\(serverPort)"
        let result = WordPressDeployResult(site: site, dbName: dbName, dbUser: dbUser,
                                           dbPassword: dbPassword, visitURL: visit,
                                           installURL: "\(visit)/wp-admin/install.php")
        lastWordPressResult = result
        statusMessage = L10n.t("WordPress 已部署")
        return result
    }

    private func wordPressConfig(dbName: String, dbUser: String, dbPassword: String, dbHost: String) -> String {
        func esc(_ value: String) -> String {
            value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        }
        let salts = (0..<8).map { _ in randomPassword(length: 64) }
        return """
        <?php
        define('DB_NAME', '\(esc(dbName))');
        define('DB_USER', '\(esc(dbUser))');
        define('DB_PASSWORD', '\(esc(dbPassword))');
        define('DB_HOST', '\(esc(dbHost))');
        define('DB_CHARSET', 'utf8mb4');
        define('DB_COLLATE', '');
        define('AUTH_KEY', '\(esc(salts[0]))');
        define('SECURE_AUTH_KEY', '\(esc(salts[1]))');
        define('LOGGED_IN_KEY', '\(esc(salts[2]))');
        define('NONCE_KEY', '\(esc(salts[3]))');
        define('AUTH_SALT', '\(esc(salts[4]))');
        define('SECURE_AUTH_SALT', '\(esc(salts[5]))');
        define('LOGGED_IN_SALT', '\(esc(salts[6]))');
        define('NONCE_SALT', '\(esc(salts[7]))');
        $table_prefix = 'wp_';
        define('WP_DEBUG', false);
        if ( ! defined('ABSPATH') ) {
            define('ABSPATH', __DIR__ . '/');
        }
        require_once ABSPATH . 'wp-settings.php';
        """
    }

    /// 一键部署 Typecho（不需要数据库预建：安装向导里填写数据库，或使用 SQLite）。
    public func deployTypecho(name: String, domain: String) async throws -> TypechoDeployResult {
        try await runExclusive {
            lastError = nil
            let trimmedDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !trimmedDomain.isEmpty else { throw DevDeployError.message(L10n.t("请填写域名，例如 blog.test")) }
            let siteName = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Typecho" : name.trimmingCharacters(in: .whitespacesAndNewlines)
            let prereq = try requirePrerequisites(needDatabase: false)
            try await ensureRunning(prereq.php, label: "PHP")
            try await ensureRunning(prereq.server, label: prereq.server.kind.displayName)

            statusMessage = L10n.t("正在下载 Typecho…")
            let work = paths.root.appendingPathComponent("deploy-tmp-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: work) }
            let zip = work.appendingPathComponent("typecho.zip")
            try await download(URL(string: "https://github.com/typecho/typecho/releases/latest/download/typecho.zip")!, to: zip)
            let extracted = work.appendingPathComponent("extracted")
            try await extractZip(zip, into: extracted)

            let slug = HexoProject.slug(trimmedDomain)
            let siteDir = allocateSiteDirectory(slug: slug)
            try flattenSingleRoot(extracted, into: siteDir)
            guard FileManager.default.fileExists(atPath: siteDir.appendingPathComponent("index.php").path) else {
                throw DevDeployError.message(L10n.t("Typecho 安装包结构不对，没有找到 index.php"))
            }

            statusMessage = L10n.t("正在创建站点…")
            let site = try await createSiteIfNeeded(name: siteName, domain: trimmedDomain,
                                                    documentRoot: siteDir.path,
                                                    server: prereq.server, php: prereq.php,
                                                    siteType: .php, rewriteFile: nil)
            let serverPort = DevConfigReader(service.resolvedConfig(for: prereq.server)).int("httpPort", 80)
            let visit = serverPort == 80 ? "http://\(trimmedDomain)" : "http://\(trimmedDomain):\(serverPort)"
            let result = TypechoDeployResult(site: site, visitURL: visit)
            lastTypechoResult = result
            statusMessage = L10n.t("Typecho 已部署")
            return result
        }
    }

    private func createSiteIfNeeded(name: String, domain: String, documentRoot: String,
                                   server: DevInstallation, php: DevInstallation,
                                   siteType: DevSiteType, rewriteFile: String?) async throws -> DevSite {
        if let existing = service.sites.first(where: { $0.domain.lowercased() == domain.lowercased() }) {
            var updated = existing
            updated.name = name
            updated.documentRoot = documentRoot
            updated.serverInstallationID = server.id
            updated.phpInstallationID = php.id
            updated.siteType = siteType
            updated.protocolMode = .http
            if let rewriteFile, updated.rewriteRuleFileID == nil {
                updated.rewriteRuleFileID = rewriteFile
            }
            try await service.updateSite(updated)
            return updated
        }
        var site = DevSite(
            name: name,
            domain: domain,
            documentRoot: documentRoot,
            serverInstallationID: server.id,
            phpInstallationID: php.id,
            protocolMode: .http,
            siteType: siteType,
            certificateMode: .automatic)
        site.rewriteRuleFileID = rewriteFile
        return try await service.addSite(site)
    }

    // MARK: - Hexo

    public func addHexoProject(atPath path: String) throws {
        let standardized = URL(fileURLWithPath: path).standardizedFileURL.path
        guard let info = HexoProject.inspect(path: standardized) else {
            throw DevDeployError.message(L10n.f("这不是 Hexo 项目目录（需要 package.json 含 hexo 且存在 _config.yml）：{0}", standardized))
        }
        guard !hexoSites.contains(where: { $0.path == standardized }) else { return }
        var record = HexoRecord(path: standardized, addedAt: Date())
        record.previewDomain = defaultPreviewDomain(for: info)
        hexoSites.append(record)
        saveRecords()
    }

    public func removeHexoProject(_ record: HexoRecord) {
        hexoSites.removeAll { $0.id == record.id }
        hexoLogs[record.id] = nil
        saveRecords()
    }

    public func refreshHexoSites() {
        guard !hexoSites.isEmpty else { return }
        // 目录被删了的话保留记录并在 UI 标出「目录不存在」，不静默删除用户配置。
        objectWillChange.send()
    }

    private func defaultPreviewDomain(for info: HexoProjectInfo) -> String {
        let base = HexoProject.slug(info.title)
        let domain = "\(base).test"
        if service.sites.contains(where: { $0.domain.lowercased() == domain }) {
            return "\(base)-\(UUID().uuidString.prefix(4).lowercased()).test"
        }
        return domain
    }

    private func nodeInstallation() -> DevInstallation? {
        let nodes = service.installedInstallations(of: .node)
        return nodes.sorted {
            (SemanticVersion.compare($0.version, $1.version) ?? 0) > 0
        }.first
    }

    private func gitExecutable() -> URL? {
        if let installed = service.installedInstallations(of: .git).first,
           let binary = DevToolSpec.resolveBinary(for: .git, in: paths.installationDirectory(for: installed)) {
            return binary
        }
        let system = URL(fileURLWithPath: "/usr/bin/git")
        return FileManager.default.isExecutableFile(atPath: system.path) ? system : nil
    }

    private func pathEnvironment(extraBinDirectories: [URL]) -> [String: String] {
        let existing = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let prefixes = extraBinDirectories.map(\.path)
        return ["PATH": (prefixes + [existing]).joined(separator: ":")]
    }

    private func logHexo(_ id: String, _ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        hexoLogs[id] = trimmed.isEmpty ? nil : trimmed
    }

    /// 运行 `npx --yes hexo <subcommand>`（使用目录里的本地 hexo，不存在时临时下载 hexo-cli）。
    private func runHexo(record: HexoRecord, args: [String], timeout: TimeInterval) async throws -> DevToolsCommandResult {
        guard let node = nodeInstallation() else {
            throw DevDeployError.message(L10n.t("还没有安装 Node.js。请先在「软件包」里安装 Node.js 再使用 Hexo 功能。"))
        }
        let nodeDir = paths.installationDirectory(for: node)
        let npx = nodeDir.appendingPathComponent("bin/npx")
        guard FileManager.default.isExecutableFile(atPath: npx.path) else {
            throw DevDeployError.message(L10n.t("这个 Node.js 安装里没有 npx，无法执行 Hexo 命令。"))
        }
        let project = URL(fileURLWithPath: record.path)
        let env = pathEnvironment(extraBinDirectories: [nodeDir.appendingPathComponent("bin")])
        let result = await DevToolsProcessRunner.run(
            executable: npx,
            arguments: ["--yes", "hexo"] + args,
            workingDirectory: project,
            environment: env,
            timeout: timeout)
        return result
    }

    private func updateRecord(_ record: HexoRecord, mutate: (inout HexoRecord) -> Void) {
        guard let index = hexoSites.firstIndex(where: { $0.id == record.id }) else { return }
        mutate(&hexoSites[index])
        saveRecords()
    }

    /// 新建 Hexo 项目（在选定的父目录里 `hexo init <name>`）。
    public func createHexoProject(parentDirectory: URL, name: String) async throws -> HexoRecord {
        try await runExclusive {
            lastError = nil
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.contains("/"), !trimmed.contains(":"), trimmed != ".." else {
                throw DevDeployError.message(L10n.t("项目名不合法（不能为空，不能含 / 或 :）"))
            }
            guard let node = nodeInstallation() else {
                throw DevDeployError.message(L10n.t("还没有安装 Node.js。请先在「软件包」里安装 Node.js。"))
            }
            let nodeDir = paths.installationDirectory(for: node)
            let npx = nodeDir.appendingPathComponent("bin/npx")
            guard FileManager.default.isExecutableFile(atPath: npx.path) else {
                throw DevDeployError.message(L10n.t("这个 Node.js 安装里没有 npx。"))
            }
            statusMessage = L10n.f("正在创建 Hexo 项目 {0}…", trimmed)
            let env = pathEnvironment(extraBinDirectories: [nodeDir.appendingPathComponent("bin")])
            let result = await DevToolsProcessRunner.run(
                executable: npx,
                arguments: ["--yes", "hexo-cli", "init", trimmed],
                workingDirectory: parentDirectory,
                environment: env,
                timeout: 600)
            guard result.status == 0 else {
                throw DevDeployError.message(L10n.f("hexo init 失败：{0}", result.output))
            }
            let path = parentDirectory.appendingPathComponent(trimmed).standardizedFileURL.path
            guard let info = HexoProject.inspect(path: path) else {
                throw DevDeployError.message(L10n.t("hexo init 结束后没有找到合法的 Hexo 项目目录"))
            }
            var record = HexoRecord(path: path, addedAt: Date())
            record.previewDomain = defaultPreviewDomain(for: info)
            record.lastAction = L10n.t("已创建")
            if !hexoSites.contains(where: { $0.id == record.id }) { hexoSites.append(record) }
            saveRecords()
            logHexo(record.id, result.output)
            statusMessage = L10n.f("已创建 Hexo 项目 {0}", trimmed)
            return record
        }
    }

    /// 生成静态文件（`hexo generate`）。
    public func generateHexo(_ record: HexoRecord) async throws -> Date {
        guard HexoProject.isHexoProject(atPath: record.path) else {
            throw DevDeployError.message(L10n.f("目录不存在或已不是 Hexo 项目：{0}", record.path))
        }
        lastError = nil
        statusMessage = L10n.f("正在生成 {0}…", (record.path as NSString).lastPathComponent)
        let result = try await runHexo(record: record, args: ["generate"], timeout: 600)
        let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        logHexo(record.id, output)
        guard result.status == 0 else {
            throw DevDeployError.message(L10n.f("hexo generate 失败：{0}",
                                                output.isEmpty ? L10n.f("退出码 {0}", Int(result.status)) : output))
        }
        let now = Date()
        updateRecord(record) { rec in
            rec.lastGeneratedAt = now
            rec.lastAction = L10n.t("已生成静态文件")
        }
        statusMessage = L10n.t("Hexo 静态文件已生成")
        return now
    }

    /// 生成并挂到一个已安装 Web 服务器的静态站点上（域名默认 `<slug>.test`）。
    public func previewHexo(_ record: HexoRecord, domain: String? = nil) async throws -> DevSite {
        _ = try await generateHexo(record)
        let publicDir = (record.path as NSString).appendingPathComponent("public")
        guard FileManager.default.fileExists(atPath: publicDir) else {
            throw DevDeployError.message(L10n.t("生成完成但没有 public 目录，请检查 _config.yml 的 public_dir 设置。"))
        }
        guard let server = preferredServer()?.1 else {
            throw DevDeployError.message(L10n.t("还没有安装 Web 服务器。请先在「软件包」里安装 Nginx、Caddy 或 Apache后再预览。"))
        }
        try await ensureRunning(server, label: server.kind.displayName)

        let info = HexoProject.inspect(path: record.path)
        let title = info?.title ?? (record.path as NSString).lastPathComponent
        let fallbackTitle = info?.title ?? (record.path as NSString).lastPathComponent
        let fallbackDomain = "\(HexoProject.slug(fallbackTitle)).test"
        let desiredDomain = (domain?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            ?? record.previewDomain ?? fallbackDomain

        let site: DevSite
        if let siteID = record.siteID, let existing = service.sites.first(where: { $0.id == siteID }) {
            var updated = existing
            updated.documentRoot = publicDir
            updated.serverInstallationID = server.id
            updated.name = title
            updated.siteType = .staticSite
            updated.rewriteRuleFileID = nil
            updated.phpInstallationID = nil
            try await service.updateSite(updated)
            site = updated
        } else {
            var newSite = DevSite(
                name: title,
                domain: desiredDomain,
                documentRoot: publicDir,
                serverInstallationID: server.id,
                protocolMode: .http,
                siteType: .staticSite,
                certificateMode: .automatic)
            newSite.rewriteRuleFileID = nil
            site = try await service.addSite(newSite)
            updateRecord(record) { rec in
                rec.siteID = site.id
                rec.previewDomain = desiredDomain
                rec.lastAction = L10n.t("已挂到本地预览")
            }
        }
        updateRecord(record) { rec in
            rec.siteID = site.id
            rec.previewDomain = site.domain
            rec.lastAction = L10n.t("已挂到本地预览")
        }
        statusMessage = L10n.f("预览已就绪：http://{0}", site.domain)
        return site
    }

    /// 把 Hexo 项目提交并推送到已配置的 Git 远端（只在项目本身已经是 git 仓库时）。
    public func gitDeployHexo(_ record: HexoRecord) async throws -> String {
        guard FileManager.default.fileExists(atPath: (record.path as NSString).appendingPathComponent(".git")) else {
            throw DevDeployError.message(L10n.t("这个项目目录还不是 git 仓库，请先在项目里执行 git init 并添加 remote。"))
        }
        guard let git = gitExecutable() else {
            throw DevDeployError.message(L10n.t("找不到 git。请在「软件包」里安装 Git，或安装 Xcode 命令行工具。"))
        }
        lastError = nil
        let project = URL(fileURLWithPath: record.path)
        var transcript: [String] = []

        func run(_ args: [String], timeout: TimeInterval = 180) async -> DevToolsCommandResult {
            await DevToolsProcessRunner.run(executable: git, arguments: args,
                                            workingDirectory: project, timeout: timeout)
        }

        // 部署前先确认有没有远端；没有远端时不产生本地提交，保持仓库原样。
        let remotes = await run(["remote"])
        let remoteNames = remotes.output.split(separator: "\n").map { String($0).trimmingCharacters(in: .whitespaces) }
        guard !remoteNames.isEmpty else {
            logHexo(record.id, remotes.output)
            throw DevDeployError.message(L10n.t("这个仓库没有配置 git remote，已停止（未推送）。请先执行 git remote add origin <仓库地址>。"))
        }

        statusMessage = L10n.t("正在提交改动…")
        _ = await run(["add", "-A"])
        let commit = await run(["commit", "-m", "Deep Sleep: update Hexo blog"])
        transcript.append(commit.output)
        let commitOK = commit.status == 0
            || (commit.output.lowercased().contains("nothing to commit"))
            || (commit.output.lowercased().contains("nothing added to commit"))

        guard commitOK else {
            logHexo(record.id, transcript.joined(separator: "\n"))
            throw DevDeployError.message(L10n.f("git commit 失败：{0}", commit.output))
        }

        statusMessage = L10n.f("正在推送到 {0}…", remoteNames[0])
        let branchResult = await run(["rev-parse", "--abbrev-ref", "HEAD"])
        let branch = branchResult.output.trimmingCharacters(in: .whitespacesAndNewlines)
        let push = await run(["push", "origin", branch], timeout: 300)
        transcript.append(push.output)
        logHexo(record.id, transcript.joined(separator: "\n"))
        guard push.status == 0 else {
            throw DevDeployError.message(L10n.f("git push 失败：{0}", push.output))
        }
        updateRecord(record) { rec in
            rec.lastAction = L10n.f("已推送到 {0}", remoteNames[0])
        }
        statusMessage = L10n.t("Hexo 已推送到远端")
        return transcript.joined(separator: "\n")
    }

    // MARK: - 互斥执行

    private func runExclusive<T>(_ body: () async throws -> T) async throws -> T {
        if busy { throw DevDeployError.message(L10n.t("有另一个部署任务正在进行，请稍候再试。")) }
        busy = true
        statusMessage = nil
        defer {
            busy = false
            statusMessage = nil
        }
        do {
            return try await body()
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }
}

public struct DevDeployError: LocalizedError, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public static func message(_ text: String) -> DevDeployError { DevDeployError(text) }
    public var errorDescription: String? { message }
}
