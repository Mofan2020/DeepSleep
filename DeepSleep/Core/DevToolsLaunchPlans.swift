//
//  DevToolsLaunchPlans.swift
//  Deep Sleep
//
//  由「安装记录 + 配置值 + 站点」生成具体的启动计划：
//  可执行文件、参数、环境变量、要写出的配置文件、就绪判定。
//
//  配置文件全部由代码生成（用户可以在界面里改成原始文件，改过之后以原始文件为准）。
//

import Foundation

public struct DevConfigFile: Sendable, Equatable {
    public var relativePath: String
    public var content: String
    public var mode: UInt16

    public init(relativePath: String, content: String, mode: UInt16 = 0o644) {
        self.relativePath = relativePath
        self.content = content
        self.mode = mode
    }
}

public struct DevSiteCertificateFiles: Sendable {
    public var certificatePath: String
    public var privateKeyPath: String

    public init(certificatePath: String, privateKeyPath: String) {
        self.certificatePath = certificatePath
        self.privateKeyPath = privateKeyPath
    }
}

public struct DevSpecContext: Sendable {
    /// 已配置的站点（只取属于本 Web 服务器的）。
    public var sites: [DevSite]
    /// 站点证书文件（站点 id → 证书与私钥路径）。
    public var siteCertificates: [UUID: DevSiteCertificateFiles]
    /// PHP-FPM 地址，形如 `127.0.0.1:9000`（单站点兼容用）。
    public var phpFPMEndpoint: String?
    /// 每个站点单独指定的 PHP-FPM 地址（站点 id → 地址）。
    public var phpEndpointBySite: [UUID: String]
    /// 站点根目录（每个站点一个子目录）。
    public var sitesRoot: URL
    /// 外部端口 → 服务器实际监听的内部端口（80→8080、443→8443 等，由助手转发）。
    public var portMap: [Int: Int]
    /// 旧的单值覆盖字段（保留兼容，等价于 portMap 的特例）。
    public var httpPortOverride: Int?
    public var httpsPortOverride: Int?
    /// nginx 直接监听低端口（由特权助手以 root 启动，不需要助手转发）。
    public var directListen: Bool
    /// PostgreSQL 是否已经设置密码；设置后 pg_hba.conf 改为 scram-sha-256，不再 trust。
    public var postgresPasswordRequired: Bool

    public init(sites: [DevSite] = [],
                siteCertificates: [UUID: DevSiteCertificateFiles] = [:],
                phpFPMEndpoint: String? = nil,
                phpEndpointBySite: [UUID: String] = [:],
                sitesRoot: URL,
                portMap: [Int: Int] = [:],
                httpPortOverride: Int? = nil,
                httpsPortOverride: Int? = nil,
                directListen: Bool = false,
                postgresPasswordRequired: Bool = false) {
        self.sites = sites
        self.siteCertificates = siteCertificates
        self.phpFPMEndpoint = phpFPMEndpoint
        self.phpEndpointBySite = phpEndpointBySite
        self.sitesRoot = sitesRoot
        self.portMap = portMap
        self.httpPortOverride = httpPortOverride
        self.httpsPortOverride = httpsPortOverride
        self.directListen = directListen
        self.postgresPasswordRequired = postgresPasswordRequired
    }

    /// 某个外部端口在服务器配置里实际监听的端口。
    public func listenPort(_ external: Int, override: Int? = nil) -> Int {
        if let override { return override }
        return portMap[external] ?? external
    }
}

public struct DevLaunchPlan: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var environment: [String: String]
    public var workingDirectory: URL
    public var configFiles: [DevConfigFile]
    public var logFile: URL
    public var readiness: DevReadiness
    public var pidFile: URL?

    public init(executable: URL,
                arguments: [String],
                environment: [String: String] = [:],
                workingDirectory: URL,
                configFiles: [DevConfigFile] = [],
                logFile: URL,
                readiness: DevReadiness = .immediate,
                pidFile: URL? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.configFiles = configFiles
        self.logFile = logFile
        self.readiness = readiness
        self.pidFile = pidFile
    }
}

public enum DevToolsLaunchPlans {

    /// PostgreSQL 的认证方式：设置密码前保持本机免密，设置密码后本机与回环都要求 scram-sha-256。
    public static func postgresHBA(requirePassword: Bool) -> String {
        let method = requirePassword ? "scram-sha-256" : "trust"
        return """
        local   all   all                  \(method)
        host    all   all   127.0.0.1/32    \(method)
        host    all   all   ::1/128         \(method)
        """
    }

