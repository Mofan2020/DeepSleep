//
//  DevToolsModels.swift
//  Deep Sleep
//
//  开发者工具（本地开发栈）的数据模型：
//  - 工具种类（17 种）、分类、安装方式、下载线路；
//  - 配置字段类型与默认值；
//  - 已安装的安装记录、本地站点、设置与存档；
//  - 服务运行状态（内存态）与错误类型。
//
//  所有状态最终由 `DevToolsService` 统一管理；本文件只定义纯数据与轻量校验。
//

import Foundation

// MARK: - 分类

public enum DevToolCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case database
    case web
    case runtime
    case llm
    case mail
    case network
    case dns
    case cli

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .database: return L10n.t("数据库")
        case .web:      return L10n.t("Web 服务器")
        case .runtime:  return L10n.t("编程语言")
        case .llm:      return L10n.t("本地模型")
        case .mail:     return L10n.t("邮件")
        case .network:  return L10n.t("内网穿透")
        case .dns:      return L10n.t("DNS")
        case .cli:      return L10n.t("命令行工具")
        }
    }

    /// 软件包页分类筛选的展示顺序。用户指定的六类在前，本地模型与命令行工具附在后面。
    public static let displayOrder: [DevToolCategory] = [.web, .network, .runtime, .mail, .dns, .database, .cli, .llm]

    public var symbol: String {
        switch self {
        case .database: return "cylinder.split.1x2"
        case .web:      return "globe"
        case .runtime:  return "shippingbox"
        case .llm:      return "brain"
        case .mail:     return "envelope"
        case .network:  return "network"
        case .dns:      return "network.badge.shield.half.filled"
        case .cli:      return "terminal"
        }
    }
}

// MARK: - 工具种类

public enum DevToolKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case postgres
    case mysql
    case mailpit
    case llamaCpp = "llama-cpp"
    case mlx
    case nginx
    case caddy
    case apache
    case cloudflared
    case frp
    case php
    case node
    case go
    case dotnet
    case python
    case redis
    case dnsmasq
    case git
    case composer
    case imagemagick
    case sqlite
    case wpCli = "wp-cli"
    case deno
    case bun
    case pnpm
    case gh
    case ripgrep
    case fd
    case bat
    case zoxide
    case fzf
    case acmeSh = "acme-sh"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .postgres:    return "PostgreSQL"
        case .mysql:       return "MySQL"
        case .mailpit:     return "Mailpit"
        case .llamaCpp:    return "llama.cpp"
        case .mlx:         return "MLX"
        case .nginx:       return "Nginx"
        case .caddy:       return "Caddy"
        case .apache:      return "Apache HTTP Server"
        case .cloudflared: return "Cloudflare Tunnel"
        case .frp:         return "frp"
        case .php:         return "PHP"
        case .node:        return "Node.js"
        case .go:          return "Go"
        case .dotnet:      return ".NET SDK"
        case .python:      return "Python"
        case .redis:       return "Redis"
        case .dnsmasq:     return "dnsmasq"
        case .git:         return "Git"
        case .composer:    return "Composer"
        case .imagemagick: return "ImageMagick"
        case .sqlite:      return "SQLite"
        case .wpCli:       return "WP-CLI"
        case .deno:        return "Deno"
        case .bun:         return "Bun"
        case .pnpm:        return "pnpm"
        case .gh:          return "GitHub CLI"
        case .ripgrep:     return "ripgrep"
        case .fd:          return "fd"
        case .bat:         return "bat"
        case .zoxide:      return "zoxide"
        case .fzf:         return "fzf"
        case .acmeSh:      return "acme.sh"
        }
    }

    public var category: DevToolCategory {
        switch self {
        case .postgres, .mysql, .redis:
            return .database
        case .nginx, .caddy, .apache:
            return .web
        case .php, .node, .go, .dotnet, .python:
            return .runtime
        case .llamaCpp, .mlx:
            return .llm
        case .mailpit:
            return .mail
        case .cloudflared, .frp:
            return .network
        case .dnsmasq:
            return .dns
        case .git, .composer, .imagemagick, .sqlite, .wpCli,
             .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf, .acmeSh:
            return .cli
        }
    }

    public var symbol: String {
        switch self {
        case .postgres:    return "cylinder.split.1x2"
        case .mysql:       return "cylinder.split.1x2.fill"
        case .mailpit:     return "envelope.open.fill"
        case .llamaCpp:    return "brain.head.profile"
        case .mlx:         return "sparkles"
        case .nginx:       return "server.rack"
        case .caddy:       return "checkmark.shield"
        case .apache:      return "globe.europe.africa.fill"
        case .cloudflared: return "cloud.fill"
        case .frp:         return "arrow.left.arrow.right"
        case .php:         return "chevron.left.forwardslash.chevron.right"
        case .node:        return "hexagon"
        case .go:          return "hare"
        case .dotnet:      return "square.stack.3d.up"
        case .python:      return "pawprint"
        case .redis:       return "bolt.fill"
        case .dnsmasq:     return "network"
        case .git:         return "arrow.triangle.branch"
        case .composer:    return "shippingbox.fill"
        case .imagemagick: return "photo.stack"
        case .sqlite:      return "cylinder"
        case .wpCli:       return "w.circle"
        case .deno:        return "flame"
        case .bun:         return "cup.and.saucer"
        case .pnpm:        return "shippingbox"
        case .gh:          return "cat"
        case .ripgrep:     return "magnifyingglass"
        case .fd:          return "folder"
        case .bat:         return "doc.text"
        case .zoxide:      return "location.north.line"
        case .fzf:         return "list.bullet"
        case .acmeSh:      return "lock.shield"
        }
    }

    public var summary: String {
        switch self {
        case .postgres:    return L10n.t("对象关系型数据库")
        case .mysql:       return L10n.t("MySQL 数据库服务器")
        case .mailpit:     return L10n.t("本地邮件捕获与测试（SMTP + Web）")
        case .llamaCpp:    return L10n.t("llama.cpp 本地推理服务器")
        case .mlx:         return L10n.t("Apple Silicon 上的 MLX 推理服务器（mlx-lm）")
        case .nginx:       return L10n.t("高性能 Web 服务器与反向代理")
        case .caddy:       return L10n.t("自动 HTTPS 的 Web 服务器")
        case .apache:      return L10n.t("Apache HTTP Server")
        case .cloudflared: return L10n.t("Cloudflare Tunnel 客户端")
        case .frp:         return L10n.t("frp 内网穿透客户端与服务器")
        case .php:         return L10n.t("PHP 命令行与 PHP-FPM")
        case .node:        return L10n.t("Node.js 运行时")
        case .go:          return L10n.t("Go 工具链")
        case .dotnet:      return L10n.t(".NET SDK")
        case .python:      return L10n.t("CPython 运行时（python-build-standalone）")
        case .redis:       return L10n.t("内存键值数据库")
        case .dnsmasq:     return L10n.t("轻量 DNS 与 DHCP 服务器")
        case .git:         return L10n.t("分布式版本控制命令行")
        case .composer:    return L10n.t("PHP 依赖管理工具")
        case .imagemagick: return L10n.t("命令行图片处理套件")
        case .sqlite:      return L10n.t("单文件 SQL 数据库命令行")
        case .wpCli:       return L10n.t("WordPress 命令行管理工具")
        case .deno:        return L10n.t("安全的 TypeScript / JavaScript 运行时")
        case .bun:         return L10n.t("JavaScript 运行时、打包器与测试器")
        case .pnpm:        return L10n.t("高效的 Node.js 包管理器")
        case .gh:          return L10n.t("GitHub 官方命令行工具")
        case .ripgrep:     return L10n.t("高速递归文本搜索")
        case .fd:          return L10n.t("简单快速的 find 替代品")
        case .bat:         return L10n.t("带语法高亮的 cat 替代品")
        case .zoxide:      return L10n.t("更聪明的 cd 替代品")
        case .fzf:         return L10n.t("命令行模糊查找器")
        case .acmeSh:      return L10n.t("ACME 自动化证书签发脚本（Let's Encrypt 等）")
        }
    }

    public var homepage: String {
        switch self {
        case .postgres:    return "https://www.postgresql.org/"
        case .mysql:       return "https://www.mysql.com/"
        case .mailpit:     return "https://mailpit.axllent.org/"
        case .llamaCpp:    return "https://github.com/ggml-org/llama.cpp"
        case .mlx:         return "https://github.com/ml-explore/mlx"
        case .nginx:       return "https://nginx.org/"
        case .caddy:       return "https://caddyserver.com/"
        case .apache:      return "https://httpd.apache.org/"
        case .cloudflared: return "https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/"
        case .frp:         return "https://github.com/fatedier/frp"
        case .php:         return "https://www.php.net/"
        case .node:        return "https://nodejs.org/"
        case .go:          return "https://go.dev/"
        case .dotnet:      return "https://dotnet.microsoft.com/"
        case .python:      return "https://www.python.org/"
        case .redis:       return "https://redis.io/"
        case .dnsmasq:     return "https://thekelleys.org.uk/dnsmasq/doc.html"
        case .git:         return "https://git-scm.com/"
        case .composer:    return "https://getcomposer.org/"
        case .imagemagick: return "https://imagemagick.org/"
        case .sqlite:      return "https://sqlite.org/"
        case .wpCli:       return "https://wp-cli.org/"
        case .deno:        return "https://deno.com/"
        case .bun:         return "https://bun.sh/"
        case .pnpm:        return "https://pnpm.io/"
        case .gh:          return "https://cli.github.com/"
        case .ripgrep:     return "https://github.com/BurntSushi/ripgrep"
        case .fd:          return "https://github.com/sharkdp/fd"
        case .bat:         return "https://github.com/sharkdp/bat"
        case .zoxide:      return "https://github.com/ajeetdsouza/zoxide"
        case .fzf:         return "https://github.com/junegunn/fzf"
        case .acmeSh:      return "https://github.com/acmesh-official/acme.sh"
        }
    }

    /// 有没有可以启停的常驻服务。
    ///
    /// Node / Go / .NET / Python 本身是运行时（没有守护进程），只在「软件包」里安装与
    /// 提供终端路径；真正要启停的是数据库、Web 服务器、PHP-FPM、邮件、模型服务、
    /// 隧道与 DNS。
    public var hasService: Bool {
        switch self {
        case .node, .go, .dotnet, .python, .git, .composer, .imagemagick, .sqlite, .wpCli,
             .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf, .acmeSh:
            return false
        default:
            return true
        }
    }

    /// 默认端口（只是默认值，用户可在配置里改）。
    public var defaultPort: Int? {
        switch self {
        case .postgres:    return 5432
        case .mysql:       return 3306
        case .mailpit:     return 1025
        case .llamaCpp:    return 8080
        case .mlx:         return 8080
        case .nginx:       return 8080
        case .caddy:       return 8080
        case .apache:      return 8080
        case .cloudflared: return nil
        case .frp:         return nil
        case .php:         return 9000
        case .node, .go, .dotnet, .python, .git, .composer, .imagemagick, .sqlite, .wpCli: return nil
        case .deno, .bun, .pnpm, .gh, .ripgrep, .fd, .bat, .zoxide, .fzf: return nil
        case .acmeSh:      return nil
        case .redis:       return 6379
        case .dnsmasq:     return 5353
        }
    }
}

