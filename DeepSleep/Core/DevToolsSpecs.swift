//
//  DevToolsSpecs.swift
//  Deep Sleep
//
//  每个工具的规格：配置字段、可执行文件位置、初始化步骤。
//  规格是纯数据 + 纯函数，不碰磁盘，方便单测。
//

import Foundation

public struct DevInitStep: Sendable {
    public var executable: URL
    public var arguments: [String]
    public var workingDirectory: URL
    public var environment: [String: String]
    public var logFile: URL

    public init(executable: URL,
                arguments: [String],
                workingDirectory: URL,
                environment: [String: String] = [:],
                logFile: URL) {
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.environment = environment
        self.logFile = logFile
    }
}

public enum DevToolSpec {

    // MARK: - 配置字段

    public static func schema(for kind: DevToolKind) -> DevConfigSchema {
        switch kind {
        case .postgres:
            return DevConfigSchema(fields: [
                DevConfigField(key: "port", title: L10n.t("端口"), type: .port, defaultValue: .int(5432)),
                DevConfigField(key: "listen", title: L10n.t("监听地址"), help: L10n.t("只允许本机连接时填 127.0.0.1"),
                               type: .select([DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                                              DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                               defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "maxConnections", title: L10n.t("最大连接数"), type: .integer(min: 10, max: 500),
                               defaultValue: .int(100)),
                DevConfigField(key: "sharedBuffers", title: L10n.t("共享内存"), type: .text,
                               defaultValue: .string("128MB"))
            ])
        case .mysql:
            return DevConfigSchema(fields: [
                DevConfigField(key: "port", title: L10n.t("端口"), type: .port, defaultValue: .int(3306)),
                DevConfigField(key: "bind", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "maxConnections", title: L10n.t("最大连接数"), type: .integer(min: 10, max: 1000),
                               defaultValue: .int(151)),
                DevConfigField(key: "bufferPool", title: L10n.t("缓冲池大小"), type: .text,
                               defaultValue: .string("128M"))
            ])
        case .redis:
            return DevConfigSchema(fields: [
                DevConfigField(key: "port", title: L10n.t("端口"), type: .port, defaultValue: .int(6379)),
                DevConfigField(key: "bind", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "databases", title: L10n.t("数据库数量"), type: .integer(min: 1, max: 64),
                               defaultValue: .int(16)),
                DevConfigField(key: "appendOnly", title: L10n.t("开启 AOF 持久化"), type: .toggle,
                               defaultValue: .bool(false)),
                DevConfigField(key: "maxMemory", title: L10n.t("最大内存"), help: L10n.t("0 表示不限制"),
                               type: .text, defaultValue: .string("0")),
                DevConfigField(key: "requirePass", title: L10n.t("认证口令"), type: .secret,
                               defaultValue: .string(""))
            ])
        case .mailpit:
            return DevConfigSchema(fields: [
                DevConfigField(key: "smtpPort", title: L10n.t("SMTP 端口"), type: .port, defaultValue: .int(1025)),
                DevConfigField(key: "httpPort", title: L10n.t("网页端口"), type: .port, defaultValue: .int(8025)),
                DevConfigField(key: "bind", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "maxMessages", title: L10n.t("最多保留邮件"), type: .integer(min: 100, max: 100000),
                               defaultValue: .int(5000))
            ])
        case .llamaCpp:
            return DevConfigSchema(fields: [
                DevConfigField(key: "modelPath", title: L10n.t("模型文件"), help: L10n.t("GGUF 模型文件的完整路径"),
                               type: .filePath, defaultValue: .string(""), required: true),
                DevConfigField(key: "port", title: L10n.t("端口"), type: .port, defaultValue: .int(8080)),
                DevConfigField(key: "host", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "contextSize", title: L10n.t("上下文长度"), type: .integer(min: 512, max: 131072),
                               defaultValue: .int(4096)),
                DevConfigField(key: "gpuLayers", title: L10n.t("GPU 层数"), help: L10n.t("-1 表示全部卸载到 GPU"),
                               type: .integer(min: -1, max: 200), defaultValue: .int(-1)),
                DevConfigField(key: "threads", title: L10n.t("CPU 线程数"), type: .integer(min: 1, max: 64),
                               defaultValue: .int(4)),
                DevConfigField(key: "extraArgs", title: L10n.t("额外参数"), type: .textArea,
                               defaultValue: .string(""))
            ])
        case .mlx:
            return DevConfigSchema(fields: [
                DevConfigField(key: "model", title: L10n.t("模型"), help: L10n.t("Hugging Face 上的模型名"),
                               type: .text, defaultValue: .string("mlx-community/Qwen2.5-0.5B-Instruct-4bit"),
                               required: true),
                DevConfigField(key: "port", title: L10n.t("端口"), type: .port, defaultValue: .int(8080)),
                DevConfigField(key: "host", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1"))
            ])
        case .nginx:
            return DevConfigSchema(fields: [
                DevConfigField(key: "httpPort", title: L10n.t("HTTP 端口"), type: .port, defaultValue: .int(80)),
                DevConfigField(key: "httpsPort", title: L10n.t("HTTPS 端口"), type: .port, defaultValue: .int(443)),
                DevConfigField(key: "listenMode", title: L10n.t("端口监听方式"),
                               help: L10n.t("助手转发：nginx 监听高位端口，由助手监听 80/443 再转发过去。直接监听：由特权助手以 root 启动 nginx，直接绑定 80/443，不经过转发。"),
                               type: .select([
                                   DevConfigOption(value: "helperForward", title: L10n.t("助手转发（推荐）")),
                                   DevConfigOption(value: "direct", title: L10n.t("直接监听 80/443（需要特权助手）"))
                               ]),
                               defaultValue: .string("helperForward")),
                DevConfigField(key: "serverName", title: L10n.t("服务器名"), type: .text,
                               defaultValue: .string("localhost"))
            ])
        case .caddy, .apache:
            return DevConfigSchema(fields: [
                DevConfigField(key: "httpPort", title: L10n.t("HTTP 端口"), type: .port, defaultValue: .int(80)),
                DevConfigField(key: "httpsPort", title: L10n.t("HTTPS 端口"), type: .port, defaultValue: .int(443)),
                DevConfigField(key: "serverName", title: L10n.t("服务器名"), type: .text,
                               defaultValue: .string("localhost"))
            ])
        case .php:
            let pmOptions = [
                DevConfigOption(value: "dynamic", title: L10n.t("动态（按负载伸缩）")),
                DevConfigOption(value: "ondemand", title: L10n.t("按需（有请求才起进程）")),
                DevConfigOption(value: "static", title: L10n.t("固定数量"))
            ]
            let errorReportingOptions = [
                DevConfigOption(value: "E_ALL", title: "E_ALL"),
                DevConfigOption(value: "E_ALL & ~E_DEPRECATED & ~E_STRICT", title: "E_ALL & ~E_DEPRECATED & ~E_STRICT"),
                DevConfigOption(value: "E_ALL & ~E_NOTICE & ~E_DEPRECATED", title: "E_ALL & ~E_NOTICE & ~E_DEPRECATED"),
                DevConfigOption(value: "E_ALL & ~E_NOTICE", title: "E_ALL & ~E_NOTICE"),
                DevConfigOption(value: "0", title: L10n.t("关闭（0）"))
            ]
            return DevConfigSchema(fields: [
                // FPM 进程与监听
                DevConfigField(key: "port", title: L10n.t("FPM 端口"), type: .port, defaultValue: .int(9000)),
                DevConfigField(key: "bind", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "pmMode", title: L10n.t("进程管理模式"), type: .select(pmOptions),
                               defaultValue: .string("dynamic")),
                DevConfigField(key: "pmMaxChildren", title: L10n.t("最大子进程数"), type: .integer(min: 1, max: 256),
                               defaultValue: .int(5)),
                DevConfigField(key: "pmStartServers", title: L10n.t("启动时子进程数"),
                               help: L10n.t("仅动态模式生效"), type: .integer(min: 1, max: 128),
                               defaultValue: .int(2)),
                DevConfigField(key: "pmMinSpareServers", title: L10n.t("最少空闲进程"),
                               help: L10n.t("仅动态模式生效"), type: .integer(min: 1, max: 128),
                               defaultValue: .int(1)),
                DevConfigField(key: "pmMaxSpareServers", title: L10n.t("最多空闲进程"),
                               help: L10n.t("仅动态模式生效"), type: .integer(min: 1, max: 128),
                               defaultValue: .int(3)),
                DevConfigField(key: "pmMaxRequests", title: L10n.t("进程最大请求数"),
                               help: L10n.t("每个子进程处理多少个请求后重启，0 表示不限制"),
                               type: .integer(min: 0, max: 100000), defaultValue: .int(0)),
                DevConfigField(key: "requestTerminateTimeout", title: L10n.t("请求超时（秒）"),
                               help: L10n.t("单个请求允许运行的最长时间，0 表示不限制"),
                               type: .integer(min: 0, max: 3600), defaultValue: .int(60)),
                // php.ini 运行参数
                DevConfigField(key: "memoryLimit", title: L10n.t("内存上限"), type: .text,
                               defaultValue: .string("128M")),
                DevConfigField(key: "uploadMaxFilesize", title: L10n.t("上传文件大小上限"), type: .text,
                               defaultValue: .string("2M")),
                DevConfigField(key: "postMaxSize", title: L10n.t("POST 数据上限"), type: .text,
                               defaultValue: .string("8M")),
                DevConfigField(key: "maxExecutionTime", title: L10n.t("脚本最长执行时间（秒）"),
                               help: L10n.t("0 表示不限制"), type: .integer(min: 0, max: 3600),
                               defaultValue: .int(30)),
                DevConfigField(key: "maxInputTime", title: L10n.t("输入解析超时（秒）"),
                               help: L10n.t("-1 表示不限制"), type: .integer(min: -1, max: 3600),
                               defaultValue: .int(60)),
                DevConfigField(key: "maxInputVars", title: L10n.t("最大输入变量数"),
                               type: .integer(min: 100, max: 100000), defaultValue: .int(1000)),
                DevConfigField(key: "dateTimezone", title: L10n.t("时区"), type: .text,
                               defaultValue: .string("Asia/Shanghai")),
                DevConfigField(key: "defaultCharset", title: L10n.t("默认字符集"), type: .text,
                               defaultValue: .string("UTF-8")),
                DevConfigField(key: "displayErrors", title: L10n.t("显示错误"), type: .toggle,
                               defaultValue: .bool(true)),
                DevConfigField(key: "displayStartupErrors", title: L10n.t("显示启动错误"), type: .toggle,
                               defaultValue: .bool(false)),
                DevConfigField(key: "logErrors", title: L10n.t("记录错误日志"), type: .toggle,
                               defaultValue: .bool(true)),
                DevConfigField(key: "errorReporting", title: L10n.t("错误报告级别"), type: .select(errorReportingOptions),
                               defaultValue: .string("E_ALL")),
                DevConfigField(key: "exposePhp", title: L10n.t("响应头暴露 PHP 版本"),
                               help: L10n.t("在 X-Powered-By 响应头中显示 PHP 版本"), type: .toggle,
                               defaultValue: .bool(false)),
                DevConfigField(key: "allowUrlFopen", title: L10n.t("允许打开远程 URL"), type: .toggle,
                               defaultValue: .bool(true)),
                DevConfigField(key: "fileUploads", title: L10n.t("允许文件上传"), type: .toggle,
                               defaultValue: .bool(true)),
                // 会话
                DevConfigField(key: "sessionGcMaxLifetime", title: L10n.t("会话有效时间（秒）"),
                               type: .integer(min: 60, max: 864000), defaultValue: .int(1440)),
                DevConfigField(key: "sessionCookieHttpOnly", title: L10n.t("会话 Cookie 仅 HTTP 可读"),
                               type: .toggle, defaultValue: .bool(true)),
                DevConfigField(key: "sessionCookieSecure", title: L10n.t("会话 Cookie 仅 HTTPS 发送"),
                               type: .toggle, defaultValue: .bool(false)),
                DevConfigField(key: "sessionSavePath", title: L10n.t("会话保存目录"),
                               help: L10n.t("留空使用系统默认目录"), type: .text, defaultValue: .string("")),
                // OPcache
                DevConfigField(key: "opcacheEnable", title: L10n.t("启用 OPcache"), type: .toggle,
                               defaultValue: .bool(true)),
                DevConfigField(key: "opcacheMemory", title: L10n.t("OPcache 内存（MB）"),
                               type: .integer(min: 8, max: 1024), defaultValue: .int(128)),
                DevConfigField(key: "opcacheMaxFiles", title: L10n.t("OPcache 最大文件数"),
                               type: .integer(min: 1000, max: 100000), defaultValue: .int(10000)),
                // 其他
                DevConfigField(key: "disableFunctions", title: L10n.t("禁用的函数"),
                               help: L10n.t("逗号分隔，例如 exec,shell_exec"), type: .text,
                               defaultValue: .string("")),
                DevConfigField(key: "extraIni", title: L10n.t("额外 php.ini 设置"),
                               help: L10n.t("每行一条，例如 extension=redis.so"), type: .textArea,
                               defaultValue: .string("")),
                DevConfigField(key: "phpEnabledExtensions", title: L10n.t("启用的动态扩展"),
                               help: L10n.t("由 PHP 模块管理维护，逗号分隔的 .so 文件名"), type: .text,
                               defaultValue: .string(""))
            ])
        case .cloudflared:
            return DevConfigSchema(fields: [
                DevConfigField(key: "mode", title: L10n.t("模式"), type: .select(
                    [DevConfigOption(value: "quick", title: L10n.t("快速隧道（临时域名）")),
                     DevConfigOption(value: "token", title: L10n.t("命名隧道（需要令牌）"))]),
                    defaultValue: .string("quick")),
                DevConfigField(key: "token", title: L10n.t("隧道令牌"), type: .secret, defaultValue: .string("")),
                DevConfigField(key: "originURL", title: L10n.t("本地地址"), help: L10n.t("例如 http://127.0.0.1:8080"),
                               type: .text, defaultValue: .string("http://127.0.0.1:8080"))
            ])
        case .frp:
            return DevConfigSchema(fields: [
                DevConfigField(key: "role", title: L10n.t("角色"), type: .select(
                    [DevConfigOption(value: "client", title: L10n.t("客户端")),
                     DevConfigOption(value: "server", title: L10n.t("服务端"))]),
                    defaultValue: .string("client")),
                DevConfigField(key: "bindPort", title: L10n.t("服务端监听端口"), type: .port, defaultValue: .int(7000)),
                DevConfigField(key: "serverAddress", title: L10n.t("服务端地址"), type: .text,
                               defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "authToken", title: L10n.t("认证口令"), type: .secret, defaultValue: .string("")),
                DevConfigField(key: "proxyName", title: L10n.t("代理名称"), type: .text, defaultValue: .string("web")),
                DevConfigField(key: "localHost", title: L10n.t("本地地址"), type: .text, defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "localPort", title: L10n.t("本地端口"), type: .port, defaultValue: .int(8080)),
                DevConfigField(key: "remotePort", title: L10n.t("远程端口"), type: .port, defaultValue: .int(6000))
            ])
        case .dnsmasq:
            return DevConfigSchema(fields: [
                DevConfigField(key: "dnsPort", title: L10n.t("DNS 端口"), help: L10n.t("53 端口需要管理员权限"),
                               type: .port, defaultValue: .int(5354)),
                DevConfigField(key: "listen", title: L10n.t("监听地址"), type: .select(
                    [DevConfigOption(value: "127.0.0.1", title: L10n.t("仅本机")),
                     DevConfigOption(value: "0.0.0.0", title: L10n.t("所有网卡"))]),
                    defaultValue: .string("127.0.0.1")),
                DevConfigField(key: "upstream1", title: L10n.t("上游 DNS 一"), type: .text,
                               defaultValue: .string("223.5.5.5")),
                DevConfigField(key: "upstream2", title: L10n.t("上游 DNS 二"), type: .text,
                               defaultValue: .string("1.1.1.1")),
                DevConfigField(key: "cacheSize", title: L10n.t("缓存条数"), type: .integer(min: 0, max: 100000),
                               defaultValue: .int(1000))
            ])
        case .node, .go, .dotnet, .python, .git, .composer, .imagemagick, .sqlite, .wpCli,
             .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf, .acmeSh:
            return DevConfigSchema(fields: [])
        }
    }

    // MARK: - 可执行文件

    /// 主服务可执行文件在安装目录里的候选相对路径（按顺序找第一个存在的）。
    public static func serverBinaryCandidates(for kind: DevToolKind) -> [String] {
        switch kind {
        case .postgres:    return ["bin/postgres", "sbin/postgres", "postgres"]
        case .mysql:       return ["bin/mysqld", "sbin/mysqld", "mysqld"]
        case .redis:       return ["bin/redis-server", "sbin/redis-server", "redis-server"]
        case .mailpit:     return ["bin/mailpit", "mailpit"]
        case .llamaCpp:    return ["bin/llama-server", "build/bin/llama-server", "llama-server"]
        case .mlx:         return ["venv/bin/python", "bin/python3", "venv/bin/python3"]
        case .nginx:       return ["sbin/nginx", "bin/nginx", "nginx"]
        case .caddy:       return ["bin/caddy", "caddy"]
        case .apache:      return ["sbin/httpd", "bin/httpd", "httpd"]
        case .php:         return ["bin/php-fpm", "sbin/php-fpm", "php-fpm", "php-fpm"]
        case .cloudflared: return ["bin/cloudflared", "cloudflared"]
        case .frp:         return ["bin/frpc", "frpc"]
        case .dnsmasq:     return ["sbin/dnsmasq", "bin/dnsmasq", "dnsmasq"]
        case .node, .go, .dotnet, .python, .git, .composer, .imagemagick, .sqlite, .wpCli: return []
        case .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf: return []
        case .acmeSh: return []
        }
    }

    /// frp 服务端可执行文件。
    public static func frpServerBinaryCandidates() -> [String] {
        ["bin/frps", "frps"]
    }

    /// 命令行里要暴露的命令（相对安装目录），用于生成 PATH 软链接。
    public static func exposedBinaries(for kind: DevToolKind) -> [String] {
        switch kind {
        case .node:        return ["bin/node", "bin/npm", "bin/npx", "bin/corepack"]
        case .go:          return ["bin/go", "bin/gofmt"]
        case .python:      return ["bin/python3", "bin/pip3"]
        case .dotnet:      return ["dotnet", "bin/dotnet"]
        case .php:         return ["bin/php"]
        case .postgres:    return ["bin/psql", "bin/pg_dump", "bin/pg_restore", "bin/createdb"]
        case .mysql:       return ["bin/mysql", "bin/mysqldump", "bin/mysqladmin"]
        case .redis:       return ["bin/redis-cli"]
        case .frp:         return ["bin/frpc", "bin/frps"]
        case .dnsmasq:     return ["sbin/dnsmasq", "bin/dnsmasq"]
        case .mailpit:     return ["bin/mailpit"]
        case .llamaCpp:    return ["bin/llama-server", "build/bin/llama-server"]
        case .caddy:       return ["bin/caddy"]
        case .nginx:       return ["sbin/nginx"]
        case .apache:      return ["sbin/httpd", "bin/httpd", "httpd"]
        case .cloudflared: return ["bin/cloudflared"]
        case .mlx:         return []
        case .git:         return ["bin/git"]
        case .composer:    return ["bin/composer"]
        case .imagemagick: return ["bin/magick"]
        case .sqlite:      return ["bin/sqlite3", "bin/sqldiff", "bin/sqlite3_rsync"]
        case .wpCli:       return ["bin/wp-cli"]
        case .deno:        return ["bin/deno"]
        case .bun:         return ["bin/bun"]
        case .pnpm:        return ["bin/pnpm"]
        case .gh:          return ["bin/gh"]
        case .ripgrep:     return ["bin/rg"]
        case .fd:          return ["bin/fd"]
        case .bat:         return ["bin/bat"]
        case .zoxide:      return ["bin/zoxide"]
        case .fzf:         return ["bin/fzf"]
        case .acmeSh:      return ["acme.sh"]
        }
    }

    public static func resolveBinary(for kind: DevToolKind, in installDirectory: URL) -> URL? {
        for candidate in serverBinaryCandidates(for: kind) {
            let url = installDirectory.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    // MARK: - 初始化步骤

    /// 第一次启动前要做的准备（initdb、mysql 初始化等）。返回空数组表示不需要。
    public static func initSteps(for installation: DevInstallation,
                                 paths: DevToolsPaths,
                                 values: [String: DevConfigValue]) throws -> [DevInitStep] {
        let installDir = paths.installationDirectory(for: installation)
        let dataDir = paths.dataDirectory(kind: installation.kind, version: installation.version)
        let logDir = paths.logsDirectory(kind: installation.kind, version: installation.version)
        let reader = DevConfigReader(values)

        switch installation.kind {
        case .postgres:
            guard let initdb = resolveBinary(named: ["bin/initdb", "sbin/initdb", "initdb"], in: installDir) else {
                throw DevToolsError.missingExecutable("initdb")
            }
            return [DevInitStep(executable: initdb,
                                arguments: ["-D", dataDir.path,
                                            "-U", "postgres",
                                            "--auth=trust",
                                            "--encoding=UTF8",
                                            "--no-locale"],
                                workingDirectory: installDir,
                                environment: ["PGDATA": dataDir.path],
                                logFile: logDir.appendingPathComponent("initdb.log"))]
        case .mysql:
            guard let mysqld = resolveBinary(named: ["bin/mysqld", "sbin/mysqld", "mysqld"], in: installDir) else {
                throw DevToolsError.missingExecutable("mysqld")
            }
            return [DevInitStep(executable: mysqld,
                                arguments: ["--initialize-insecure",
                                            "--basedir=\(installDir.path)",
                                            "--datadir=\(dataDir.path)"],
                                workingDirectory: installDir,
                                logFile: logDir.appendingPathComponent("initialize.log"))]
        case .redis:
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            return []
        case .mailpit, .caddy, .cloudflared, .frp, .dnsmasq:
            try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            return []
        case .llamaCpp:
            let modelPath = reader.string("modelPath")
            if !modelPath.isEmpty, !FileManager.default.fileExists(atPath: modelPath) {
                throw DevToolsError.validation([L10n.f("模型文件不存在：{0}", modelPath)])
            }
            return []
        case .mlx:
            return []
        case .nginx, .caddy, .apache:
            return []
        case .php:
            return []
        case .node, .go, .dotnet, .python, .git, .composer, .imagemagick, .sqlite, .wpCli,
             .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf, .acmeSh:
            return []
        }
    }

    // MARK: - PHP 命令行默认配置

    /// 自带的 PHP CLI 默认 php.ini。宿主的 /usr/local/etc/php/php.ini 可能含有已弃用的
    /// 指令，读它会每次在 stderr 打印告警；所以 PHP 命令经包装脚本固定读这里（或
    /// Deep Sleep 为服务生成的配置），绝不落到宿主的默认配置路径。
    public static func defaultPHPIni() -> String {
        """
        ; Deep Sleep 为 PHP 命令行生成的默认配置
        ; 不读取宿主 /usr/local/etc/php/php.ini，避免带入已弃用的指令。
        memory_limit = 256M
        max_execution_time = 0
        error_reporting = E_ALL
        display_errors = On
        display_startup_errors = Off
        log_errors = On
        date.timezone = Asia/Shanghai
        default_charset = "UTF-8"
        expose_php = Off

        """
    }

    /// DevTools/bin/php 的包装脚本：优先用 PHP 服务生成的那份 php.ini，没有时用安装
    /// 目录里的默认配置；清空 PHP_INI_SCAN_DIR，不加载宿主的 conf.d。
    public static func phpCLIWrapperScript(installDirectory: URL, configDirectory: URL) -> String {
        let serviceIni = configDirectory.appendingPathComponent("php.ini").path
        let defaultIni = installDirectory.appendingPathComponent("etc/php.ini").path
        let binary = installDirectory.appendingPathComponent("bin/php").path
        return """
        #!/bin/sh
        # DEEPSLEEP_PHP_WRAPPER
        # Deep Sleep 生成的 PHP 命令包装：固定读取 Deep Sleep 自己的 php.ini。
        CONFIG="\(serviceIni)"
        [ -f "$CONFIG" ] || CONFIG="\(defaultIni)"
        PHP_INI_SCAN_DIR="" exec "\(binary)" -c "$CONFIG" "$@"

        """
    }

    private static func resolveBinary(named candidates: [String], in directory: URL) -> URL? {
        for candidate in candidates {
            let url = directory.appendingPathComponent(candidate)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }
}