    public static func plan(for installation: DevInstallation,
                            paths: DevToolsPaths,
                            context: DevSpecContext) throws -> DevLaunchPlan {
        let kind = installation.kind
        let installDir = paths.installationDirectory(for: installation)
        let configDir = paths.configDirectory(kind: kind, version: installation.version)
        let dataDir = paths.dataDirectory(kind: kind, version: installation.version)
        let logDir = paths.logsDirectory(kind: kind, version: installation.version)
        let runtimeDir = paths.runtimeDirectory(kind: kind, version: installation.version)
        let schema = DevToolSpec.schema(for: kind)
        let values = DevConfigValidation.resolvedValues(installation: installation, schema: schema)
        let reader = DevConfigReader(values)

        guard let executable = DevToolSpec.resolveBinary(for: kind, in: installDir) else {
            throw DevToolsError.missingExecutable(installDir.path)
        }

        switch kind {
        case .postgres:
            let port = reader.int("port", 5432)
            let listen = reader.string("listen", "127.0.0.1")
            let conf = """
            port = \(port)
            listen_addresses = '\(listen)'
            unix_socket_directories = '\(runtimeDir.path)'
            max_connections = \(reader.int("maxConnections", 100))
            shared_buffers = \(reader.string("sharedBuffers", "128MB"))
            logging_collector = off
            log_destination = 'stderr'
            log_min_messages = warning
            """
            let hba = postgresHBA(requirePassword: context.postgresPasswordRequired)
            return DevLaunchPlan(
                executable: executable,
                arguments: ["-D", dataDir.path,
                            "-c", "config_file=\(configDir.path)/postgresql.conf",
                            "-c", "hba_file=\(configDir.path)/pg_hba.conf"],
                environment: ["PGDATA": dataDir.path],
                workingDirectory: installDir,
                configFiles: [
                    DevConfigFile(relativePath: "postgresql.conf", content: conf),
                    DevConfigFile(relativePath: "pg_hba.conf", content: hba)
                ],
                logFile: logDir.appendingPathComponent("postgres.log"),
                readiness: .tcp(host: listen == "0.0.0.0" ? "127.0.0.1" : listen, port: port, timeout: 25),
                pidFile: runtimeDir.appendingPathComponent("postgres.pid"))

        case .mysql:
            let port = reader.int("port", 3306)
            let bind = reader.string("bind", "127.0.0.1")
            let conf = """
            [mysqld]
            basedir = \(installDir.path)
            datadir = \(dataDir.path)
            port = \(port)
            bind-address = \(bind)
            socket = \(runtimeDir.path)/mysql.sock
            pid-file = \(runtimeDir.path)/mysql.pid
            log-error = \(logDir.path)/mysql-error.log
            skip-name-resolve
            max_connections = \(reader.int("maxConnections", 151))
            innodb_buffer_pool_size = \(reader.string("bufferPool", "128M"))
            character-set-server = utf8mb4
            collation-server = utf8mb4_0900_ai_ci
            """
            return DevLaunchPlan(
                executable: executable,
                arguments: ["--defaults-file=\(configDir.path)/my.cnf"],
                environment: ["MYSQL_HOME": installDir.path],
                workingDirectory: installDir,
                configFiles: [DevConfigFile(relativePath: "my.cnf", content: conf)],
                logFile: logDir.appendingPathComponent("mysqld.log"),
                readiness: .tcp(host: bind == "0.0.0.0" ? "127.0.0.1" : bind, port: port, timeout: 40),
                pidFile: runtimeDir.appendingPathComponent("mysql.pid"))

        case .redis:
            let port = reader.int("port", 6379)
            let bind = reader.string("bind", "127.0.0.1")
            var lines = [
                "bind \(bind)",
                "port \(port)",
                "dir \(redisQuote(dataDir.path))",
                "dbfilename dump.rdb",
                "databases \(reader.int("databases", 16))",
                "maxmemory \(reader.string("maxMemory", "0"))",
                "appendonly \(reader.bool("appendOnly") ? "yes" : "no")",
                "daemonize no",
                "protected-mode yes",
                "logfile \"\"",
                "pidfile \(redisQuote(runtimeDir.path + "/redis.pid"))"
            ]
            let password = reader.string("requirePass")
            if !password.isEmpty { lines.append("requirepass \(password)") }
            return DevLaunchPlan(
                executable: executable,
                arguments: ["\(configDir.path)/redis.conf"],
                workingDirectory: dataDir,
                configFiles: [DevConfigFile(relativePath: "redis.conf",
                                            content: lines.joined(separator: "\n") + "\n",
                                            mode: password.isEmpty ? 0o644 : 0o600)],
                logFile: logDir.appendingPathComponent("redis.log"),
                readiness: .tcp(host: bind == "0.0.0.0" ? "127.0.0.1" : bind, port: port, timeout: 15),
                pidFile: runtimeDir.appendingPathComponent("redis.pid"))

        case .mailpit:
            let smtpPort = reader.int("smtpPort", 1025)
            let httpPort = reader.int("httpPort", 8025)
            let bind = reader.string("bind", "127.0.0.1")
            return DevLaunchPlan(
                executable: executable,
                arguments: ["--smtp", "\(bind):\(smtpPort)",
                            "--listen", "\(bind):\(httpPort)",
                            "--database", "\(dataDir.path)/mailpit.db",
                            "--max", "\(reader.int("maxMessages", 5000))"],
                workingDirectory: dataDir,
                logFile: logDir.appendingPathComponent("mailpit.log"),
                readiness: .tcp(host: bind == "0.0.0.0" ? "127.0.0.1" : bind, port: httpPort, timeout: 15))

        case .llamaCpp:
            let model = reader.string("modelPath")
            guard !model.isEmpty else { throw DevToolsError.validation([L10n.t("请先选择模型文件")]) }
            let port = reader.int("port", 8080)
            let host = reader.string("host", "127.0.0.1")
            var arguments = ["-m", model,
                             "--host", host,
                             "--port", "\(port)",
                             "-c", "\(reader.int("contextSize", 4096))",
                             "-ngl", "\(reader.int("gpuLayers", -1))",
                             "-t", "\(reader.int("threads", 4))"]
            let extra = reader.string("extraArgs").split(separator: " ").map(String.init)
            arguments.append(contentsOf: extra)
            return DevLaunchPlan(
                executable: executable,
                arguments: arguments,
                workingDirectory: installDir,
                logFile: logDir.appendingPathComponent("llama-server.log"),
                readiness: .tcp(host: host == "0.0.0.0" ? "127.0.0.1" : host, port: port, timeout: 90))

        case .mlx:
            let model = reader.string("model")
            let port = reader.int("port", 8080)
            let host = reader.string("host", "127.0.0.1")
            return DevLaunchPlan(
                executable: executable,
                arguments: ["-m", "mlx_lm.server",
                            "--model", model,
                            "--host", host,
                            "--port", "\(port)"],
                environment: ["HF_ENDPOINT": "https://hf-mirror.com",
                              "XDG_CACHE_HOME": "\(dataDir.path)/cache"],
                workingDirectory: dataDir,
                logFile: logDir.appendingPathComponent("mlx-server.log"),
                readiness: .tcp(host: host == "0.0.0.0" ? "127.0.0.1" : host, port: port, timeout: 120))

        case .nginx:
            return try nginxPlan(installation: installation,
                             paths: paths,
                             context: context,
                             installDir: installDir,
                             configDir: configDir,
                             logDir: logDir,
                             runtimeDir: runtimeDir,
                             reader: reader,
                             executable: executable)

        case .caddy:
            let defaultHTTP = reader.int("httpPort", 80)
            let defaultHTTPS = reader.int("httpsPort", 443)
            var siteFiles: [DevConfigFile] = []
            for site in context.sites {
                let content = try renderSiteFile(for: site, serverKind: .caddy,
                                                 defaultHTTPPort: defaultHTTP,
                                                 defaultHTTPSPort: defaultHTTPS,
                                                 context: context)
                siteFiles.append(DevConfigFile(relativePath: siteFileRelativePath(for: site, serverKind: .caddy),
                                               content: content))
            }
            var mainParts: [String] = ["""
            {
            \tauto_https off
            \tadmin off
            }
            """]
            if context.sites.isEmpty {
                let port = context.listenPort(defaultHTTP, override: context.httpPortOverride)
                mainParts.append("""
                http://127.0.0.1:\(port) {
                \trespond 404
                }
                """)
            } else {
                mainParts.append("import \(configDir.path)/sites/*.caddy")
            }
            let caddyfile = mainParts.joined(separator: "\n\n") + "\n"
            return DevLaunchPlan(
                executable: executable,
                arguments: ["run", "--config", "\(configDir.path)/Caddyfile", "--adapter", "caddyfile"],
                environment: ["XDG_DATA_HOME": "\(dataDir.path)/caddy",
                              "XDG_CONFIG_HOME": "\(dataDir.path)/caddy-config"],
                workingDirectory: installDir,
                configFiles: [DevConfigFile(relativePath: "Caddyfile", content: caddyfile)] + siteFiles,
                logFile: logDir.appendingPathComponent("caddy.log"),
                readiness: .tcp(host: "127.0.0.1",
                                port: primaryListenPort(sites: context.sites,
                                                        defaultHTTPPort: defaultHTTP,
                                                        defaultHTTPSPort: defaultHTTPS,
                                                        context: context),
                                timeout: 20))

        case .apache:
            return try apachePlan(installation: installation,
                              paths: paths,
                              context: context,
                              installDir: installDir,
                              configDir: configDir,
                              logDir: logDir,
                              runtimeDir: runtimeDir,
                              reader: reader,
                              executable: executable)

        case .php:
            let port = reader.int("port", 9000)
            let bind = reader.string("bind", "127.0.0.1")
            let pmMode = reader.string("pmMode", "dynamic")
            let maxRequests = reader.int("pmMaxRequests", 0)
            let requestTimeout = reader.int("requestTerminateTimeout", 60)
            var iniLines: [String] = [
                "memory_limit = \(reader.string("memoryLimit", "128M"))",
                "upload_max_filesize = \(reader.string("uploadMaxFilesize", "2M"))",
                "post_max_size = \(reader.string("postMaxSize", "8M"))",
                "max_execution_time = \(reader.int("maxExecutionTime", 30))",
                "max_input_time = \(reader.int("maxInputTime", 60))",
                "max_input_vars = \(reader.int("maxInputVars", 1000))",
                "display_errors = \(reader.bool("displayErrors", true) ? "On" : "Off")",
                "display_startup_errors = \(reader.bool("displayStartupErrors", false) ? "On" : "Off")",
                "log_errors = \(reader.bool("logErrors", true) ? "On" : "Off")",
                "error_reporting = \(reader.string("errorReporting", "E_ALL"))",
                "date.timezone = \(reader.string("dateTimezone", "Asia/Shanghai"))",
                "default_charset = \"\(reader.string("defaultCharset", "UTF-8"))\"",
                "expose_php = \(reader.bool("exposePhp", false) ? "On" : "Off")",
                "allow_url_fopen = \(reader.bool("allowUrlFopen", true) ? "On" : "Off")",
                "file_uploads = \(reader.bool("fileUploads", true) ? "On" : "Off")",
                "session.gc_maxlifetime = \(reader.int("sessionGcMaxLifetime", 1440))",
                "session.cookie_httponly = \(reader.bool("sessionCookieHttpOnly", true) ? "1" : "0")",
                "session.cookie_secure = \(reader.bool("sessionCookieSecure", false) ? "1" : "0")",
                "opcache.enable = \(reader.bool("opcacheEnable", true) ? "1" : "0")",
                "opcache.enable_cli = \(reader.bool("opcacheEnable", true) ? "1" : "0")",
                "opcache.memory_consumption = \(reader.int("opcacheMemory", 128))",
                "opcache.max_accelerated_files = \(reader.int("opcacheMaxFiles", 10000))"
            ]
            let sessionSavePath = reader.string("sessionSavePath", "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sessionSavePath.isEmpty {
                iniLines.append("session.save_path = \"\(sessionSavePath)\"")
            }
            let disabledFunctions = reader.string("disableFunctions", "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !disabledFunctions.isEmpty {
                iniLines.append("disable_functions = \(disabledFunctions)")
            }
            // PHP 模块管理：只写嵌入发行版里的动态扩展（.so）；静态编译进二进制的模块无法在 ini 里开关。
            let enabledExtensions = reader.string("phpEnabledExtensions", "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            for ext in enabledExtensions {
                iniLines.append("extension=\(ext)")
            }
            let extraIni = reader.string("extraIni", "")
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            iniLines.append(contentsOf: extraIni)

            var fpmLines: [String] = [
                "[global]",
                "pid = \(runtimeDir.path)/php-fpm.pid",
                "error_log = \(logDir.path)/php-fpm-error.log",
                "daemonize = no",
                "",
                "[www]",
                "listen = \(bind):\(port)",
                "pm = \(["dynamic", "ondemand", "static"].contains(pmMode) ? pmMode : "dynamic")",
                "pm.max_children = \(reader.int("pmMaxChildren", 5))"
            ]
            if pmMode == "dynamic" {
                fpmLines.append("pm.start_servers = \(reader.int("pmStartServers", 2))")
                fpmLines.append("pm.min_spare_servers = \(reader.int("pmMinSpareServers", 1))")
                fpmLines.append("pm.max_spare_servers = \(reader.int("pmMaxSpareServers", 3))")
            } else if pmMode == "ondemand" {
                fpmLines.append("pm.process_idle_timeout = 10s")
            }
            if maxRequests > 0 {
                fpmLines.append("pm.max_requests = \(maxRequests)")
            }
            if requestTimeout > 0 {
                fpmLines.append("request_terminate_timeout = \(requestTimeout)s")
            }
            fpmLines.append(contentsOf: [
                "catch_workers_output = yes",
                "clear_env = no",
                "security.limit_extensions = .php"
            ])
            let ini = iniLines.joined(separator: "\n") + "\n"
            let fpm = fpmLines.joined(separator: "\n") + "\n"
            return DevLaunchPlan(
                executable: executable,
                arguments: ["--nodaemonize",
                            "--fpm-config", "\(configDir.path)/php-fpm.conf",
                            "--php-ini", "\(configDir.path)/php.ini"],
                workingDirectory: installDir,
                configFiles: [
                    DevConfigFile(relativePath: "php.ini", content: ini),
                    DevConfigFile(relativePath: "php-fpm.conf", content: fpm)
                ],
                logFile: logDir.appendingPathComponent("php-fpm.log"),
                readiness: .tcp(host: bind == "0.0.0.0" ? "127.0.0.1" : bind, port: port, timeout: 20),
                pidFile: runtimeDir.appendingPathComponent("php-fpm.pid"))

        case .cloudflared:
            // 「内网穿透」页面维护的命名隧道配置优先：有 config.yml 时以 --config 启动。
            let managedConfig = paths.root.appendingPathComponent("cloudflared/config.yml")
            if FileManager.default.fileExists(atPath: managedConfig.path) {
                return DevLaunchPlan(
                    executable: executable,
                    arguments: ["tunnel", "--no-autoupdate", "--config", managedConfig.path, "run"],
                    environment: [:],
                    workingDirectory: installDir,
                    logFile: logDir.appendingPathComponent("cloudflared.log"),
                    readiness: .immediate)
            }
            let mode = reader.string("mode", "quick")
            let token = reader.string("token")
            var arguments = ["tunnel", "--no-autoupdate"]
            var environment: [String: String] = [:]
            if mode == "token" {
                guard !token.isEmpty else { throw DevToolsError.validation([L10n.t("命名隧道需要填写令牌")]) }
                arguments.append("run")
                arguments.append("--token")
                arguments.append(token)
            } else {
                arguments.append("--url")
                arguments.append(reader.string("originURL", "http://127.0.0.1:8080"))
            }
            return DevLaunchPlan(
                executable: executable,
                arguments: arguments,
                environment: environment,
                workingDirectory: installDir,
                logFile: logDir.appendingPathComponent("cloudflared.log"),
                readiness: .immediate)

        case .frp:
            let role = reader.string("role", "client")
            let token = reader.string("authToken")
            let config: String
            let binary: URL
            if role == "server" {
                binary = resolveFirst(["bin/frps", "frps"], in: installDir) ?? executable
                var lines = ["bindPort = \(reader.int("bindPort", 7000))"]
                if !token.isEmpty {
                    lines.append("auth.method = \"token\"")
                    lines.append("auth.token = \"\(token)\"")
                }
                config = lines.joined(separator: "\n") + "\n"
            } else {
                binary = resolveFirst(["bin/frpc", "frpc"], in: installDir) ?? executable
                var lines = ["serverAddr = \"\(reader.string("serverAddress", "127.0.0.1"))\"",
                             "serverPort = \(reader.int("bindPort", 7000))"]
                if !token.isEmpty {
                    lines.append("auth.method = \"token\"")
                    lines.append("auth.token = \"\(token)\"")
                }
                lines.append("")
                lines.append("[[proxies]]")
                lines.append("name = \"\(reader.string("proxyName", "web"))\"")
                lines.append("type = \"tcp\"")
                lines.append("localIP = \"\(reader.string("localHost", "127.0.0.1"))\"")
                lines.append("localPort = \(reader.int("localPort", 8080))")
                lines.append("remotePort = \(reader.int("remotePort", 6000))")
                config = lines.joined(separator: "\n") + "\n"
            }
            let fileName = role == "server" ? "frps.toml" : "frpc.toml"
            return DevLaunchPlan(
                executable: binary,
                arguments: ["-c", "\(configDir.path)/\(fileName)"],
                workingDirectory: installDir,
                configFiles: [DevConfigFile(relativePath: fileName, content: config,
                                            mode: token.isEmpty ? 0o644 : 0o600)],
                logFile: logDir.appendingPathComponent("frp.log"),
                readiness: role == "server"
                    ? .tcp(host: "127.0.0.1", port: reader.int("bindPort", 7000), timeout: 15)
                    : .immediate)

        case .dnsmasq:
            let listen = reader.string("listen", "127.0.0.1")
            var lines = ["port=\(reader.int("dnsPort", 5353))",
                         "listen-address=\(listen)",
                         "bind-interfaces",
                         "no-resolv",
                         "server=\(reader.string("upstream1", "223.5.5.5"))"]
            let second = reader.string("upstream2")
            if !second.isEmpty { lines.append("server=\(second)") }
            lines.append("cache-size=\(reader.int("cacheSize", 1000))")
            lines.append("log-facility=-")
            return DevLaunchPlan(
                executable: executable,
                arguments: ["--conf-file=\(configDir.path)/dnsmasq.conf", "--no-daemon"],
                workingDirectory: dataDir,
                configFiles: [DevConfigFile(relativePath: "dnsmasq.conf", content: lines.joined(separator: "\n") + "\n")],
                logFile: logDir.appendingPathComponent("dnsmasq.log"),
                readiness: .immediate)

        case .node, .go, .dotnet, .python, .git, .composer, .imagemagick, .sqlite, .wpCli,
             .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf, .acmeSh:
            throw DevToolsError.unsupported(L10n.f("{0} 不是常驻服务", installation.kind.displayName))
        }
    }