// MARK: - 架构与安装方式

public enum DevCPUArch: String, Codable, CaseIterable, Sendable {
    case arm64
    case x86_64

    public static var current: DevCPUArch {
        #if arch(arm64)
        return .arm64
        #else
        return .x86_64
        #endif
    }

    public var title: String {
        switch self {
        case .arm64:  return "Apple Silicon (arm64)"
        case .x86_64: return "Intel (x86_64)"
        }
    }
}

public enum DevInstallMethod: String, Codable, CaseIterable, Identifiable, Sendable {
    case prebuilt
    case sourceBuild
    case pythonVenv

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .prebuilt:   return L10n.t("预编译包")
        case .sourceBuild: return L10n.t("源码编译")
        case .pythonVenv: return L10n.t("Python 虚拟环境")
        }
    }

    public var detail: String {
        switch self {
        case .prebuilt:   return L10n.t("下载官方或镜像站提供的二进制包，解压即用，速度最快")
        case .sourceBuild: return L10n.t("下载源码在本机编译，需要 Xcode 命令行工具，首次需要几分钟")
        case .pythonVenv: return L10n.t("基于已安装的 Python 创建虚拟环境并用 pip 安装")
        }
    }

    public var requiresXcode: Bool { self == .sourceBuild }
}

public enum DevArchiveFormat: String, Codable, Sendable {
    case tarGz
    case tarXz
    case tarBz2
    case zip
    case raw

    public var title: String {
        switch self {
        case .tarGz:  return "tar.gz"
        case .tarXz:  return "tar.xz"
        case .tarBz2: return "tar.bz2"
        case .zip:    return "zip"
        case .raw:    return L10n.t("单文件")
        }
    }
}

