//
//  DeployCatalog.swift
//  Deep Sleep
//
//  一键部署的软件目录：每张卡片对应一个可部署的网页应用。
//  这里只放纯数据与纯逻辑（需求、下载来源、安装方式、域名生成），
//  实际下载、解压、建库、建站点由 DevDeployService 完成。
//

import Foundation

public enum DeployCategory: String, CaseIterable, Identifiable, Sendable {
    case blog
    case cms
    case docs
    case database
    case cloud
    case custom
    case staticSite

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .blog:       return L10n.t("博客")
        case .cms:        return L10n.t("建站系统")
        case .docs:       return L10n.t("文档与知识库")
        case .database:   return L10n.t("数据库工具")
        case .cloud:      return L10n.t("网盘与协作")
        case .custom:     return L10n.t("自定义")
        case .staticSite: return L10n.t("静态博客")
        }
    }
}

public enum DeployRequirement: String, CaseIterable, Sendable {
    case webServer
    case php
    case mysql
    case node
    case git

    public var title: String {
        switch self {
        case .webServer: return L10n.t("Web 服务器")
        case .php:       return "PHP"
        case .mysql:     return "MySQL"
        case .node:      return "Node.js"
        case .git:       return "Git"
        }
    }
}

public enum DeployArchiveFormat: String, Sendable {
    case zip
    case tarGz
}

public enum DeploySource: Equatable, Sendable {
    /// 固定下载地址。
    case direct(url: String, format: DeployArchiveFormat)
    /// GitHub 最新 Release 里名字带指定前后缀的资产（例如 `grav-admin-2.2.48.zip`）。
    case githubLatestAsset(repo: String, prefix: String, suffix: String, format: DeployArchiveFormat)
    /// 不需要下载（自定义站点、Hexo 项目）。
    case none

    /// 从 GitHub release 的资产名列表里挑出要下载的那个。
    public static func resolveAssetName(_ names: [String], prefix: String, suffix: String) -> String? {
        names.first { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
    }

    /// 资产名是否像压缩包（防止把 .sig / .sha256 当成安装包）。
    public static func isArchiveName(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".zip") || lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") || lower.hasSuffix(".tar.xz")
    }
}

public enum DeployInstallKind: String, Sendable {
    case wordpress
    case typecho
    case phpMyAdmin
    case dokuWiki
    case grav
    case pico
    case drupal
    case nextcloud
    case customPHP
    case hexo
}

public struct DeployAppDescriptor: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let tagline: String
    public let description: String
    public let symbol: String
    public let category: DeployCategory
    public let requirements: [DeployRequirement]
    public let installKind: DeployInstallKind
    public let source: DeploySource
    /// 解压并压平顶层目录后必须存在的文件或目录。
    public let markerPaths: [String]
    /// 部署完成后要提示用户打开的后台或安装入口路径（可选）。
    public let adminPath: String?
    public let defaultName: String
    public let defaultDomainBase: String
    /// 部署完成后页面里显示的下一步提示。
    public let setupHint: String
    /// 是否需要预建一个 MySQL 数据库（安装向导类应用用）。
    public let needsDatabase: Bool
    /// 需要的 MySQL 场景：建库还是只要求 MySQL 已安装。
    public let requiresMySQL: Bool

    public func suggestedDomain(existingDomains: Set<String>) -> String {
        DeployCatalog.uniqueDomain(base: defaultDomainBase, existing: existingDomains)
    }
}

public enum DeployCatalog {

