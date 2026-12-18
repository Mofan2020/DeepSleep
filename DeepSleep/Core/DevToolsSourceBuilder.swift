//
//  DevToolsSourceBuilder.swift
//  Deep Sleep
//
//  「源码编译」安装方式的构建计划：nginx / apache / redis / dnsmasq。
//  每个工具列出依赖源码与构建步骤（configure / make / make install），
//  统一由 DevToolsInstaller 执行，日志写到 logs/build-<kind>-<version>.log。
//
//  说明：源码编译需要 Xcode 命令行工具；nginx / apache 还依赖 pcre2、zlib、
//  openssl（以及 apr、apr-util），这些依赖源码会先下载到 build/deps/ 再构建。
//

import Foundation

public struct DevSourceDependency: Sendable {
    public var name: String
    public var fileName: String
    public var archive: DevArchiveFormat
    public var urls: [DevDownloadURL]
    public var sha256: String?

    public init(name: String, fileName: String, archive: DevArchiveFormat, urls: [DevDownloadURL], sha256: String? = nil) {
        self.name = name
        self.fileName = fileName
        self.archive = archive
        self.urls = urls
        self.sha256 = sha256
    }
}

public struct DevBuildCommand: Sendable {
    /// 可执行文件：绝对路径，或相对源码目录的路径（例如 `./configure`）。
    public var executable: String
    public var arguments: [String]
    public var environment: [String: String]

    public init(executable: String, arguments: [String] = [], environment: [String: String] = [:]) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
    }
}

public struct DevSourceBuildPlan: Sendable {
    public var dependencies: [DevSourceDependency]
    /// 依赖构建步骤（每个依赖构建完安装到 deps/<name> 前缀）。
    public var dependencyCommands: [DevBuildCommand]
    /// 主程序构建步骤（在源码目录里执行；之后安装到 installDir）。
    public var commands: [DevBuildCommand]
    /// 安装命令（在源码目录里执行，把结果装到安装目录）。
    public var installCommands: [DevBuildCommand]
}

public enum DevToolsSourceBuilder {