public enum DevDownloadChannel: String, Codable, Sendable {
    case official
    case chinaMirror
    case githubProxy
    case custom

    public var title: String {
        switch self {
        case .official:    return L10n.t("官方")
        case .chinaMirror: return L10n.t("国内镜像")
        case .githubProxy: return L10n.t("GitHub 加速")
        case .custom:      return L10n.t("自定义")
        }
    }
}

// MARK: - 下载目录

public struct DevDownloadURL: Codable, Hashable, Sendable {
    public var channel: DevDownloadChannel
    public var url: String

    public init(channel: DevDownloadChannel, url: String) {
        self.channel = channel
        self.url = url
    }
}

/// 安装包里需要下载的单个归档。
public struct DevInstallPart: Codable, Hashable, Sendable {
    public var fileName: String
    public var archive: DevArchiveFormat
    public var sizeBytes: Int64?
    public var sha256: String?
    public var md5: String?
    public var urls: [DevDownloadURL]
    public var stripRoot: Bool

    public init(fileName: String,
                archive: DevArchiveFormat,
                sizeBytes: Int64? = nil,
                sha256: String? = nil,
                md5: String? = nil,
                urls: [DevDownloadURL],
                stripRoot: Bool = true) {
        self.fileName = fileName
        self.archive = archive
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.md5 = md5
        self.urls = urls
        self.stripRoot = stripRoot
    }
    private enum PartCodingKeys: String, CodingKey {
        case fileName, archive, sizeBytes, sha256, md5, urls, stripRoot
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: PartCodingKeys.self)
        fileName = try container.decode(String.self, forKey: .fileName)
        archive = try container.decode(DevArchiveFormat.self, forKey: .archive)
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        md5 = try container.decodeIfPresent(String.self, forKey: .md5)
        urls = try container.decode([DevDownloadURL].self, forKey: .urls)
        stripRoot = try container.decodeIfPresent(Bool.self, forKey: .stripRoot) ?? true
    }
}

/// 一个可安装的版本 + 安装方式。
public struct DevInstallOption: Codable, Hashable, Sendable {
    public var method: DevInstallMethod
    public var arch: DevCPUArch?
    public var fileName: String
    public var archive: DevArchiveFormat
    public var sizeBytes: Int64?
    public var sha256: String?
    public var md5: String?
    public var urls: [DevDownloadURL]
    /// 解压后是否去掉唯一的顶层目录（大多数 tar 包都是 `xxx/...`）。
    public var stripRoot: Bool
    /// 安装完成后用于确认布局的可执行文件相对路径（如 `bin/node`）。
    public var binaryHint: String?
    /// 依赖的另一个工具（例如 MLX 依赖 Python）。
    public var dependsOn: DevToolKind?
    public var notes: String?
    /// 同一安装方式下还要额外下载的归档（例如 PHP 需要 CLI + FPM 两个包）。
    public var extraParts: [DevInstallPart]
    /// 解压后是否把根目录里的可执行文件收进 bin/（.NET SDK 必须保持根目录结构，设为 false）。
    public var normalizeExecutables: Bool

    public init(method: DevInstallMethod,
                arch: DevCPUArch? = nil,
                fileName: String,
                archive: DevArchiveFormat,
                sizeBytes: Int64? = nil,
                sha256: String? = nil,
                md5: String? = nil,
                urls: [DevDownloadURL],
                stripRoot: Bool = true,
                binaryHint: String? = nil,
                dependsOn: DevToolKind? = nil,
                notes: String? = nil,
                extraParts: [DevInstallPart] = [],
                normalizeExecutables: Bool = true) {
        self.method = method
        self.arch = arch
        self.fileName = fileName
        self.archive = archive
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.md5 = md5
        self.urls = urls
        self.stripRoot = stripRoot
        self.binaryHint = binaryHint
        self.dependsOn = dependsOn
        self.notes = notes
        self.extraParts = extraParts
        self.normalizeExecutables = normalizeExecutables
    }

    private enum CodingKeys: String, CodingKey {
        case method, arch, fileName, archive, sizeBytes, sha256, md5, urls
        case stripRoot, binaryHint, dependsOn, notes, extraParts, normalizeExecutables
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        method = try container.decode(DevInstallMethod.self, forKey: .method)
        arch = try container.decodeIfPresent(DevCPUArch.self, forKey: .arch)
        fileName = try container.decode(String.self, forKey: .fileName)
        archive = try container.decode(DevArchiveFormat.self, forKey: .archive)
        sizeBytes = try container.decodeIfPresent(Int64.self, forKey: .sizeBytes)
        sha256 = try container.decodeIfPresent(String.self, forKey: .sha256)
        md5 = try container.decodeIfPresent(String.self, forKey: .md5)
        urls = try container.decode([DevDownloadURL].self, forKey: .urls)
        stripRoot = try container.decodeIfPresent(Bool.self, forKey: .stripRoot) ?? true
        binaryHint = try container.decodeIfPresent(String.self, forKey: .binaryHint)
        dependsOn = try container.decodeIfPresent(DevToolKind.self, forKey: .dependsOn)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        extraParts = try container.decodeIfPresent([DevInstallPart].self, forKey: .extraParts) ?? []
        normalizeExecutables = try container.decodeIfPresent(Bool.self, forKey: .normalizeExecutables) ?? true
    }

    /// 主归档 + 附加归档。
    public var parts: [DevInstallPart] {
        var list = [DevInstallPart(fileName: fileName, archive: archive, sizeBytes: sizeBytes,
                                   sha256: sha256, md5: md5, urls: urls, stripRoot: stripRoot)]
        list.append(contentsOf: extraParts)
        return list
    }
}

public struct DevToolRelease: Codable, Hashable, Identifiable, Sendable {
    public var version: String
    public var channelLabel: String?
    public var options: [DevInstallOption]

    public var id: String { version }

    public init(version: String, channelLabel: String? = nil, options: [DevInstallOption]) {
        self.version = version
        self.channelLabel = channelLabel
        self.options = options
    }
}

public struct DevToolCatalogEntry: Codable, Hashable, Identifiable, Sendable {
    public var kind: DevToolKind
    public var releases: [DevToolRelease]

    public var id: String { kind.rawValue }

    public init(kind: DevToolKind, releases: [DevToolRelease]) {
        self.kind = kind
        self.releases = releases
    }
}

// MARK: - 配置

public enum DevConfigValue: Codable, Hashable, Sendable {
    case string(String)
    case int(Int)
    case bool(Bool)

    public var stringValue: String {
        switch self {
        case .string(let value): return value
        case .int(let value):    return String(value)
        case .bool(let value):   return value ? "true" : "false"
        }
    }