    // MARK: - nginx

    private static func nginxPlan(installation: DevInstallation,
                                  paths: DevToolsPaths,
                                  context: DevSpecContext,
                                  installDir: URL,
                                  configDir: URL,
                                  logDir: URL,
                                  runtimeDir: URL,
                                  reader: DevConfigReader,
                                  executable: URL) throws -> DevLaunchPlan {
        let defaultHTTP = reader.int("httpPort", 80)
        let defaultHTTPS = reader.int("httpsPort", 443)
        let mimeTypes = installDir.appendingPathComponent("conf/mime.types")
        let fastcgiParams = installDir.appendingPathComponent("conf/fastcgi_params")

        var siteFiles: [DevConfigFile] = []
        if context.sites.isEmpty {
            let port = context.listenPort(defaultHTTP, override: context.httpPortOverride)
            let placeholder = """
            server {
                listen 127.0.0.1:\(port);
                server_name _;
                return 404;
            }
            """ + "\n"
            siteFiles.append(DevConfigFile(relativePath: "sites/000-default.conf", content: placeholder))
        }
        for site in context.sites {
            let content = try renderSiteFile(for: site, serverKind: .nginx,
                                             defaultHTTPPort: defaultHTTP,
                                             defaultHTTPSPort: defaultHTTPS,
                                             context: context,
                                             installDir: installDir,
                                             logDir: logDir)
            siteFiles.append(DevConfigFile(relativePath: siteFileRelativePath(for: site, serverKind: .nginx),
                                           content: content))
        }

        let mimeInclude = FileManager.default.fileExists(atPath: mimeTypes.path) ? mimeTypes.path : "/etc/nginx/mime.types"
        let accessLogPath = logDir.appendingPathComponent("nginx-access.log").path
        let errorLogPath = logDir.appendingPathComponent("nginx-error.log").path
        let pidPath = runtimeDir.appendingPathComponent("nginx.pid").path
        let sitesInclude = configDir.appendingPathComponent("sites/*.conf").path
        let nginxUserLine = context.directListen ? "user \(NSUserName()) staff;\n" : ""
        let main = """
        \(nginxUserLine)daemon off;
        worker_processes auto;
        error_log \(nginxQuote(errorLogPath)) warn;
        pid \(nginxQuote(pidPath));
        events {
            worker_connections 1024;
        }
        http {
            include \(nginxQuote(mimeInclude));
            default_type application/octet-stream;
            access_log \(nginxQuote(accessLogPath));
            client_max_body_size 64m;
            sendfile on;
            keepalive_timeout 65;
        \(nginxCORSMapBlocks(sites: context.sites))    include \(nginxQuote(sitesInclude));
        }
        """
        return DevLaunchPlan(
            executable: executable,
            arguments: ["-p", "\(installDir.path)/", "-c", "\(configDir.path)/nginx.conf"],
            workingDirectory: installDir,
            configFiles: [DevConfigFile(relativePath: "nginx.conf", content: main)] + siteFiles,
            logFile: logDir.appendingPathComponent("nginx.log"),
            readiness: .tcp(host: "127.0.0.1",
                            port: primaryListenPort(sites: context.sites,
                                                    defaultHTTPPort: defaultHTTP,
                                                    defaultHTTPSPort: defaultHTTPS,
                                                    context: context),
                            timeout: 20),
            pidFile: runtimeDir.appendingPathComponent("nginx.pid"))
    }

