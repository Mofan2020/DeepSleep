//
//  DevPHPExtensions.swift
//  Deep Sleep
//
//  源码编译 PHP 时可选的扩展。每项对应 PHP configure 的参数；
//  需要第三方库的扩展会自动下载并编译依赖（见 DevToolsSourceBuilder）。
//  预编译版本不受这里影响。
//

import Foundation

public enum DevPHPExtension: String, CaseIterable, Identifiable, Codable, Sendable {
    case sodium
    case openssl
    case curl
    case mbstring
    case pdoMysql = "pdo_mysql"
    case pdoPgsql = "pdo_pgsql"
    case mysqli
    case sqlite3
    case pdoSqlite = "pdo_sqlite"
    case fileinfo
    case bcmath
    case exif
    case ftp
    case pcntl
    case sockets
    case gd
    case zip
    case intl
    case pgsql
    case soap
    case calendar
    case shmop
    case sysvmsg
    case sysvsem
    case sysvshm

    public var id: String { rawValue }

    /// 扩展名（同时是界面上的标题）。
    public var title: String { rawValue }

    public var detail: String {
        switch self {
        case .sodium:    return L10n.t("加密与签名（自动编译 libsodium）")
        case .openssl:   return L10n.t("TLS、哈希与证书（自动编译 OpenSSL）")
        case .curl:      return L10n.t("HTTP 与 HTTPS 请求（自动编译 libcurl）")
        case .mbstring:  return L10n.t("多字节字符串（自动编译 Oniguruma）")
        case .pdoMysql:  return L10n.t("MySQL 的 PDO 驱动（mysqlnd）")
        case .pdoPgsql:  return L10n.t("PostgreSQL 的 PDO 驱动（自动编译 libpq 与 OpenSSL）")
        case .mysqli:    return L10n.t("MySQLi 接口（mysqlnd）")
        case .sqlite3:   return L10n.t("SQLite3 数据库")
        case .pdoSqlite: return L10n.t("SQLite 的 PDO 驱动")
        case .fileinfo:  return L10n.t("按内容识别文件类型")
        case .bcmath:    return L10n.t("任意精度数学运算")
        case .exif:      return L10n.t("读取图片 EXIF 元数据")
        case .ftp:       return L10n.t("FTP 客户端支持")
        case .pcntl:     return L10n.t("Unix 进程控制")
        case .sockets:   return L10n.t("底层套接字接口")
        case .gd:        return L10n.t("图像处理（自动编译 libpng、libjpeg-turbo 与 FreeType）")
        case .zip:       return L10n.t("ZIP 压缩包读写（自动编译 libzip）")
        case .intl:      return L10n.t("国际化与本地化（自动编译 ICU）")
        case .pgsql:     return L10n.t("PostgreSQL 原生扩展（自动编译 libpq 与 OpenSSL）")
        case .soap:      return L10n.t("SOAP 协议支持（依赖 libxml2）")
        case .calendar:  return L10n.t("日历转换")
        case .shmop:     return L10n.t("共享内存操作")
        case .sysvmsg:   return L10n.t("System V 消息队列")
        case .sysvsem:   return L10n.t("System V 信号量")
        case .sysvshm:   return L10n.t("System V 共享内存")
        }
    }

    /// 源码编译时默认勾选的扩展：覆盖 Web 应用常见需求。
    public static var defaultSelection: [DevPHPExtension] { allCases }
}