    private static let pcre2 = DevSourceDependency(
        name: "pcre2", fileName: "pcre2-10.50.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/PCRE2Project/pcre2/releases/download/pcre2-10.50/pcre2-10.50.tar.gz")],
        sha256: "6b82c13aec938cc8187e31d067277160ebd2262524c3ecd2dbf392511d623e4d")

    private static let zlib = DevSourceDependency(
        name: "zlib", fileName: "zlib-1.3.1.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/madler/zlib/releases/download/v1.3.1/zlib-1.3.1.tar.gz")],
        sha256: "9a93b2b7dfdac77ceba5a558a580e74667dd6fede4585b91eefb60f03b72df23")

    private static let openssl = DevSourceDependency(
        name: "openssl", fileName: "openssl-3.5.10.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz")])

    private static let apr = DevSourceDependency(
        name: "apr", fileName: "apr-1.7.6.tar.bz2", archive: .tarBz2,
        urls: [DevDownloadURL(channel: .official, url: "https://dlcdn.apache.org/apr/apr-1.7.6.tar.bz2"),
               DevDownloadURL(channel: .chinaMirror, url: "https://mirrors.tuna.tsinghua.edu.cn/apache/apr/apr-1.7.6.tar.bz2")],
        sha256: "49030d92d2575da735791b496dc322f3ce5cff9494779ba8cc28c7f46c5deb32")

    private static let aprUtil = DevSourceDependency(
        name: "apr-util", fileName: "apr-util-1.6.6.tar.bz2", archive: .tarBz2,
        urls: [DevDownloadURL(channel: .official, url: "https://dlcdn.apache.org/apr/apr-util-1.6.6.tar.bz2"),
               DevDownloadURL(channel: .chinaMirror, url: "https://mirrors.tuna.tsinghua.edu.cn/apache/apr/apr-util-1.6.6.tar.bz2")],
        sha256: "aa77dd25f036731b7246abbfbebe6cc813b42799b62c874bc82bd4e1f90f2918")

    private static func jobs() -> String {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return String(max(1, min(cores, 8)))
    }

    /// 生成构建计划。`depsPrefix` 是依赖安装前缀，`installDir` 是主程序安装前缀，`sourceDir` 是主程序源码目录。
    public static func plan(kind: DevToolKind,
                            depsPrefix: URL,
                            installDir: URL,
                            sourceDir: URL) throws -> DevSourceBuildPlan {
        let j = jobs()
        switch kind {
        case .redis:
            return DevSourceBuildPlan(
                dependencies: [],
                dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "./configure", arguments: ["--prefix=\(installDir.path)", "--without-tls"]),
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j, "MALLOC=libc"])
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
                ])
        case .dnsmasq:
            return DevSourceBuildPlan(
                dependencies: [],
                dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j, "PREFIX=\(installDir.path)"])
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["install", "PREFIX=\(installDir.path)"])
                ])
        case .nginx:
            let pcreDir = depsPrefix.appendingPathComponent("pcre2-src")
            let zlibDir = depsPrefix.appendingPathComponent("zlib-src")
            let sslDir = depsPrefix.appendingPathComponent("openssl-src")
            let configure = DevBuildCommand(
                executable: "./configure",
                arguments: [
                    "--prefix=\(installDir.path)",
                    "--with-pcre=\(pcreDir.path)",
                    "--with-zlib=\(zlibDir.path)",
                    "--with-openssl=\(sslDir.path)",
                    "--with-http_ssl_module",
                    "--with-http_v2_module"
                ])
            return DevSourceBuildPlan(
                dependencies: [pcre2, zlib, openssl],
                dependencyCommands: [],
                commands: [
                    configure,
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j])
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
                ])
        case .apache:
            let aprPrefix = depsPrefix.appendingPathComponent("apr")
            let aprUtilPrefix = depsPrefix.appendingPathComponent("apr-util")
            let pcrePrefix = depsPrefix.appendingPathComponent("pcre2")
            let opensslPrefix = depsPrefix.appendingPathComponent("openssl")
            let configure = DevBuildCommand(
                executable: "./configure",
                arguments: [
                    "--prefix=\(installDir.path)",
                    "--with-apr=\(aprPrefix.path)/bin/apr-1-config",
                    "--with-apr-util=\(aprUtilPrefix.path)/bin/apu-1-config",
                    "--with-pcre=\(pcrePrefix.path)/bin/pcre2-config",
                    "--with-ssl=\(opensslPrefix.path)",
                    "--enable-ssl",
                    "--enable-mods-shared=reallyall",
                    "--with-mpm=prefork"
                ],
                environment: ["PATH": "\(pcrePrefix.path)/bin:/usr/bin:/bin:/usr/sbin:/sbin"])
            return DevSourceBuildPlan(
                dependencies: [apr, aprUtil, pcre2, openssl],
                dependencyCommands: [],
                commands: [
                    configure,
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j])
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
                ])
        default:
            throw DevToolsError.unsupported(L10n.f("{0} 不支持源码编译", kind.displayName))
        }
    }

    /// 依赖的 autotools 配置命令（除 OpenSSL 外都是 ./configure && make install）。
    public static func dependencyCommands(for dependency: DevSourceDependency, prefix: URL) -> [DevBuildCommand] {
        let j = jobs()
        if dependency.name == "openssl" {
            return [
                DevBuildCommand(executable: "./Configure",
                                arguments: ["darwin64-arm64-cc", "shared", "no-tests",
                                            "--prefix=\(prefix.path)",
                                            "--openssldir=\(prefix.path)/ssl"]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install_sw"])
            ]
        }
        var configureArgs = ["--prefix=\(prefix.path)"]
        if dependency.name == "apr-util" {
            let aprConfig = prefix.deletingLastPathComponent().appendingPathComponent("apr/bin/apr-1-config").path
            configureArgs.append("--with-apr=\(aprConfig)")
        }
        return [
            DevBuildCommand(executable: "./configure", arguments: configureArgs),
            DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
            DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
        ]
    }
}