    public var intValue: Int? {
        switch self {
        case .int(let value):    return value
        case .string(let value): return Int(value.trimmingCharacters(in: .whitespacesAndNewlines))
        case .bool:              return nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let value):   return value
        case .string(let value):
            let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["1", "true", "yes", "on"].contains(lower) { return true }
            if ["0", "false", "no", "off"].contains(lower) { return false }
            return nil
        case .int(let value):    return value != 0
        }
    }

    public var displayText: String { stringValue }
}

public struct DevConfigOption: Codable, Hashable, Sendable {
    public var value: String
    public var title: String

    public init(value: String, title: String) {
        self.value = value
        self.title = title
    }
}

public enum DevConfigFieldType: Codable, Hashable, Sendable {
    case text
    case textArea
    case port
    case integer(min: Int?, max: Int?)
    case toggle
    case select([DevConfigOption])
    case filePath
    case directoryPath
    case secret
}

public struct DevConfigField: Codable, Hashable, Identifiable, Sendable {
    public var key: String
    public var title: String
    public var help: String?
    public var type: DevConfigFieldType
    public var defaultValue: DevConfigValue
    public var placeholder: String?
    public var required: Bool

    public var id: String { key }

    public init(key: String,
                title: String,
                help: String? = nil,
                type: DevConfigFieldType,
                defaultValue: DevConfigValue,
                placeholder: String? = nil,
                required: Bool = false) {
        self.key = key
        self.title = title
        self.help = help
        self.type = type
        self.defaultValue = defaultValue
        self.placeholder = placeholder
        self.required = required
    }
}

public struct DevConfigSchema: Codable, Hashable, Sendable {
    public var fields: [DevConfigField]

    public init(fields: [DevConfigField]) {
        self.fields = fields
    }

    public func defaults() -> [String: DevConfigValue] {
        var values: [String: DevConfigValue] = [:]
        for field in fields {
            values[field.key] = field.defaultValue
        }
        return values
    }
}

// MARK: - 安装记录与站点

public enum DevServiceStatus: String, Sendable {
    case stopped
    case starting
    case running
    case stopping

    public var title: String {
        switch self {
        case .stopped:  return L10n.t("已停止")
        case .starting: return L10n.t("启动中")
        case .running:  return L10n.t("运行中")
        case .stopping: return L10n.t("停止中")
        }
    }
}

public struct DevServiceState: Equatable, Sendable {
    public var status: DevServiceStatus
    public var pid: Int32?
    public var startedAt: Date?
    public var lastError: String?
    /// 启动失败的根因是端口占用时，保留结构化占用者信息，
    /// 让界面能在错误旁边直接给出「强制退出」入口。
    public var portConflict: DevPortConflict?

    public init(status: DevServiceStatus = .stopped,
                pid: Int32? = nil,
                startedAt: Date? = nil,
                lastError: String? = nil,
                portConflict: DevPortConflict? = nil) {
        self.status = status
        self.pid = pid
        self.startedAt = startedAt
        self.lastError = lastError
        self.portConflict = portConflict
    }
}

public struct DevInstallation: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var kind: DevToolKind
    public var version: String
    public var method: DevInstallMethod
    public var arch: DevCPUArch?
    /// 相对 DeepTools 根目录的安装目录，例如 `packages/node/26.15.1`。
    public var relativePath: String
    public var installedAt: Date
    public var sizeBytes: Int64?
    /// 结构化配置值（缺省由 schema 默认值补齐）。
    public var config: [String: DevConfigValue]
    /// 用户直接改过的配置文件原文（按相对路径存），存在时优先于模板生成。
    public var rawOverrides: [String: String]
    /// 数据目录是否已经初始化（例如 PostgreSQL 的 initdb）。
    public var initialised: Bool
    public var binaryHint: String?

    public var displayName: String { "\(kind.displayName) \(version)" }

    public init(id: UUID = UUID(),
                kind: DevToolKind,
                version: String,
                method: DevInstallMethod,
                arch: DevCPUArch? = nil,
                relativePath: String,
                installedAt: Date = Date(),
                sizeBytes: Int64? = nil,
                config: [String: DevConfigValue] = [:],
                rawOverrides: [String: String] = [:],
                initialised: Bool = false,
                binaryHint: String? = nil) {
        self.id = id
        self.kind = kind
        self.version = version
        self.method = method
        self.arch = arch
        self.relativePath = relativePath
        self.installedAt = installedAt
        self.sizeBytes = sizeBytes
        self.config = config
        self.rawOverrides = rawOverrides
        self.initialised = initialised
        self.binaryHint = binaryHint
    }
}

// MARK: - 站点配置

public enum DevSiteProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case http
    case https
    case both

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .http:  return L10n.t("仅 HTTP")
        case .https: return L10n.t("仅 HTTPS")
        case .both:  return L10n.t("HTTP 与 HTTPS")
        }
    }

    public var servesHTTP: Bool { self == .http || self == .both }
    public var servesHTTPS: Bool { self == .https || self == .both }
}

public enum DevSiteType: String, Codable, CaseIterable, Identifiable, Sendable {
    case staticSite = "static"
    case php
    case reverseProxy = "reverse-proxy"
    case redirect

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .staticSite:   return L10n.t("静态网站")
        case .php:          return L10n.t("PHP 网站")
        case .reverseProxy: return L10n.t("反向代理")
        case .redirect:     return L10n.t("重定向")
        }
    }

    public var needsDocumentRoot: Bool { self == .staticSite || self == .php }
}

public enum DevSiteCertificateMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case automatic
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .automatic: return L10n.t("自动签发自签名证书")
        case .custom:    return L10n.t("使用已签发的证书")
        }
    }
}

public enum DevCORSMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off
    case any
    case list

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .off:  return L10n.t("不启用（默认同源）")
        case .any:  return L10n.t("允许所有来源")
        case .list: return L10n.t("仅允许指定来源")
        }
    }
}

public struct DevCORSConfig: Codable, Hashable, Sendable {
    public var mode: DevCORSMode
    /// 允许的来源（`mode == .list` 时有效），可写完整来源 `https://a.com` 或裸域名 `a.com`。
    public var origins: [String]
    public var methods: String
    public var headers: String
    public var exposeHeaders: String
    public var credentials: Bool
    public var maxAge: Int

    public init(mode: DevCORSMode = .off,
                origins: [String] = [],
                methods: String = "GET, POST, PUT, PATCH, DELETE, OPTIONS, HEAD",
                headers: String = "*",
                exposeHeaders: String = "",
                credentials: Bool = false,
                maxAge: Int = 86400) {
        self.mode = mode
        self.origins = origins
        self.methods = methods
        self.headers = headers
        self.exposeHeaders = exposeHeaders
        self.credentials = credentials
        self.maxAge = maxAge
    }
}