    // MARK: - apache

    private static func apachePlan(installation: DevInstallation,
                                   paths: DevToolsPaths,
                                   context: DevSpecContext,
                                   installDir: URL,
                                   configDir: URL,
                                   logDir: URL,
                                   runtimeDir: URL,
                                   reader: DevConfigReader,
                                   executable: URL) throws -> DevLaunchPlan {
        let defaultHTTP = reader.int("httpPort", 80)
        let defaultHTTPS = reader.int("httpsPort", 443)
        let modulesDir = installDir.appendingPathComponent("modules")
        // 顺序有依赖：proxy_http / proxy_fcgi 需要先加载 proxy；
        // ssl 需要先加载 socache_shmcb。MPM 在编译时静态指定（prefork），不在这里加载。
        let sharedModules = ["unixd", "authz_core", "authz_host", "dir", "mime", "log_config",
                             "alias", "env", "autoindex", "rewrite", "headers", "setenvif",
                             "deflate", "proxy", "proxy_http", "proxy_fcgi", "socache_shmcb",
                             "ssl", "http2"]
        var moduleLines: [String] = []
        for name in sharedModules {
            let path = modulesDir.appendingPathComponent("mod_\(name).so")
            if FileManager.default.fileExists(atPath: path.path) {
                moduleLines.append("LoadModule \(name)_module \(path.path)")
            }
        }
        let currentUser = NSUserName()
        var siteFiles: [DevConfigFile] = []
        for site in context.sites {
            let content = try renderSiteFile(for: site, serverKind: .apache,
                                             defaultHTTPPort: defaultHTTP,
                                             defaultHTTPSPort: defaultHTTPS,
                                             context: context,
                                             installDir: installDir,
                                             logDir: logDir)
            siteFiles.append(DevConfigFile(relativePath: siteFileRelativePath(for: site, serverKind: .apache),
                                           content: content))
        }

        var listenPorts = Set<Int>()
        if context.sites.isEmpty {
            listenPorts.insert(context.listenPort(defaultHTTP, override: context.httpPortOverride))
        } else {
            for site in context.sites {
                if site.protocolMode.servesHTTP {
                    listenPorts.insert(context.listenPort(site.httpPort ?? defaultHTTP,
                                                         override: site.httpPort == nil ? context.httpPortOverride : nil))
                }
                if site.protocolMode.servesHTTPS {
                    listenPorts.insert(context.listenPort(site.httpsPort ?? defaultHTTPS,
                                                         override: site.httpsPort == nil ? context.httpsPortOverride : nil))
                }
            }
        }

        var main = [
            "ServerRoot \"\(installDir.path)\"",
            "ServerName \(reader.string("serverName", "localhost"))",
            "PidFile \"\(runtimeDir.path)/httpd.pid\"",
            "ErrorLog \"\(logDir.path)/apache-error.log\"",
            "CustomLog \"\(logDir.path)/apache-access.log\" common",
            "User \(currentUser)",
            "Group staff",
            "DocumentRoot \"\(context.sitesRoot.path)/default\"",
            "<Directory />",
            "    AllowOverride None",
            "    Require all denied",
            "</Directory>",
            "<Directory \"\(context.sitesRoot.path)\">",
            "    Options Indexes FollowSymLinks",
            "    AllowOverride All",
            "    Require all granted",
            "</Directory>"
        ]
        main.append(contentsOf: moduleLines)
        for port in listenPorts.sorted() {
            main.append("Listen 127.0.0.1:\(port)")
        }
        main.append("Include \(configDir.path)/sites/*.conf")

        return DevLaunchPlan(
            executable: executable,
            arguments: ["-f", "\(configDir.path)/httpd.conf", "-DFOREGROUND"],
            workingDirectory: installDir,
            configFiles: [DevConfigFile(relativePath: "httpd.conf",
                                        content: main.joined(separator: "\n") + "\n")] + siteFiles,
            logFile: logDir.appendingPathComponent("apache.log"),
            readiness: .tcp(host: "127.0.0.1",
                            port: primaryListenPort(sites: context.sites,
                                                    defaultHTTPPort: defaultHTTP,
                                                    defaultHTTPSPort: defaultHTTPS,
                                                    context: context),
                            timeout: 20),
            pidFile: runtimeDir.appendingPathComponent("httpd.pid"))
    }

