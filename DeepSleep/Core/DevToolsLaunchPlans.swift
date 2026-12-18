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
    /// PHP-FPM 地址，形如 `127.0.0.1:9000`。
    public var phpFPMEndpoint: String?
    /// 站点根目录（每个站点一个子目录）。
    public var sitesRoot: URL
    /// 端口被 80/443 转发接管时，Web 服务器实际监听的内部端口。
    public var httpPortOverride: Int?
    public var httpsPortOverride: Int?

    public init(sites: [DevSite] = [],
                siteCertificates: [UUID: DevSiteCertificateFiles] = [:],
                phpFPMEndpoint: String? = nil,
                sitesRoot: URL,
                httpPortOverride: Int? = nil,
                httpsPortOverride: Int? = nil) {
        self.sites = sites
        self.siteCertificates = siteCertificates
        self.phpFPMEndpoint = phpFPMEndpoint
        self.sitesRoot = sitesRoot
        self.httpPortOverride = httpPortOverride
        self.httpsPortOverride = httpsPortOverride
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
            let hba = """
            local   all   all                  trust
            host    all   all   127.0.0.1/32    trust
            host    all   all   ::1/128         trust
            """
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
                "dir \(dataDir.path)",
                "dbfilename dump.rdb",
                "databases \(reader.int("databases", 16))",
                "maxmemory \(reader.string("maxMemory", "0"))",
                "appendonly \(reader.bool("appendOnly") ? "yes" : "no")",
                "daemonize no",
                "protected-mode yes",
                "logfile \"\"",
                "pidfile \(runtimeDir.path)/redis.pid"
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
            return nginxPlan(installation: installation,
                             paths: paths,
                             context: context,
                             installDir: installDir,
                             configDir: configDir,
                             logDir: logDir,
                             runtimeDir: runtimeDir,
                             reader: reader,
                             executable: executable)

        case .caddy:
            let httpPort = context.httpPortOverride ?? reader.int("httpPort", 80)
            let httpsPort = context.httpsPortOverride ?? reader.int("httpsPort", 443)
            var blocks: [String] = []
            for site in context.sites {
                var lines: [String] = []
                let scheme = site.httpsEnabled ? "https" : "http"
                lines.append("\(scheme)://\(site.domain) {")
                if site.httpsEnabled, let files = context.siteCertificates[site.id] {
                    lines.append("\ttls \(files.certificatePath) \(files.privateKeyPath)")
                }
                lines.append("\troot * \(site.documentRoot)")
                lines.append("\tindex index.php index.html")
                if let endpoint = context.phpFPMEndpoint {
                    lines.append("\tphp_fastcgi \(endpoint)")
                }
                lines.append("\tfile_server")
                if let extra = site.extraConfig, !extra.isEmpty {
                    lines.append(extra)
                }
                lines.append("}")
                blocks.append(lines.joined(separator: "\n"))
            }
            let caddyfile = """
            {
            	auto_https disable_redirects
            	http_port \(httpPort)
            	https_port \(httpsPort)
            	admin off
            }

            \(blocks.joined(separator: "\n\n"))
            """
            return DevLaunchPlan(
                executable: executable,
                arguments: ["run", "--config", "\(configDir.path)/Caddyfile", "--adapter", "caddyfile"],
                environment: ["XDG_DATA_HOME": "\(dataDir.path)/caddy",
                              "XDG_CONFIG_HOME": "\(dataDir.path)/caddy-config"],
                workingDirectory: installDir,
                configFiles: [DevConfigFile(relativePath: "Caddyfile", content: caddyfile)],
                logFile: logDir.appendingPathComponent("caddy.log"),
                readiness: .tcp(host: "127.0.0.1", port: httpPort, timeout: 20))

        case .apache:
            return apachePlan(installation: installation,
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
            let ini = """
            memory_limit = \(reader.string("memoryLimit", "128M"))
            display_errors = \(reader.bool("displayErrors") ? "On" : "Off")
            error_reporting = E_ALL
            date.timezone = Asia/Shanghai
            """
            let fpm = """
            [global]
            pid = \(runtimeDir.path)/php-fpm.pid
            error_log = \(logDir.path)/php-fpm-error.log
            daemonize = no

            [www]
            listen = \(bind):\(port)
            pm = dynamic
            pm.max_children = \(reader.int("pmMaxChildren", 5))
            pm.start_servers = 2
            pm.min_spare_servers = 1
            pm.max_spare_servers = 3
            catch_workers_output = yes
            clear_env = no
            security.limit_extensions = .php
            """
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

        case .node, .go, .dotnet, .python:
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
                                  executable: URL) -> DevLaunchPlan {
        let httpPort = context.httpPortOverride ?? reader.int("httpPort", 80)
        let httpsPort = context.httpsPortOverride ?? reader.int("httpsPort", 443)
        let mimeTypes = installDir.appendingPathComponent("conf/mime.types")
        let fastcgiParams = installDir.appendingPathComponent("conf/fastcgi_params")

        var siteFiles: [DevConfigFile] = []
        for site in context.sites {
            var lines: [String] = []
            lines.append("server {")
            lines.append("    listen 127.0.0.1:\(site.httpsEnabled ? httpsPort : httpPort);")
            if site.httpsEnabled {
                lines.append("    listen 127.0.0.1:\(httpsPort) ssl;")
            }
            lines.append("    server_name \(site.domain);")
            lines.append("    root \(site.documentRoot);")
            lines.append("    index index.php index.html;")
            if let endpoint = context.phpFPMEndpoint {
                lines.append("    location ~ \\.php$ {")
                lines.append("        fastcgi_pass \(endpoint);")
                lines.append("        fastcgi_index index.php;")
                if FileManager.default.fileExists(atPath: fastcgiParams.path) {
                    lines.append("        include \(fastcgiParams.path);")
                } else {
                    lines.append("        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;")
                    lines.append("        fastcgi_param QUERY_STRING $query_string;")
                    lines.append("        fastcgi_param REQUEST_METHOD $request_method;")
                    lines.append("        fastcgi_param CONTENT_TYPE $content_type;")
                    lines.append("        fastcgi_param CONTENT_LENGTH $content_length;")
                    lines.append("        fastcgi_param SCRIPT_NAME $fastcgi_script_name;")
                }
                lines.append("    }")
                lines.append("    location / {")
                lines.append("        try_files $uri $uri/ /index.php?$query_string;")
                lines.append("    }")
            } else {
                lines.append("    location / {")
                lines.append("        try_files $uri $uri/ =404;")
                lines.append("    }")
            }
            if site.httpsEnabled, let files = context.siteCertificates[site.id] {
                lines.append("    ssl_certificate \(files.certificatePath);")
                lines.append("    ssl_certificate_key \(files.privateKeyPath);")
            }
            if let extra = site.extraConfig, !extra.isEmpty {
                lines.append(extra)
            }
            lines.append("}")
            siteFiles.append(DevConfigFile(relativePath: "sites/\(site.domain).conf",
                                           content: lines.joined(separator: "\n") + "\n"))
        }

        let main = """
        daemon off;
        worker_processes auto;
        error_log \(logDir.path)/nginx-error.log warn;
        pid \(runtimeDir.path)/nginx.pid;
        events {
            worker_connections 1024;
        }
        http {
            include \(FileManager.default.fileExists(atPath: mimeTypes.path) ? mimeTypes.path : "/etc/nginx/mime.types");
            default_type application/octet-stream;
            access_log \(logDir.path)/nginx-access.log;
            client_max_body_size 64m;
            sendfile on;
            keepalive_timeout 65;
            include \(configDir.path)/sites/*.conf;
        }
        """
        return DevLaunchPlan(
            executable: executable,
            arguments: ["-p", "\(installDir.path)/", "-c", "\(configDir.path)/nginx.conf"],
            workingDirectory: installDir,
            configFiles: [DevConfigFile(relativePath: "nginx.conf", content: main)] + siteFiles,
            logFile: logDir.appendingPathComponent("nginx.log"),
            readiness: .tcp(host: "127.0.0.1", port: httpPort, timeout: 20),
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
                                   executable: URL) -> DevLaunchPlan {
        let httpPort = context.httpPortOverride ?? reader.int("httpPort", 80)
        let httpsPort = context.httpsPortOverride ?? reader.int("httpsPort", 443)
        let modulesDir = installDir.appendingPathComponent("modules")
        let sharedModules = ["ssl", "proxy", "proxy_fcgi", "rewrite", "socache_shmcb", "http2", "deflate"]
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
            var lines: [String] = []
            lines.append("<VirtualHost 127.0.0.1:\(site.httpsEnabled ? httpsPort : httpPort)>")
            lines.append("    ServerName \(site.domain)")
            lines.append("    DocumentRoot \"\(site.documentRoot)\"")
            lines.append("    <Directory \"\(site.documentRoot)\">")
            lines.append("        Options -Indexes +FollowSymLinks")
            lines.append("        AllowOverride All")
            lines.append("        Require all granted")
            lines.append("    </Directory>")
            lines.append("    ErrorLog \"\(logDir.path)/\(site.domain)-error.log\"")
            lines.append("    CustomLog \"\(logDir.path)/\(site.domain)-access.log\" combined")
            if let endpoint = context.phpFPMEndpoint {
                lines.append("    <IfModule proxy_fcgi_module>")
                lines.append("        SetHandler \"proxy:fcgi://\(endpoint)\"")
                lines.append("    </IfModule>")
            }
            if site.httpsEnabled, let files = context.siteCertificates[site.id] {
                lines.append("    SSLEngine on")
                lines.append("    SSLCertificateFile \"\(files.certificatePath)\"")
                lines.append("    SSLCertificateKeyFile \"\(files.privateKeyPath)\"")
            }
            if let extra = site.extraConfig, !extra.isEmpty {
                lines.append(extra)
            }
            lines.append("</VirtualHost>")
            siteFiles.append(DevConfigFile(relativePath: "sites/\(site.domain).conf",
                                           content: lines.joined(separator: "\n") + "\n"))
        }

        var main = [
            "ServerRoot \"\(installDir.path)\"",
            "ServerName \(reader.string("serverName", "localhost"))",
            "PidFile \"\(runtimeDir.path)/httpd.pid\"",
            "ErrorLog \"\(logDir.path)/apache-error.log\"",
            "CustomLog \"\(logDir.path)/apache-access.log\" common",
            "Listen 127.0.0.1:\(httpPort)",
            "LoadModule mpm_event_module \(modulesDir.path)/mod_mpm_event.so",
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
        main.append("Include \(configDir.path)/sites/*.conf")

        return DevLaunchPlan(
            executable: executable,
            arguments: ["-f", "\(configDir.path)/httpd.conf", "-DFOREGROUND"],
            workingDirectory: installDir,
            configFiles: [DevConfigFile(relativePath: "httpd.conf",
                                        content: main.joined(separator: "\n") + "\n")] + siteFiles,
            logFile: logDir.appendingPathComponent("apache.log"),
            readiness: .tcp(host: "127.0.0.1", port: httpPort, timeout: 20),
            pidFile: runtimeDir.appendingPathComponent("httpd.pid"))
    }

    private static func resolveFirst(_ candidates: [String], in directory: URL) -> URL? {
        for candidate in candidates {
            let url = directory.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}