public enum DevRewriteAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case rewrite
    case redirect301
    case redirect302

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .rewrite:     return L10n.t("内部重写")
        case .redirect301: return L10n.t("外部跳转 301")
        case .redirect302: return L10n.t("外部跳转 302")
        }
    }

    public var redirectCode: Int? {
        switch self {
        case .rewrite: return nil
        case .redirect301: return 301
        case .redirect302: return 302
        }
    }
}

public struct DevRewriteRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var pattern: String
    public var replacement: String
    public var action: DevRewriteAction
    public var enabled: Bool

    public init(id: UUID = UUID(),
                pattern: String = "",
                replacement: String = "",
                action: DevRewriteAction = .rewrite,
                enabled: Bool = true) {
        self.id = id
        self.pattern = pattern
        self.replacement = replacement
        self.action = action
        self.enabled = enabled
    }
}

/// 规则文件里的一条重写规则模板（还未分配 id）。
public struct DevRewriteRuleTemplate: Hashable, Sendable {
    public var pattern: String
    public var replacement: String
    public var action: DevRewriteAction

    public init(pattern: String, replacement: String, action: DevRewriteAction = .rewrite) {
        self.pattern = pattern
        self.replacement = replacement
        self.action = action
    }

    public func makeRule() -> DevRewriteRule {
        DevRewriteRule(pattern: pattern, replacement: replacement, action: action)
    }
}

/// 内置的重写规则文件。用户在站点编辑器里选择一个文件，而不是逐条添加规则。
public struct DevRewriteRuleFile: Identifiable, Sendable {
    public var id: String
    public var title: String
    public var detail: String
    public var rules: [DevRewriteRuleTemplate]

    public func makeRules() -> [DevRewriteRule] {
        rules.map { $0.makeRule() }
    }
}

