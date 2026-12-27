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

public struct DevSourceRequirement: Hashable, Sendable, Identifiable {
    public var name: String
    public var version: String?
    public var detail: String
    /// true 表示由安装器自动下载并编译，用户不需要自己准备。
    public var automatic: Bool

    public var id: String { name + (version ?? "") }

    public init(name: String, version: String?, detail: String, automatic: Bool) {
        self.name = name
        self.version = version
        self.detail = detail
        self.automatic = automatic
    }

    public var title: String {
        if let version, !version.isEmpty { return "\(name) \(version)" }
        return name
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
                              url: "https://github.com/openssl/openssl/releases/download/openssl-3.5.10/openssl-3.5.10.tar.gz")],
        sha256: "809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03")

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

    /// 源码编译的依赖说明：哪些要用户自己准备（系统工具链），哪些由安装器自动下载并编译。
    /// 界面在「源码编译」入口旁逐条展示，让用户装之前就知道自己是否满足要求。
    public static func sourceRequirements(for kind: DevToolKind) -> [DevSourceRequirement] {
        let toolchain = DevSourceRequirement(
            name: "Xcode 命令行工具",
            version: nil,
            detail: "提供 clang、make 与系统头文件；未安装时无法编译（可在终端运行 xcode-select --install）",
            automatic: false
        )
        func auto(_ dep: DevSourceDependency) -> DevSourceRequirement {
            DevSourceRequirement(name: dep.name,
                                 version: versionIn(dep.fileName),
                                 detail: "安装时自动下载源码并编译，无需手动准备",
                                 automatic: true)
        }
        switch kind {
        case .nginx:
            return [toolchain, auto(pcre2), auto(zlib), auto(openssl)]
        case .apache:
            return [toolchain, auto(apr), auto(aprUtil), auto(pcre2), auto(openssl)]
        case .redis, .dnsmasq:
            return [toolchain]
        case .git:
            return [toolchain]
        default:
            return []
        }
    }

    /// 同步检测 Xcode 命令行工具是否可用（xcode-select -p 指向的目录存在且 make/clang 可执行）。
    /// 只在界面按需调用一次，避免每次渲染都起进程。
    public static func toolchainInstalled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: text)
            && fm.isExecutableFile(atPath: "/usr/bin/make")
            && fm.isExecutableFile(atPath: "/usr/bin/clang")
    }

    /// 依赖项当前的满足状态（供界面标出已安装 / 未安装）。
    public enum RequirementStateKind: String, Sendable {
        case automatic
        case satisfied
        case missing
        case checking
    }

    public struct RequirementState: Identifiable, Equatable, Sendable {
        public let requirement: DevSourceRequirement
        public let kind: RequirementStateKind
        public let label: String
        public let detail: String
        public var id: String { requirement.id }
    }

    public static func requirementStates(for kind: DevToolKind,
                                         toolchainAvailable: Bool?) -> [RequirementState] {
        sourceRequirements(for: kind).map { requirement in
            if requirement.automatic {
                return RequirementState(requirement: requirement,
                                        kind: .automatic,
                                        label: L10n.t("自动下载"),
                                        detail: L10n.t("无需预装：安装源码编译时会自动下载并编译"))
            }
            guard let toolchainAvailable else {
                return RequirementState(requirement: requirement,
                                        kind: .checking,
                                        label: L10n.t("检测中"),
                                        detail: L10n.t("正在检测是否已安装…"))
            }
            if toolchainAvailable {
                return RequirementState(requirement: requirement,
                                        kind: .satisfied,
                                        label: L10n.t("已安装"),
                                        detail: L10n.t("已检测到，可以开始源码编译"))
            }
            return RequirementState(requirement: requirement,
                                    kind: .missing,
                                    label: L10n.t("未安装"),
                                    detail: L10n.t("未安装：需要先安装 Xcode 命令行工具（终端运行 xcode-select --install）"))
        }
    }

    private static func versionIn(_ fileName: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "[0-9]+(?:\\.[0-9]+)+") else { return nil }
        let text = fileName as NSString
        guard let match = regex.firstMatch(in: fileName, range: NSRange(location: 0, length: text.length)) else { return nil }
        return text.substring(with: match.range)
    }

    /// 生成构建计划。`depsPrefix` 是依赖安装前缀，`installDir` 是主程序安装前缀，`sourceDir` 是主程序源码目录。
    public static func plan(kind: DevToolKind,
                            depsPrefix: URL,
                            installDir: URL,
                            sourceDir: URL) throws -> DevSourceBuildPlan {
        let j = jobs()
        switch kind {
        case .redis:
            // Redis 没有 configure 脚本：直接 make，MALLOC=libc 走系统分配器。
            // Redis 8 的顶层 make 默认连 Redis Stack 模块一起构建，需要较新的 GNU Make；
            // 这里只构建核心（build redis / install redis），MALLOC=libc 走系统分配器。
            let redisEnv = ["MALLOC": "libc"]
            return DevSourceBuildPlan(
                dependencies: [],
                dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j, "build", "redis"],
                                    environment: redisEnv)
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make",
                                    arguments: ["install", "redis", "PREFIX=\(installDir.path)"],
                                    environment: redisEnv)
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
        case .git:
            // git 没有 configure 脚本：直接 make。关闭需要额外工具链的组件，
            // 保留 HTTP（libcurl 头文件在 Xcode SDK 里）。prefix 写进 make 参数，install 时同样带上。
            let gitArgs = ["NO_GETTEXT=1", "NO_TCLTK=1", "NO_PERL=1", "NO_PYTHON=1",
                           "prefix=\(installDir.path)"]
            return DevSourceBuildPlan(
                dependencies: [],
                dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j] + gitArgs)
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"] + gitArgs)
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
                ] + apacheRelocationCommands(installDir: installDir, depsPrefix: depsPrefix))
        default:
            throw DevToolsError.unsupported(L10n.f("{0} 不支持源码编译", kind.displayName))
        }
    }

    /// Apache 安装后把 APR / APR-UTIL 的动态库搬进安装目录的 lib/ 并改写依赖路径。
    /// 构建目录（build/deps）装完即删，不搬走的话 httpd 会因为找不到 dylib 起不来。
    public static func apacheRelocationCommands(installDir: URL, depsPrefix: URL) -> [DevBuildCommand] {
        let installLib = installDir.appendingPathComponent("lib").path
        let httpd = installDir.appendingPathComponent("bin/httpd").path
        let aprDylib = "\(installLib)/libapr-1.0.dylib"
        let aprUtilDylib = "\(installLib)/libaprutil-1.0.dylib"
        let aprSource = "\(depsPrefix.path)/apr/lib/libapr-1.0.dylib"
        let aprUtilSource = "\(depsPrefix.path)/apr-util/lib/libaprutil-1.0.dylib"
        return [
            DevBuildCommand(executable: "/bin/mkdir", arguments: ["-p", installLib]),
            DevBuildCommand(executable: "/bin/cp", arguments: [aprSource, aprDylib]),
            DevBuildCommand(executable: "/bin/cp", arguments: [aprUtilSource, aprUtilDylib]),
            DevBuildCommand(executable: "/usr/bin/install_name_tool",
                            arguments: ["-id", "@loader_path/libapr-1.0.dylib", aprDylib]),
            DevBuildCommand(executable: "/usr/bin/install_name_tool",
                            arguments: ["-id", "@loader_path/libaprutil-1.0.dylib", aprUtilDylib]),
            DevBuildCommand(executable: "/usr/bin/install_name_tool",
                            arguments: ["-change", aprSource, "@loader_path/libapr-1.0.dylib", aprUtilDylib]),
            DevBuildCommand(executable: "/usr/bin/install_name_tool",
                            arguments: ["-change", aprSource, "@loader_path/../lib/libapr-1.0.dylib", httpd]),
            DevBuildCommand(executable: "/usr/bin/install_name_tool",
                            arguments: ["-change", aprUtilSource, "@loader_path/../lib/libaprutil-1.0.dylib", httpd]),
            // install_name_tool 会破坏原来的 ad-hoc 签名，arm64 上必须补签后才能运行。
            DevBuildCommand(executable: "/usr/bin/codesign", arguments: ["--force", "-s", "-", aprDylib]),
            DevBuildCommand(executable: "/usr/bin/codesign", arguments: ["--force", "-s", "-", aprUtilDylib]),
            DevBuildCommand(executable: "/usr/bin/codesign", arguments: ["--force", "-s", "-", httpd])
        ]
    }

    /// 依赖的 autotools 配置命令（除 OpenSSL 外都是 ./configure && make install）。
    public static func dependencyCommands(for dependency: DevSourceDependency, prefix: URL) -> [DevBuildCommand] {
        let j = jobs()
        if dependency.name == "openssl" {
            // 只构建静态库：Apache 的 mod_ssl 要把它链接进 .so，动态库会带着
            // build/deps 的临时路径，安装目录搬走后就加载不到了。
            return [
                DevBuildCommand(executable: "./Configure",
                                arguments: ["darwin64-arm64-cc", "no-shared", "no-tests",
                                            "--prefix=\(prefix.path)",
                                            "--openssldir=\(prefix.path)/ssl"]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install_sw"])
            ]
        }
        var configureArgs = ["--prefix=\(prefix.path)"]
        // pcre2 静态编译（链接进 httpd，不留 dylib 依赖）。
        // apr / apr-util 必须保持动态库构建：Apache 的构建用 APR 自己的 libtool
        // 生成共享模块，APR 用 --disable-shared 编时那个 libtool 只会产出静态 .a，
        // 结果所有 mod_*.so 都变成 .a 文件。它们的 dylib 在安装后复制进 lib/ 并改 rpath。
        if dependency.name == "pcre2" {
            configureArgs.append("--disable-shared")
            configureArgs.append("--enable-static")
        }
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