    public static let apps: [DeployAppDescriptor] = [
        DeployAppDescriptor(
            id: "wordpress",
            name: "WordPress",
            tagline: L10n.t("全球使用最广的博客与建站系统"),
            description: L10n.t("从 wordpress.org 下载最新版，自动创建 MySQL 数据库与账号，写入 wp-config.php 并创建 PHP 站点。部署后打开安装入口，填写站点标题与管理员账号即可完成安装。"),
            symbol: "globe",
            category: .blog,
            requirements: [.webServer, .php, .mysql],
            installKind: .wordpress,
            source: .direct(url: "https://wordpress.org/latest.zip", format: .zip),
            markerPaths: ["wp-settings.php"],
            adminPath: "/wp-admin/install.php",
            defaultName: L10n.t("我的 WordPress"),
            defaultDomainBase: "wordpress",
            setupHint: L10n.t("打开安装入口，填写站点标题与管理员账号。"),
            needsDatabase: true,
            requiresMySQL: true),

        DeployAppDescriptor(
            id: "typecho",
            name: "Typecho",
            tagline: L10n.t("轻量的中文博客系统"),
            description: L10n.t("从 GitHub Release 下载最新版 Typecho 并解压成 PHP 站点。安装向导里可以使用 SQLite（无需配置数据库）或填写已有的 MySQL 账号。"),
            symbol: "text.bubble",
            category: .blog,
            requirements: [.webServer, .php],
            installKind: .typecho,
            source: .direct(url: "https://github.com/typecho/typecho/releases/latest/download/typecho.zip", format: .zip),
            markerPaths: ["index.php"],
            adminPath: "/install.php",
            defaultName: L10n.t("我的 Typecho"),
            defaultDomainBase: "typecho",
            setupHint: L10n.t("打开安装入口，数据库可选 SQLite，然后创建管理员账号。"),
            needsDatabase: false,
            requiresMySQL: false),

        DeployAppDescriptor(
            id: "phpmyadmin",
            name: "phpMyAdmin",
            tagline: L10n.t("浏览器里管理 MySQL 数据库"),
            description: L10n.t("下载官方全语言包并写入 config.inc.php（Cookie 登录、随机 blowfish 密钥），直接连到本机 MySQL。打开站点后用 MySQL 账号登录即可管理数据库。"),
            symbol: "tablecells",
            category: .database,
            requirements: [.webServer, .php, .mysql],
            installKind: .phpMyAdmin,
            source: .direct(url: "https://files.phpmyadmin.net/phpMyAdmin/5.2.3/phpMyAdmin-5.2.3-all-languages.zip", format: .zip),
            markerPaths: ["index.php"],
            adminPath: nil,
            defaultName: L10n.t("phpMyAdmin"),
            defaultDomainBase: "phpmyadmin",
            setupHint: L10n.t("打开站点，用 MySQL 的用户名和密码登录（MySQL 端口显示在详情里）。"),
            needsDatabase: false,
            requiresMySQL: true),

        DeployAppDescriptor(
            id: "dokuwiki",
            name: "DokuWiki",
            tagline: L10n.t("不用数据库的文档与知识库"),
            description: L10n.t("下载 DokuWiki 稳定版，文件型存储不需要数据库。部署后打开安装向导设置超级用户与访问策略，页面内容保存在站点目录的 data 文件夹里。"),
            symbol: "book.closed",
            category: .docs,
            requirements: [.webServer, .php],
            installKind: .dokuWiki,
            source: .direct(url: "https://download.dokuwiki.org/src/dokuwiki/dokuwiki-stable.tgz", format: .tarGz),
            markerPaths: ["install.php", "doku.php"],
            adminPath: "/install.php",
            defaultName: L10n.t("我的 DokuWiki"),
            defaultDomainBase: "dokuwiki",
            setupHint: L10n.t("打开安装入口，设置管理员账号与初始权限策略。"),
            needsDatabase: false,
            requiresMySQL: false),

        DeployAppDescriptor(
            id: "grav",
            name: "Grav",
            tagline: L10n.t("现代 Flat-File CMS，自带后台"),
            description: L10n.t("下载 Grav 官方 admin 版（含管理后台插件），解压即用，不需要数据库。首次访问会根据站点地址引导创建管理员账号，之后从 /admin 进入后台。"),
            symbol: "leaf",
            category: .cms,
            requirements: [.webServer, .php],
            installKind: .grav,
            source: .githubLatestAsset(repo: "getgrav/grav", prefix: "grav-admin-", suffix: ".zip", format: .zip),
            markerPaths: ["index.php", "user"],
            adminPath: "/admin",
            defaultName: L10n.t("我的 Grav"),
            defaultDomainBase: "grav",
            setupHint: L10n.t("打开站点会进入管理员创建页面；完成后从 /admin 管理内容。"),
            needsDatabase: false,
            requiresMySQL: false),

        DeployAppDescriptor(
            id: "pico",
            name: "Pico",
            tagline: L10n.t("只读文件的极简 PHP 博客"),
            description: L10n.t("下载 Pico 最新 Release，解压即用；不需要数据库和后台，文章是站点目录 content 里的 Markdown 文件，主题放在 themes 文件夹。"),
            symbol: "doc.text",
            category: .blog,
            requirements: [.webServer, .php],
            installKind: .pico,
            source: .githubLatestAsset(repo: "picocms/Pico", prefix: "pico-release-", suffix: ".zip", format: .zip),
            markerPaths: ["index.php", "content"],
            adminPath: nil,
            defaultName: L10n.t("我的 Pico"),
            defaultDomainBase: "pico",
            setupHint: L10n.t("打开站点即可看到首页；文章放在站点目录的 content 里，主题放在 themes 里。"),
            needsDatabase: false,
            requiresMySQL: false),

        DeployAppDescriptor(
            id: "drupal",
            name: "Drupal",
            tagline: L10n.t("适合复杂内容结构的企业级 CMS"),
            description: L10n.t("下载 Drupal 最新发行包并创建 PHP 站点，同时预建 MySQL 数据库与账号。部署后打开站点进入安装向导，数据库信息已在详情里准备好。"),
            symbol: "building.2",
            category: .cms,
            requirements: [.webServer, .php, .mysql],
            installKind: .drupal,
            source: .direct(url: "https://www.drupal.org/download-latest/tar.gz", format: .tarGz),
            markerPaths: ["index.php", "core"],
            adminPath: "/core/install.php",
            defaultName: L10n.t("我的 Drupal"),
            defaultDomainBase: "drupal",
            setupHint: L10n.t("打开站点进入安装向导，数据库选择 MySQL 并填入详情里的库名、用户与密码。"),
            needsDatabase: true,
            requiresMySQL: true),

        DeployAppDescriptor(
            id: "nextcloud",
            name: "Nextcloud",
            tagline: L10n.t("私有网盘与在线协作平台"),
            description: L10n.t("下载 Nextcloud 服务端最新压缩包（约 300 MB），创建 PHP 站点并预建 MySQL 数据库与账号。部署后打开站点完成安装向导；需要本机 PHP 带齐 zip、mbstring、pdo_mysql 等扩展。"),
            symbol: "icloud",
            category: .cloud,
            requirements: [.webServer, .php, .mysql],
            installKind: .nextcloud,
            source: .direct(url: "https://download.nextcloud.com/server/releases/latest.zip", format: .zip),
            markerPaths: ["index.php", "occ"],
            adminPath: "/index.php",
            defaultName: L10n.t("我的 Nextcloud"),
            defaultDomainBase: "nextcloud",
            setupHint: L10n.t("打开站点创建管理员，数据库选 MySQL 并填入详情里的库名、用户与密码；如果 PHP 缺少扩展会显示缺哪些。"),
            needsDatabase: true,
            requiresMySQL: true),

        DeployAppDescriptor(
            id: "custom-php",
            name: L10n.t("自定义 PHP 站点"),
            tagline: L10n.t("从空白站点开始写自己的页面"),
            description: L10n.t("创建站点目录并写入一个起始 index.php，挂到本机 Web 服务器与 PHP 上。适合自己写代码、或者要手动上传现成 PHP 程序时用。"),
            symbol: "curlybraces",
            category: .custom,
            requirements: [.webServer, .php],
            installKind: .customPHP,
            source: .none,
            markerPaths: [],
            adminPath: nil,
            defaultName: L10n.t("我的 PHP 站点"),
            defaultDomainBase: "site",
            setupHint: L10n.t("站点目录已创建，可以把自己的 PHP 文件放进去。"),
            needsDatabase: false,
            requiresMySQL: false),

        DeployAppDescriptor(
            id: "hexo",
            name: "Hexo",
            tagline: L10n.t("本地生成、预览并推送静态博客"),
            description: L10n.t("接入已有的 Hexo 博客项目，或者新建一个项目。生成静态文件后可以挂到本机 Web 服务器预览，也可以提交并推送到项目的 Git 远端。"),
            symbol: "shippingbox",
            category: .staticSite,
            requirements: [.webServer, .node, .git],
            installKind: .hexo,
            source: .none,
            markerPaths: [],
            adminPath: nil,
            defaultName: L10n.t("我的 Hexo"),
            defaultDomainBase: "hexo",
            setupHint: L10n.t("选择已有 Hexo 项目目录或新建项目，然后生成、预览或推送。"),
            needsDatabase: false,
            requiresMySQL: false)
    ]

    /// 给新部署的卡片生成一个没被占用的域名：`wordpress.test`、`wordpress-2.test`……
    public static func uniqueDomain(base: String, existing: Set<String>) -> String {
        let normalized = base.lowercased()
        let first = "\(normalized).test"
        if !existing.contains(first) { return first }
        var index = 2
        while existing.contains("\(normalized)-\(index).test") { index += 1 }
        return "\(normalized)-\(index).test"
    }
}