public enum DevRewriteRuleFiles {
    public static var builtIn: [DevRewriteRuleFile] {
        [
            DevRewriteRuleFile(id: "default-php", title: L10n.t("默认 PHP（default-php）"),
                               detail: L10n.t("PHP 站点默认规则：去掉 URL 中的 index.php，其余路径交给 index.php 前端控制器。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/index\.php$"#, replacement: "/", action: .redirect301)
                               ]),
            DevRewriteRuleFile(id: "wordpress", title: L10n.t("WordPress"),
                               detail: L10n.t("WordPress 固定链接与后台入口规则，配合 PHP 站点 index.php 前端控制器。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/wp-admin$"#, replacement: "/wp-admin/", action: .redirect301),
                                   DevRewriteRuleTemplate(pattern: #"^/feed/?$"#, replacement: "/index.php?feed=rss2", action: .rewrite)
                               ]),
            DevRewriteRuleFile(id: "discuz", title: L10n.t("Discuz!（dz）"),
                               detail: L10n.t("Discuz! 论坛伪静态规则：帖子、版块、空间、门户与群组。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/forum-([0-9]+)-([0-9]+)\.html$"#, replacement: "/forum.php?mod=viewthread&tid=$1&page=$2"),
                                   DevRewriteRuleTemplate(pattern: #"^/thread-([0-9]+)-([0-9]+)-([0-9]+)\.html$"#, replacement: "/forum.php?mod=viewthread&tid=$1&page=$2&extra=page%3D$3"),
                                   DevRewriteRuleTemplate(pattern: #"^/space-uid-([0-9]+)\.html$"#, replacement: "/home.php?mod=space&uid=$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/space-username-(.+)\.html$"#, replacement: "/home.php?mod=space&username=$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/group-([0-9]+)-([0-9]+)\.html$"#, replacement: "/forum.php?mod=group&fid=$1&page=$2"),
                                   DevRewriteRuleTemplate(pattern: #"^/article-([0-9]+)-([0-9]+)\.html$"#, replacement: "/portal.php?mod=view&aid=$1&page=$2"),
                                   DevRewriteRuleTemplate(pattern: #"^/portal-list-([0-9]+)-([0-9]+)\.html$"#, replacement: "/portal.php?mod=list&catid=$1&page=$2")
                               ]),
            DevRewriteRuleFile(id: "thinkphp", title: L10n.t("ThinkPHP"),
                               detail: L10n.t("ThinkPHP pathinfo 模式：不存在的路径交给 index.php 前端控制器。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/index\.php$"#, replacement: "/", action: .redirect301)
                               ]),
            DevRewriteRuleFile(id: "laravel", title: L10n.t("Laravel"),
                               detail: L10n.t("Laravel 入口规则：使用 public/index.php 前端控制器，去掉重复的 index.php。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/index\.php$"#, replacement: "/", action: .redirect301)
                               ]),
            DevRewriteRuleFile(id: "typecho", title: L10n.t("Typecho"),
                               detail: L10n.t("Typecho 伪静态与订阅规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/archives/([0-9]+)/?$"#, replacement: "/index.php/archives/$1/"),
                                   DevRewriteRuleTemplate(pattern: #"^/feed/?$"#, replacement: "/index.php/feed/"),
                                   DevRewriteRuleTemplate(pattern: #"^/index\.php$"#, replacement: "/", action: .redirect301)
                               ]),
            DevRewriteRuleFile(id: "dedecms", title: L10n.t("DedeCMS（织梦）"),
                               detail: L10n.t("DedeCMS 列表与文档伪静态规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/plus/list-([0-9]+)\.html$"#, replacement: "/plus/list.php?tid=$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/plus/list-([0-9]+)-([0-9]+)\.html$"#, replacement: "/plus/list.php?tid=$1&PageNo=$2"),
                                   DevRewriteRuleTemplate(pattern: #"^/plus/view-([0-9]+)-([0-9]+)\.html$"#, replacement: "/plus/view.php?aid=$1&pageno=$2")
                               ]),
            DevRewriteRuleFile(id: "zblogphp", title: L10n.t("Z-BlogPHP"),
                               detail: L10n.t("Z-BlogPHP 文章与分类伪静态规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/post/([0-9]+)\.html$"#, replacement: "/index.php?p=$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/category-([0-9]+)\.html$"#, replacement: "/index.php?cate=$1")
                               ]),
            DevRewriteRuleFile(id: "empirecms", title: L10n.t("EmpireCMS（帝国CMS）"),
                               detail: L10n.t("帝国 CMS 列表页与内容页伪静态规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/list-([0-9]+)-([0-9]+)\.html$"#, replacement: "/e/action/ListInfo.php?classid=$1&page=$2"),
                                   DevRewriteRuleTemplate(pattern: #"^/show-([0-9]+)-([0-9]+)\.html$"#, replacement: "/e/action/ShowInfo.php?classid=$1&id=$2")
                               ]),
            DevRewriteRuleFile(id: "phpcms", title: L10n.t("PHPCMS"),
                               detail: L10n.t("PHPCMS 栏目列表与内容页伪静态规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/list-([0-9]+)-([0-9]+)\.html$"#, replacement: "/index.php?m=content&c=index&a=lists&catid=$1&page=$2"),
                                   DevRewriteRuleTemplate(pattern: #"^/show-([0-9]+)-([0-9]+)-([0-9]+)\.html$"#, replacement: "/index.php?m=content&c=index&a=show&catid=$1&id=$2&page=$3")
                               ]),
            DevRewriteRuleFile(id: "ecshop", title: L10n.t("ECShop"),
                               detail: L10n.t("ECShop 商品与分类伪静态规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/goods-([0-9]+)\.html$"#, replacement: "/goods.php?id=$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/category-([0-9]+)-([A-Za-z0-9_]+)-([0-9]+)\.html$"#, replacement: "/category.php?id=$1&brand=$2&page=$3")
                               ]),
            DevRewriteRuleFile(id: "joomla", title: L10n.t("Joomla"),
                               detail: L10n.t("Joomla SEF 规则：使用 index.php 前端控制器并去掉重复入口。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/index\.php$"#, replacement: "/", action: .redirect301)
                               ]),
            DevRewriteRuleFile(id: "drupal", title: L10n.t("Drupal"),
                               detail: L10n.t("Drupal 节点与简洁链接规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/node/([0-9]+)/?$"#, replacement: "/index.php?q=node/$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/index\.php$"#, replacement: "/", action: .redirect301)
                               ]),
            DevRewriteRuleFile(id: "opencart", title: L10n.t("OpenCart"),
                               detail: L10n.t("OpenCart SEO URL 规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/product/([0-9]+)$"#, replacement: "/index.php?route=product/product&product_id=$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/category/([0-9]+)$"#, replacement: "/index.php?route=product/category&path=$1")
                               ]),
            DevRewriteRuleFile(id: "pbootcms", title: L10n.t("PbootCMS"),
                               detail: L10n.t("PbootCMS 列表与内容详情伪静态规则。"),
                               rules: [
                                   DevRewriteRuleTemplate(pattern: #"^/content/([0-9]+)\.html$"#, replacement: "/index.php?p=/content/$1"),
                                   DevRewriteRuleTemplate(pattern: #"^/about/([0-9]+)\.html$"#, replacement: "/index.php?p=/about/$1")
                               ])
        ]
    }
}

public struct DevSite: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// 例如 `myapp.test` 或 `demo.deepsleep.host`。
    public var domain: String
    public var documentRoot: String
    /// 由哪个已安装的 Web 服务器（nginx / caddy / apache 的 installation id）承载。
    public var serverInstallationID: UUID
    public var phpInstallationID: UUID?
    public var protocolMode: DevSiteProtocol
    public var siteType: DevSiteType
    /// 站点单独指定的 HTTP / HTTPS 端口；nil 表示沿用 Web 服务器配置里的默认端口。
    public var httpPort: Int?
    public var httpsPort: Int?
    public var certificateMode: DevSiteCertificateMode
    /// 自动签发 TLS 证书时使用的 CA id；nil 表示自动选择第一张可用的 CA。
    public var certificateCAID: UUID?
    /// 证书工具里签发的那张叶子证书 id（`certificateMode == .custom` 时由用户选择，`.automatic` 时自动签发）。
    public var certificateID: UUID?
    public var upstreamURL: String?
    public var redirectTarget: String?
    public var redirectStatus: Int
    /// 选择的内置重写规则文件 id；nil 表示没有选择文件（旧站点可能保留自定义 rewriteRules）。
    public var rewriteRuleFileID: String?
    public var rewriteRules: [DevRewriteRule]
    public var cors: DevCORSConfig
    /// 手动配置模式：直接使用 `rawConfig` 作为该站点的配置文件内容。
    public var manualConfig: Bool
    public var rawConfig: String?
    public var extraConfig: String?
    public var createdAt: Date

    public init(id: UUID = UUID(),
                name: String,
                domain: String,
                documentRoot: String = "",
                serverInstallationID: UUID,
                phpInstallationID: UUID? = nil,
                protocolMode: DevSiteProtocol = .http,
                siteType: DevSiteType = .staticSite,
                httpPort: Int? = nil,
                httpsPort: Int? = nil,
                certificateMode: DevSiteCertificateMode = .automatic,
                certificateCAID: UUID? = nil,
                certificateID: UUID? = nil,
                upstreamURL: String? = nil,
                redirectTarget: String? = nil,
                redirectStatus: Int = 301,
                rewriteRuleFileID: String? = nil,
                rewriteRules: [DevRewriteRule] = [],
                cors: DevCORSConfig = DevCORSConfig(),
                manualConfig: Bool = false,
                rawConfig: String? = nil,
                extraConfig: String? = nil,
                createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.domain = domain
        self.documentRoot = documentRoot
        self.serverInstallationID = serverInstallationID
        self.phpInstallationID = phpInstallationID
        self.protocolMode = protocolMode
        self.siteType = siteType
        self.httpPort = httpPort
        self.httpsPort = httpsPort
        self.certificateMode = certificateMode
        self.certificateCAID = certificateCAID
        self.certificateID = certificateID
        self.upstreamURL = upstreamURL
        self.redirectTarget = redirectTarget
        self.redirectStatus = redirectStatus
        self.rewriteRuleFileID = rewriteRuleFileID
        self.rewriteRules = rewriteRules
        self.cors = cors
        self.manualConfig = manualConfig
        self.rawConfig = rawConfig
        self.extraConfig = extraConfig
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, domain, documentRoot, serverInstallationID, phpInstallationID
        case httpsEnabled, protocolMode, siteType, httpPort, httpsPort
        case certificateMode, certificateCAID, certificateID, upstreamURL, redirectTarget, redirectStatus
        case rewriteRuleFileID, rewriteRules, cors, manualConfig, rawConfig, extraConfig, createdAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        domain = try c.decodeIfPresent(String.self, forKey: .domain) ?? ""
        documentRoot = try c.decodeIfPresent(String.self, forKey: .documentRoot) ?? ""
        serverInstallationID = try c.decode(UUID.self, forKey: .serverInstallationID)
        phpInstallationID = try c.decodeIfPresent(UUID.self, forKey: .phpInstallationID)
        if let mode = try c.decodeIfPresent(DevSiteProtocol.self, forKey: .protocolMode) {
            protocolMode = mode
        } else {
            let legacyHTTPS = try c.decodeIfPresent(Bool.self, forKey: .httpsEnabled) ?? false
            protocolMode = legacyHTTPS ? .https : .http
        }
        siteType = try c.decodeIfPresent(DevSiteType.self, forKey: .siteType) ?? .staticSite
        httpPort = try c.decodeIfPresent(Int.self, forKey: .httpPort)
        httpsPort = try c.decodeIfPresent(Int.self, forKey: .httpsPort)
        certificateMode = try c.decodeIfPresent(DevSiteCertificateMode.self, forKey: .certificateMode) ?? .automatic
        certificateCAID = try c.decodeIfPresent(UUID.self, forKey: .certificateCAID)
        certificateID = try c.decodeIfPresent(UUID.self, forKey: .certificateID)
        upstreamURL = try c.decodeIfPresent(String.self, forKey: .upstreamURL)
        redirectTarget = try c.decodeIfPresent(String.self, forKey: .redirectTarget)
        redirectStatus = try c.decodeIfPresent(Int.self, forKey: .redirectStatus) ?? 301
        rewriteRuleFileID = try c.decodeIfPresent(String.self, forKey: .rewriteRuleFileID)
        rewriteRules = try c.decodeIfPresent([DevRewriteRule].self, forKey: .rewriteRules) ?? []
        cors = try c.decodeIfPresent(DevCORSConfig.self, forKey: .cors) ?? DevCORSConfig()
        manualConfig = try c.decodeIfPresent(Bool.self, forKey: .manualConfig) ?? false
        rawConfig = try c.decodeIfPresent(String.self, forKey: .rawConfig)
        extraConfig = try c.decodeIfPresent(String.self, forKey: .extraConfig)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(domain, forKey: .domain)
        try c.encode(documentRoot, forKey: .documentRoot)
        try c.encode(serverInstallationID, forKey: .serverInstallationID)
        try c.encodeIfPresent(phpInstallationID, forKey: .phpInstallationID)
        try c.encode(protocolMode, forKey: .protocolMode)
        try c.encode(siteType, forKey: .siteType)
        try c.encodeIfPresent(httpPort, forKey: .httpPort)
        try c.encodeIfPresent(httpsPort, forKey: .httpsPort)
        try c.encode(certificateMode, forKey: .certificateMode)
        try c.encodeIfPresent(certificateCAID, forKey: .certificateCAID)
        try c.encodeIfPresent(certificateID, forKey: .certificateID)
        try c.encodeIfPresent(upstreamURL, forKey: .upstreamURL)
        try c.encodeIfPresent(redirectTarget, forKey: .redirectTarget)
        try c.encode(redirectStatus, forKey: .redirectStatus)
        try c.encodeIfPresent(rewriteRuleFileID, forKey: .rewriteRuleFileID)
        try c.encode(rewriteRules, forKey: .rewriteRules)
        try c.encode(cors, forKey: .cors)
        try c.encode(manualConfig, forKey: .manualConfig)
        try c.encodeIfPresent(rawConfig, forKey: .rawConfig)
        try c.encodeIfPresent(extraConfig, forKey: .extraConfig)
        try c.encode(createdAt, forKey: .createdAt)
    }
}

public enum DevDownloadPolicy: String, Codable, CaseIterable, Sendable {
    case automatic
    case chinaFirst
    case officialOnly

    public var title: String {
        switch self {
        case .automatic:    return L10n.t("自动选最快线路")
        case .chinaFirst:   return L10n.t("优先国内镜像")
        case .officialOnly: return L10n.t("只用官方源")
        }
    }
}

public struct DevToolsSettings: Codable, Hashable, Sendable {
    public var downloadPolicy: DevDownloadPolicy
    /// 自定义 GitHub 加速前缀，例如 `https://ghfast.top/`（末尾带 /）。
    public var customGitHubProxyPrefix: String
    /// 是否把 DeepSleep 管理的 bin 目录写进 ~/.zshrc 里的注释区块。
    public var zshBlockEnabled: Bool
    /// 有服务运行时退出 DeepSleep 是否先弹确认。
    public var confirmQuitWithServices: Bool
    /// Adminer 数据库管理页面监听的端口。
    public var adminerPort: Int
    /// 是否自动从官方获取版本列表（软件包页打开与软件启动时，过期才刷新）。
    public var autoRefreshCatalog: Bool

    /// 自动刷新的最短间隔（小时）。
    public static let autoRefreshCatalogIntervalHours = 24

    public init(downloadPolicy: DevDownloadPolicy = .automatic,
                customGitHubProxyPrefix: String = "",
                zshBlockEnabled: Bool = false,
                confirmQuitWithServices: Bool = true,
                adminerPort: Int = 8090,
                autoRefreshCatalog: Bool = true) {
        self.downloadPolicy = downloadPolicy
        self.customGitHubProxyPrefix = customGitHubProxyPrefix
        self.zshBlockEnabled = zshBlockEnabled
        self.confirmQuitWithServices = confirmQuitWithServices
        self.adminerPort = adminerPort
        self.autoRefreshCatalog = autoRefreshCatalog
    }

    private enum CodingKeys: String, CodingKey {
        case downloadPolicy, customGitHubProxyPrefix, zshBlockEnabled
        case confirmQuitWithServices, adminerPort
        case autoRefreshCatalog
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        downloadPolicy = try c.decodeIfPresent(DevDownloadPolicy.self, forKey: .downloadPolicy) ?? .automatic
        customGitHubProxyPrefix = try c.decodeIfPresent(String.self, forKey: .customGitHubProxyPrefix) ?? ""
        zshBlockEnabled = try c.decodeIfPresent(Bool.self, forKey: .zshBlockEnabled) ?? false
        confirmQuitWithServices = try c.decodeIfPresent(Bool.self, forKey: .confirmQuitWithServices) ?? true
        adminerPort = try c.decodeIfPresent(Int.self, forKey: .adminerPort) ?? 8090
        autoRefreshCatalog = try c.decodeIfPresent(Bool.self, forKey: .autoRefreshCatalog) ?? true
    }
}

public struct DevToolsArchive: Codable, Equatable, Sendable {
    public static let currentVersion = 2

    public var version: Int
    public var installations: [DevInstallation]
    public var sites: [DevSite]
    public var settings: DevToolsSettings
    /// 退出前处于运行状态的服务安装 id；下次启动时按这份清单恢复运行。
    /// 用户手动停止或服务意外退出会从清单里移除，退出应用本身不会清空。
    public var desiredRunningServiceIDs: [UUID]
    /// Adminer 退出前是否在运行，下次启动时按此恢复。
    public var adminerDesiredRunning: Bool

    public init(version: Int = DevToolsArchive.currentVersion,
                installations: [DevInstallation] = [],
                sites: [DevSite] = [],
                settings: DevToolsSettings = DevToolsSettings(),
                desiredRunningServiceIDs: [UUID] = [],
                adminerDesiredRunning: Bool = false) {
        self.version = version
        self.installations = installations
        self.sites = sites
        self.settings = settings
        self.desiredRunningServiceIDs = desiredRunningServiceIDs
        self.adminerDesiredRunning = adminerDesiredRunning
    }

    private enum CodingKeys: String, CodingKey {
        case version, installations, sites, settings
        case desiredRunningServiceIDs, adminerDesiredRunning
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        installations = try c.decodeIfPresent([DevInstallation].self, forKey: .installations) ?? []
        sites = try c.decodeIfPresent([DevSite].self, forKey: .sites) ?? []
        settings = try c.decodeIfPresent(DevToolsSettings.self, forKey: .settings) ?? DevToolsSettings()
        desiredRunningServiceIDs = try c.decodeIfPresent([UUID].self, forKey: .desiredRunningServiceIDs) ?? []
        adminerDesiredRunning = try c.decodeIfPresent(Bool.self, forKey: .adminerDesiredRunning) ?? false
    }
}

public enum DevToolsRestorePlan {
    /// 应用启动时应该自动启动的服务：已安装、有常驻服务、且退出前处于运行状态。
    /// 运行时（Node / Go / .NET / Python）没有常驻服务，不参与恢复。
    public static func serviceIDsToRestore(desiredIDs: Set<UUID>,
                                           installations: [DevInstallation]) -> [UUID] {
        installations.filter { $0.kind.hasService && desiredIDs.contains($0.id) }.map(\.id)
    }
}

// MARK: - 错误

public enum DevToolsError: LocalizedError, Equatable {
    case validation([String])
    case notInstalled(String)
    case noInstallOptionForArch(DevToolKind, DevCPUArch)
    case downloadFailed(String)
    case cancelled
    case httpStatus(Int, String)
    case checksumMismatch(expected: String, actual: String)
    case archiveFailed(String)
    case missingExecutable(String)
    case missingXcode
    case buildFailed(String)
    case configError(String)
    case launchFailed(String)
    case serviceNotRunning(String)
    case unsupported(String)
    case storageFailed(String)
    case portInUse(port: Int, details: String, occupants: [DevPortOccupant] = [])

    public var errorDescription: String? {
        switch self {
        case .validation(let issues):
            return issues.joined(separator: "\n")
        case .notInstalled(let what):
            return L10n.f("没有安装：{0}", what)
        case .noInstallOptionForArch(let kind, let arch):
            return L10n.f("{0} 没有适用于 {1} 的安装包", kind.displayName, arch.title)
        case .downloadFailed(let reason):
            return L10n.f("下载失败：{0}", reason)
        case .cancelled:
            return L10n.t("已取消")
        case .httpStatus(let status, let url):
            return L10n.f("下载失败（HTTP {0}）：{1}", status, url)
        case .checksumMismatch(let expected, let actual):
            return L10n.f("校验值不一致：期望 {0}，实际 {1}", expected, actual)
        case .archiveFailed(let reason):
            return L10n.f("解压失败：{0}", reason)
        case .missingExecutable(let path):
            return L10n.f("安装后找不到可执行文件：{0}", path)
        case .missingXcode:
            return L10n.t("源码编译需要 Xcode 命令行工具，请先在终端执行 xcode-select --install")
        case .buildFailed(let reason):
            return L10n.f("编译失败：{0}", reason)
        case .configError(let reason):
            return L10n.f("配置错误：{0}", reason)
        case .launchFailed(let reason):
            return L10n.f("启动失败：{0}", reason)
        case .serviceNotRunning(let what):
            return L10n.f("{0} 没有在运行", what)
        case .unsupported(let reason):
            return L10n.f("暂不支持：{0}", reason)
        case .storageFailed(let reason):
            return L10n.f("写入失败：{0}", reason)
        case .portInUse(let port, let details, _):
            return L10n.f("端口 {0} 已被占用：{1}", port, details)
        }
    }
}

// MARK: - 小工具

public enum DevToolPathSanitizer {
    /// 把版本号 / 文件名里的不安全字符去掉，用于目录名与保存文件名。
    public static func safeComponent(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-+"))
        let filtered = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
        let text = String(filtered).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return text.isEmpty ? "unknown" : text
    }

    /// 域名合法性（站点域名用）：小写字母、数字、连字符与点，至少两段。
    public static func isValidDomain(_ raw: String) -> Bool {
        let domain = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !domain.isEmpty, domain.count <= 253, !domain.hasPrefix("."), !domain.hasSuffix(".") else {
            return false
        }
        let labels = domain.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            for scalar in label.unicodeScalars {
                let ok = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "-"
                if !ok { return false }
            }
        }
        return true
    }

    /// 端口范围。
    public static func isValidPort(_ port: Int) -> Bool {
        (1...65535).contains(port)
    }
}

/// 低端口转发到高端口时的内部端口分配。
/// 80 优先 8080，但如果 8080 被别的程序（例如本机另一个服务）占用，就顺延到下一个
/// 空闲端口，而不是让 Web 服务器启动失败。
public enum DevToolsPortPlanner {
    public static let lowPortOffset = 8000

    /// 正在运行的服务已经分配好的内部端口：只要格式合法、没被别的服务占用就沿用。
    /// 诊断重算配置时不能再拿「端口是否被占用」去筛它 —— 占着它的正是这个服务自己的 worker。
    public static func reusableInternalPort(active: Int?,
                                            used: Set<Int>,
                                            externals: Set<Int>) -> Int? {
        guard let active, (1...65535).contains(active),
              !used.contains(active), !externals.contains(active) else { return nil }
        return active
    }

    public static func internalPort(external: Int,
                                    used: Set<Int>,
                                    externals: Set<Int>,
                                    occupied: Set<Int>) -> Int? {
        var candidate = external + lowPortOffset
        while candidate <= 65535 {
            if !used.contains(candidate),
               !externals.contains(candidate),
               !occupied.contains(candidate) {
                return candidate
            }
            candidate += 1
        }
        return nil
    }
}