    // MARK: - 站点配置生成（Nginx / Caddy / Apache 共用）

    /// 站点配置文件的相对路径（按站点 id 命名，域名改了也不需要挪文件）。
    public static func siteFileRelativePath(for site: DevSite, serverKind: DevToolKind) -> String {
        let ext = serverKind == .caddy ? "caddy" : "conf"
        return "sites/\(site.id.uuidString).\(ext)"
    }

    /// 生成单个站点的配置文件内容。手动模式直接返回 `rawConfig`。
    public static func renderSiteFile(for site: DevSite,
                                      serverKind: DevToolKind,
                                      defaultHTTPPort: Int,
                                      defaultHTTPSPort: Int,
                                      context: DevSpecContext,
                                      installDir: URL? = nil,
                                      logDir: URL? = nil) throws -> String {
        if site.manualConfig {
            let rawText = (site.rawConfig ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawText.isEmpty else {
                throw DevToolsError.configError(L10n.f("站点 {0} 开启了手动配置但内容为空", site.domain))
            }
            return rawText + "\n"
        }
        switch serverKind {
        case .nginx:
            return try nginxSiteBlocks(site: site, defaultHTTPPort: defaultHTTPPort, defaultHTTPSPort: defaultHTTPSPort,
                                       context: context, installDir: installDir)
        case .caddy:
            return try caddySiteBlock(site: site, defaultHTTPPort: defaultHTTPPort, defaultHTTPSPort: defaultHTTPSPort,
                                      context: context)
        case .apache:
            return try apacheSiteBlocks(site: site, defaultHTTPPort: defaultHTTPPort, defaultHTTPSPort: defaultHTTPSPort,
                                        context: context, logDir: logDir)
        default:
            throw DevToolsError.unsupported(serverKind.displayName)
        }
    }

    private static func siteHTTPPort(site: DevSite, defaultHTTPPort: Int, context: DevSpecContext) -> Int {
        if let port = site.httpPort { return context.listenPort(port) }
        return context.listenPort(defaultHTTPPort, override: context.httpPortOverride)
    }

    private static func siteHTTPSPort(site: DevSite, defaultHTTPSPort: Int, context: DevSpecContext) -> Int {
        if let port = site.httpsPort { return context.listenPort(port) }
        return context.listenPort(defaultHTTPSPort, override: context.httpsPortOverride)
    }

    /// 服务器主端口（就绪检测用）：有站点时取第一个实际监听的端口，没有站点时取默认 HTTP 端口。
    public static func primaryListenPort(sites: [DevSite],
                                         defaultHTTPPort: Int,
                                         defaultHTTPSPort: Int,
                                         context: DevSpecContext) -> Int {
        if let site = sites.first(where: { $0.protocolMode.servesHTTP }) {
            return siteHTTPPort(site: site, defaultHTTPPort: defaultHTTPPort, context: context)
        }
        if let site = sites.first(where: { $0.protocolMode.servesHTTPS }) {
            return siteHTTPSPort(site: site, defaultHTTPSPort: defaultHTTPSPort, context: context)
        }
        return context.listenPort(defaultHTTPPort, override: context.httpPortOverride)
    }

    private static func phpEndpoint(for site: DevSite, context: DevSpecContext) throws -> String {
        guard let endpoint = context.phpEndpointBySite[site.id] ?? context.phpFPMEndpoint else {
            throw DevToolsError.configError(L10n.f("站点 {0} 是 PHP 网站，但所选 PHP 服务不可用", site.domain))
        }
        return endpoint
    }

    private static func enabledRules(_ site: DevSite) -> [DevRewriteRule] {
        site.rewriteRules.filter {
            $0.enabled && !$0.pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    // MARK: 引号与正则

    private static func nginxQuote(_ value: String) -> String {
        if value.contains(where: { $0.isWhitespace || $0 == ";" || $0 == "{" || $0 == "}" || $0 == "\"" }) {
            return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return value
    }

    private static func redisQuote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func caddyQuote(_ value: String) -> String {
        if value.contains(where: { $0.isWhitespace || $0 == "\"" }) {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return value
    }

    private static func apacheQuote(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func regexEscape(_ value: String) -> String {
        let specials = CharacterSet(charactersIn: "\\.^$|?*+()[]{}")
        var out = ""
        for ch in value.unicodeScalars {
            if specials.contains(ch) { out.append("\\") }
            out.unicodeScalars.append(ch)
        }
        return out
    }

    /// 把来源列表变成一条正则：裸域名允许 http/https，带协议的来源按原样匹配。
    public static func corsOriginPattern(_ origins: [String]) -> String {
        var alternatives: [String] = []
        for rawOrigin in origins {
            let origin = rawOrigin.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !origin.isEmpty else { continue }
            if origin.contains("://") {
                alternatives.append(regexEscape(origin))
            } else {
                alternatives.append("https?://" + regexEscape(origin))
            }
        }
        if alternatives.isEmpty { return "^$" }
        return "^(?:" + alternatives.joined(separator: "|") + ")$"
    }

    // MARK: Nginx

    private static func nginxCORSMapName(siteID: UUID) -> String {
        "deepsleep_cors_" + siteID.uuidString.prefix(8).lowercased()
    }

    private static func nginxCORSMapBlocks(sites: [DevSite]) -> String {
        var blocks: [String] = []
        for site in sites where site.cors.mode == .list {
            let origins = site.cors.origins
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !origins.isEmpty else { continue }
            let pattern = corsOriginPattern(origins)
            blocks.append("""
            map $http_origin $\(nginxCORSMapName(siteID: site.id)) {
                default "";
                ~*\(pattern) $http_origin;
            }
            """)
        }
        return blocks.isEmpty ? "" : blocks.joined(separator: "\n") + "\n"
    }

    private static func nginxCORSLines(_ cors: DevCORSConfig, siteID: UUID) -> [String] {
        guard cors.mode != .off else { return [] }
        var lines: [String] = []
        let originValue: String
        switch cors.mode {
        case .any:
            if cors.credentials {
                originValue = "$http_origin"
                lines.append("    add_header Vary Origin always;")
            } else {
                originValue = "*"
            }
        case .list:
            lines.append("    add_header Vary Origin always;")
            originValue = "$\(nginxCORSMapName(siteID: siteID))"
        case .off:
            return []
        }
        lines.append("    add_header Access-Control-Allow-Origin \"\(originValue)\" always;")
        if !cors.methods.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("    add_header Access-Control-Allow-Methods \"\(cors.methods)\" always;")
        }
        if !cors.headers.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("    add_header Access-Control-Allow-Headers \"\(cors.headers)\" always;")
        }
        if !cors.exposeHeaders.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("    add_header Access-Control-Expose-Headers \"\(cors.exposeHeaders)\" always;")
        }
        if cors.credentials {
            lines.append("    add_header Access-Control-Allow-Credentials \"true\" always;")
        }
        lines.append("    add_header Access-Control-Max-Age \(max(0, cors.maxAge)) always;")
        lines.append("    if ($request_method = OPTIONS) {")
        lines.append("        return 204;")
        lines.append("    }")
        return lines
    }

    private static func nginxSiteBlocks(site: DevSite,
                                        defaultHTTPPort: Int,
                                        defaultHTTPSPort: Int,
                                        context: DevSpecContext,
                                        installDir: URL?) throws -> String {
        let fastcgiParams = installDir?.appendingPathComponent("conf/fastcgi_params")
        var variants: [(port: Int, ssl: Bool)] = []
        if site.protocolMode.servesHTTP {
            variants.append((siteHTTPPort(site: site, defaultHTTPPort: defaultHTTPPort, context: context), false))
        }
        if site.protocolMode.servesHTTPS {
            variants.append((siteHTTPSPort(site: site, defaultHTTPSPort: defaultHTTPSPort, context: context), true))
        }
        var blocks: [String] = []
        for variant in variants {
            var lines: [String] = []
            lines.append("server {")
            lines.append("    listen 127.0.0.1:\(variant.port)\(variant.ssl ? " ssl" : "");")
            lines.append("    server_name \(site.domain);")
            if variant.ssl {
                guard let files = context.siteCertificates[site.id] else {
                    throw DevToolsError.configError(L10n.f("站点 {0} 启用了 HTTPS 但没有证书文件", site.domain))
                }
                lines.append("    ssl_certificate \(nginxQuote(files.certificatePath));")
                lines.append("    ssl_certificate_key \(nginxQuote(files.privateKeyPath));")
            }
            for rule in enabledRules(site) {
                let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                let replacement = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                let flag: String
                switch rule.action {
                case .rewrite: flag = "last"
                case .redirect301: flag = "permanent"
                case .redirect302: flag = "redirect"
                }
                lines.append("    rewrite \(nginxQuote(pattern)) \(nginxQuote(replacement)) \(flag);")
            }
            switch site.siteType {
            case .staticSite:
                lines.append("    root \(nginxQuote(site.documentRoot));")
                lines.append("    index index.html index.htm;")
                lines.append("    location / {")
                lines.append("        try_files $uri $uri/ =404;")
                lines.append("    }")
            case .php:
                let endpoint = try phpEndpoint(for: site, context: context)
                lines.append("    root \(nginxQuote(site.documentRoot));")
                lines.append("    index index.php index.html;")
                lines.append("    location ~ \\.php$ {")
                lines.append("        fastcgi_pass \(endpoint);")
                lines.append("        fastcgi_index index.php;")
                if let fastcgiParams, FileManager.default.fileExists(atPath: fastcgiParams.path) {
                    lines.append("        include \(nginxQuote(fastcgiParams.path));")
                } else {
                    lines.append("        fastcgi_param REQUEST_METHOD $request_method;")
                    lines.append("        fastcgi_param QUERY_STRING $query_string;")
                    lines.append("        fastcgi_param CONTENT_TYPE $content_type;")
                    lines.append("        fastcgi_param CONTENT_LENGTH $content_length;")
                    lines.append("        fastcgi_param SCRIPT_NAME $fastcgi_script_name;")
                }
                lines.append("        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;")
                lines.append("    }")
                lines.append("    location / {")
                lines.append("        try_files $uri $uri/ /index.php?$query_string;")
                lines.append("    }")
            case .reverseProxy:
                lines.append("    location / {")
                lines.append("        proxy_pass \(site.upstreamURL ?? "");")
                lines.append("        proxy_http_version 1.1;")
                lines.append("        proxy_set_header Host $host;")
                lines.append("        proxy_set_header X-Real-IP $remote_addr;")
                lines.append("        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;")
                lines.append("        proxy_set_header X-Forwarded-Proto $scheme;")
                lines.append("        proxy_set_header Upgrade $http_upgrade;")
                lines.append("        proxy_set_header Connection \"upgrade\";")
                lines.append("    }")
            case .redirect:
                lines.append("    return \(site.redirectStatus) \(site.redirectTarget ?? "");")
            }
            lines.append(contentsOf: nginxCORSLines(site.cors, siteID: site.id))
            if let extra = site.extraConfig, !extra.isEmpty {
                lines.append(extra)
            }
            lines.append("}")
            blocks.append(lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    // MARK: Caddy

    private static func caddyReplacement(_ replacement: String, regexName: String) -> String {
        var out = ""
        var chars = Array(replacement)
        var i = 0
        while i < chars.count {
            if chars[i] == "$", i + 1 < chars.count {
                if chars[i + 1] == "{", i + 3 < chars.count, chars[i + 3] == "}",
                   let digit = chars[i + 2].wholeNumberValue {
                    out += "{re.\(regexName).\(digit)}"
                    i += 4
                    continue
                }
                if let digit = chars[i + 1].wholeNumberValue {
                    out += "{re.\(regexName).\(digit)}"
                    i += 2
                    continue
                }
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }

    private static func caddyCORSLines(_ cors: DevCORSConfig) -> [String] {
        guard cors.mode != .off else { return [] }
        var lines: [String] = []
        switch cors.mode {
        case .any:
            if cors.credentials {
                lines.append("\theader Access-Control-Allow-Origin {http.request.header.Origin}")
                lines.append("\theader Vary Origin")
            } else {
                lines.append("\theader Access-Control-Allow-Origin *")
            }
        case .list:
            let pattern = corsOriginPattern(cors.origins)
            lines.append("\t@deepsleep_cors header_regexp Origin \(caddyQuote(pattern))")
            lines.append("\theader @deepsleep_cors Access-Control-Allow-Origin {http.request.header.Origin}")
            lines.append("\theader @deepsleep_cors Vary Origin")
        case .off:
            return []
        }
        if !cors.methods.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("\theader Access-Control-Allow-Methods \(caddyQuote(cors.methods))")
        }
        if !cors.headers.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("\theader Access-Control-Allow-Headers \(caddyQuote(cors.headers))")
        }
        if !cors.exposeHeaders.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("\theader Access-Control-Expose-Headers \(caddyQuote(cors.exposeHeaders))")
        }
        if cors.credentials {
            lines.append("\theader Access-Control-Allow-Credentials true")
        }
        lines.append("\theader Access-Control-Max-Age \(max(0, cors.maxAge))")
        lines.append("\t@deepsleep_options method OPTIONS")
        lines.append("\trespond @deepsleep_options \"\" 204")
        return lines
    }

    private static func caddySiteBlock(site: DevSite,
                                       defaultHTTPPort: Int,
                                       defaultHTTPSPort: Int,
                                       context: DevSpecContext) throws -> String {
        var blocks: [String] = []
        if site.protocolMode.servesHTTP {
            blocks.append(try caddySiteVariant(site: site, scheme: "http",
                                               port: siteHTTPPort(site: site, defaultHTTPPort: defaultHTTPPort, context: context),
                                               ssl: false, context: context))
        }
        if site.protocolMode.servesHTTPS {
            blocks.append(try caddySiteVariant(site: site, scheme: "https",
                                               port: siteHTTPSPort(site: site, defaultHTTPSPort: defaultHTTPSPort, context: context),
                                               ssl: true, context: context))
        }
        return blocks.joined(separator: "\n") + "\n"
    }

    private static func caddySiteVariant(site: DevSite,
                                         scheme: String,
                                         port: Int,
                                         ssl: Bool,
                                         context: DevSpecContext) throws -> String {
        var lines: [String] = []
        lines.append("\(scheme)://\(site.domain):\(port) {")
        if ssl {
            guard let files = context.siteCertificates[site.id] else {
                throw DevToolsError.configError(L10n.f("站点 {0} 启用了 HTTPS 但没有证书文件", site.domain))
            }
            lines.append("\ttls \(caddyQuote(files.certificatePath)) \(caddyQuote(files.privateKeyPath))")
        }
        var ruleIndex = 0
        for rule in enabledRules(site) {
            ruleIndex += 1
            let name = "deepsleep_rule_\(ruleIndex)"
            let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            let replacement = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append("\t@\(name) path_regexp \(name) \(caddyQuote(pattern))")
            let converted = caddyReplacement(replacement, regexName: name)
            if let code = rule.action.redirectCode {
                lines.append("\tredir @\(name) \(caddyQuote(converted)) \(code)")
            } else {
                lines.append("\trewrite @\(name) \(caddyQuote(converted))")
            }
        }
        switch site.siteType {
        case .staticSite:
            lines.append("\troot * \(caddyQuote(site.documentRoot))")
            lines.append("\tfile_server")
        case .php:
            let endpoint = try phpEndpoint(for: site, context: context)
            lines.append("\troot * \(caddyQuote(site.documentRoot))")
            lines.append("\tphp_fastcgi \(endpoint)")
            lines.append("\tfile_server")
        case .reverseProxy:
            lines.append("\treverse_proxy \(caddyQuote(site.upstreamURL ?? ""))")
        case .redirect:
            lines.append("\tredir \(caddyQuote(site.redirectTarget ?? "")) \(site.redirectStatus)")
        }
        lines.append(contentsOf: caddyCORSLines(site.cors))
        if let extra = site.extraConfig, !extra.isEmpty {
            lines.append(extra)
        }
        lines.append("}")
        return lines.joined(separator: "\n")
    }

    // MARK: Apache

    private static func apacheCORSLines(_ cors: DevCORSConfig) -> [String] {
        guard cors.mode != .off else { return [] }
        var lines: [String] = []
        switch cors.mode {
        case .any:
            if cors.credentials {
                lines.append("    SetEnvIf Origin \".*\" deepsleep_cors_origin=$0")
                lines.append("    Header always set Access-Control-Allow-Origin \"%{deepsleep_cors_origin}e\" env=deepsleep_cors_origin")
                lines.append("    Header append Vary Origin")
            } else {
                lines.append("    Header always set Access-Control-Allow-Origin \"*\"")
            }
        case .list:
            let pattern = corsOriginPattern(cors.origins)
            lines.append("    SetEnvIf Origin \"\(pattern)\" deepsleep_cors_origin=$0")
            lines.append("    Header always set Access-Control-Allow-Origin \"%{deepsleep_cors_origin}e\" env=deepsleep_cors_origin")
            lines.append("    Header append Vary Origin")
        case .off:
            return []
        }
        if !cors.methods.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("    Header always set Access-Control-Allow-Methods \"\(cors.methods)\"")
        }
        if !cors.headers.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("    Header always set Access-Control-Allow-Headers \"\(cors.headers)\"")
        }
        if !cors.exposeHeaders.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.append("    Header always set Access-Control-Expose-Headers \"\(cors.exposeHeaders)\"")
        }
        if cors.credentials {
            lines.append("    Header always set Access-Control-Allow-Credentials \"true\"")
        }
        lines.append("    Header always set Access-Control-Max-Age \"\(max(0, cors.maxAge))\"")
        return lines
    }

    private static func apacheSiteBlocks(site: DevSite,
                                         defaultHTTPPort: Int,
                                         defaultHTTPSPort: Int,
                                         context: DevSpecContext,
                                         logDir: URL?) throws -> String {
        var variants: [(port: Int, ssl: Bool)] = []
        if site.protocolMode.servesHTTP {
            variants.append((siteHTTPPort(site: site, defaultHTTPPort: defaultHTTPPort, context: context), false))
        }
        if site.protocolMode.servesHTTPS {
            variants.append((siteHTTPSPort(site: site, defaultHTTPSPort: defaultHTTPSPort, context: context), true))
        }
        let rules = enabledRules(site)
        var blocks: [String] = []
        for variant in variants {
            var lines: [String] = []
            lines.append("<VirtualHost 127.0.0.1:\(variant.port)>")
            lines.append("    ServerName \(site.domain)")
            if let logDir {
                lines.append("    ErrorLog \"\(logDir.path)/\(site.domain)-error.log\"")
                lines.append("    CustomLog \"\(logDir.path)/\(site.domain)-access.log\" combined")
            }
            if variant.ssl {
                guard let files = context.siteCertificates[site.id] else {
                    throw DevToolsError.configError(L10n.f("站点 {0} 启用了 HTTPS 但没有证书文件", site.domain))
                }
                lines.append("    SSLEngine on")
                lines.append("    SSLProtocol all -SSLv3 -TLSv1 -TLSv1.1")
                lines.append("    SSLCertificateFile \"\(files.certificatePath)\"")
                lines.append("    SSLCertificateKeyFile \"\(files.privateKeyPath)\"")
            }
            if !rules.isEmpty {
                lines.append("    RewriteEngine On")
                for rule in rules {
                    let pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
                    let replacement = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
                    let flags: String
                    switch rule.action {
                    case .rewrite: flags = "[L]"
                    case .redirect301: flags = "[R=301,L]"
                    case .redirect302: flags = "[R=302,L]"
                    }
                    lines.append("    RewriteRule \(apacheQuote(pattern)) \(apacheQuote(replacement)) \(flags)")
                }
            }
            switch site.siteType {
            case .staticSite, .php:
                lines.append("    DocumentRoot \(apacheQuote(site.documentRoot))")
                lines.append("    <Directory \(apacheQuote(site.documentRoot))>")
                lines.append("        Options -Indexes +FollowSymLinks")
                lines.append("        AllowOverride All")
                lines.append("        Require all granted")
                lines.append("    </Directory>")
                if site.siteType == .php {
                    let endpoint = try phpEndpoint(for: site, context: context)
                    lines.append("    DirectoryIndex index.php index.html")
                    lines.append("    <FilesMatch \"\\.php$\">")
                    lines.append("        SetHandler \"proxy:fcgi://\(endpoint)\"")
                    lines.append("    </FilesMatch>")
                } else {
                    lines.append("    DirectoryIndex index.html index.htm")
                }
            case .reverseProxy:
                lines.append("    ProxyRequests Off")
                lines.append("    ProxyPreserveHost On")
                lines.append("    ProxyPass / \(site.upstreamURL ?? "")")
                lines.append("    ProxyPassReverse / \(site.upstreamURL ?? "")")
            case .redirect:
                lines.append("    Redirect \(site.redirectStatus) / \(site.redirectTarget ?? "")")
            }
            lines.append(contentsOf: apacheCORSLines(site.cors))
            if let extra = site.extraConfig, !extra.isEmpty {
                lines.append(extra)
            }
            lines.append("</VirtualHost>")
            blocks.append(lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n") + "\n"
    }

    private static func resolveFirst(_ candidates: [String], in directory: URL) -> URL? {
        for candidate in candidates {
            let url = directory.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}
