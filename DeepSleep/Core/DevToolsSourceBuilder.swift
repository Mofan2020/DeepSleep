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
    /// 相对源码目录的工作目录（例如 Go 的 `src/`）；nil 表示源码根目录。
    public var workingDirectory: String?

    public init(executable: String,
                arguments: [String] = [],
                environment: [String: String] = [:],
                workingDirectory: String? = nil) {
        self.executable = executable
        self.arguments = arguments
        self.environment = environment
        self.workingDirectory = workingDirectory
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

    private static let libsodium = DevSourceDependency(
        name: "libsodium", fileName: "libsodium-1.0.23.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/jedisct1/libsodium/releases/download/1.0.23-RELEASE/libsodium-1.0.23.tar.gz")],
        sha256: "7a43b97568d3a6b6dbfe1ccef8f13a7a0a04d8ec06499c0353014d5bfe47adf4")

    private static let oniguruma = DevSourceDependency(
        name: "oniguruma", fileName: "onig-6.9.10.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/kkos/oniguruma/releases/download/v6.9.10/onig-6.9.10.tar.gz")],
        sha256: "2a5cfc5ae259e4e97f86b68dfffc152cdaffe94e2060b770cb827238d769fc05")

    private static let curl = DevSourceDependency(
        name: "curl", fileName: "curl-8.17.0.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official, url: "https://curl.se/download/curl-8.17.0.tar.gz")],
        sha256: "e8e74cdeefe5fb78b3ae6e90cd542babf788fa9480029cfcee6fd9ced42b7910")

    private static let cmake = DevSourceDependency(
        name: "cmake", fileName: "cmake-4.1.2-macos-universal.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/Kitware/CMake/releases/download/v4.1.2/cmake-4.1.2-macos-universal.tar.gz")],
        sha256: "3be85f5b999e327b1ac7d804cbc9acd767059e9f603c42ec2765f6ab68fbd367")

    private static let libpq = DevSourceDependency(
        name: "libpq", fileName: "postgresql-17.6.tar.bz2", archive: .tarBz2,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://ftp.postgresql.org/pub/source/v17.6/postgresql-17.6.tar.bz2")],
        sha256: "e0630a3600aea27511715563259ec2111cd5f4353a4b040e0be827f94cd7a8b0")

    private static let libpng = DevSourceDependency(
        name: "libpng", fileName: "libpng-1.6.47.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://downloads.sourceforge.net/project/libpng/libpng16/1.6.47/libpng-1.6.47.tar.gz")],
        sha256: "084115c62fe023e3d88cd78764a4d8e89763985ee4b4a085825f7a00d85eafbb")

    private static let libjpegTurbo = DevSourceDependency(
        name: "libjpeg-turbo", fileName: "libjpeg-turbo-3.0.4.tar.gz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.0.4/libjpeg-turbo-3.0.4.tar.gz")],
        sha256: "99130559e7d62e8d695f2c0eaeef912c5828d5b84a0537dcb24c9678c9d5b76b")

    private static let freetype = DevSourceDependency(
        name: "freetype", fileName: "freetype-2.13.3.tar.xz", archive: .tarXz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://download.savannah.gnu.org/releases/freetype/freetype-2.13.3.tar.xz")],
        sha256: "0550350666d427c74daeb85d5ac7bb353acba5f76956395995311a9c6f063289")

    private static let libzip = DevSourceDependency(
        name: "libzip", fileName: "libzip-1.11.4.tar.xz", archive: .tarXz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://libzip.org/download/libzip-1.11.4.tar.xz")],
        sha256: "8a247f57d1e3e6f6d11413b12a6f28a9d388de110adc0ec608d893180ed7097b")

    private static let icu = DevSourceDependency(
        name: "icu", fileName: "icu4c-78.1-sources.tgz", archive: .tarGz,
        urls: [DevDownloadURL(channel: .official,
                              url: "https://github.com/unicode-org/icu/releases/download/release-78.1/icu4c-78.1-sources.tgz")],
        sha256: "6217f58ca39b23127605cfc6c7e0d3475fe4b0d63157011383d716cb41617886")

    private static func jobs() -> String {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        return String(max(1, min(cores, 8)))
    }

    /// 源码编译的依赖说明：哪些要用户自己准备（系统工具链），哪些由安装器自动下载并编译。
    /// 界面在「源码编译」入口旁逐条展示，让用户装之前就知道自己是否满足要求。
    public static func sourceRequirements(for kind: DevToolKind,
                                          phpExtensions: [DevPHPExtension]? = nil) -> [DevSourceRequirement] {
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
        func req(_ name: String, detail: String) -> DevSourceRequirement {
            DevSourceRequirement(name: name, version: nil, detail: detail, automatic: false)
        }
        let python3 = req("Python 3", detail: "源码构建脚本需要 Python 3（终端运行 python3 --version 检查）")
        let go = req("Go", detail: "需要本机已安装 Go 工具链（go 命令）作为源码构建环境")
        let rust = req("Rust", detail: "需要本机已安装 Rust 工具链（cargo 与 rustc）")
        let node = req("Node.js", detail: "需要本机已安装 Node.js 工具链（node 与 npm）")
        let zig = req("Zig", detail: "需要本机已安装 Zig 编译器")
        let php = req("PHP", detail: "需要本机已安装 PHP 运行时来执行源码脚本")
        let dotnet = req(".NET SDK", detail: "需要本机已安装 .NET SDK 来构建 .NET 源码")
        switch kind {
        case .nginx:
            return [toolchain, auto(pcre2), auto(zlib), auto(openssl)]
        case .apache:
            return [toolchain, auto(apr), auto(aprUtil), auto(pcre2), auto(openssl)]
        case .php:
            let selected = phpExtensions ?? DevPHPExtension.defaultSelection
            return [toolchain] + phpDependencies(for: selected).map(auto)
        case .redis, .dnsmasq, .git, .python, .postgres, .imagemagick, .sqlite:
            return [toolchain]
        case .node:
            return [toolchain, python3]
        case .mysql:
            return [toolchain, auto(cmake)]
        case .llamaCpp:
            return [toolchain, auto(cmake)]
        case .mailpit, .caddy, .cloudflared, .frp, .gh, .fzf, .go:
            return [go]
        case .mlx:
            return [python3]
        case .ripgrep, .fd, .bat, .zoxide, .deno:
            return [rust]
        case .bun:
            return [zig]
        case .pnpm:
            return [node]
        case .composer, .wpCli:
            return [php]
        case .dotnet:
            return [dotnet]
        case .acmeSh:
            return []
        }
    }

    /// 常见路径里能否找到某个工具链可执行文件（含应用托管的 bin 目录）。
    private static func toolRequirementAvailable(_ requirement: DevSourceRequirement) -> Bool {
        let fm = FileManager.default
        let home = NSHomeDirectory()
        let appBin = "\(home)/Library/Application Support/DeepSleep/DevTools/bin"
        let candidates: [String]
        switch requirement.name {
        case "Python 3":
            candidates = ["\(appBin)/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"]
        case "Go":
            candidates = ["\(appBin)/go", "/usr/local/go/bin/go", "/opt/homebrew/bin/go", "/usr/local/bin/go"]
        case "Rust":
            candidates = ["\(appBin)/cargo", "\(home)/.cargo/bin/cargo", "/opt/homebrew/bin/cargo", "/usr/local/bin/cargo"]
        case "Node.js":
            candidates = ["\(appBin)/node", "/opt/homebrew/bin/node", "/usr/local/bin/node"]
        case "Zig":
            candidates = ["\(appBin)/zig", "/opt/homebrew/bin/zig", "/usr/local/bin/zig"]
        case "PHP":
            candidates = ["\(appBin)/php", "/opt/homebrew/bin/php", "/usr/local/bin/php", "/usr/bin/php"]
        case ".NET SDK":
            candidates = ["\(appBin)/dotnet", "/usr/local/share/dotnet/dotnet", "/opt/homebrew/bin/dotnet", "/usr/local/bin/dotnet"]
        default:
            candidates = []
        }
        return candidates.contains { fm.isExecutableFile(atPath: $0) }
    }

    /// PHP 源码编译需要自动构建的依赖：按构建顺序排好并去重。
    private static func phpDependencies(for selected: [DevPHPExtension]) -> [DevSourceDependency] {
        let names = Set(selected.map(\.rawValue))
        var deps: [DevSourceDependency] = [zlib]
        func add(_ dep: DevSourceDependency) {
            if !deps.contains(where: { $0.name == dep.name }) { deps.append(dep) }
        }
        // libjpeg-turbo 与 libzip 需要 CMake，排在它们前面。
        if names.contains("gd") || names.contains("zip") { add(cmake) }
        // libpq 的 SSL 连接依赖 OpenSSL，选中 pdo_pgsql 时一并编译。
        if names.contains("openssl") || names.contains("curl") || names.contains("pdo_pgsql") || names.contains("pgsql") { add(openssl) }
        if names.contains("sodium") { add(libsodium) }
        if names.contains("mbstring") { add(oniguruma) }
        if names.contains("curl") { add(curl) }
        if names.contains("pdo_pgsql") || names.contains("pgsql") { add(libpq) }
        if names.contains("gd") { add(libpng); add(libjpegTurbo); add(freetype) }
        if names.contains("zip") { add(libzip) }
        if names.contains("intl") { add(icu) }
        return deps
    }

    /// 当前 Xcode SDK 路径：PHP 的 libxml2、iconv 与 sqlite3 用系统自带的头文件和库。
    private static func sdkPath() -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--sdk", "macosx", "--show-sdk-path"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !path.isEmpty { return path }
        return "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"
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
                                         toolchainAvailable: Bool?,
                                         phpExtensions: [DevPHPExtension]? = nil) -> [RequirementState] {
        sourceRequirements(for: kind, phpExtensions: phpExtensions).map { requirement in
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
                let ok: Bool
                if requirement.name == "Xcode 命令行工具" {
                    ok = true
                } else {
                    ok = toolRequirementAvailable(requirement)
                }
                if ok {
                    return RequirementState(requirement: requirement,
                                            kind: .satisfied,
                                            label: L10n.t("已安装"),
                                            detail: L10n.t("已检测到，可以开始源码编译"))
                }
            }
            let detail: String
            if requirement.name == "Xcode 命令行工具" {
                detail = L10n.t("未安装：需要先安装 Xcode 命令行工具（终端运行 xcode-select --install）")
            } else {
                detail = L10n.f("未安装：需要先安装 {0}", requirement.name)
            }
            return RequirementState(requirement: requirement,
                                    kind: .missing,
                                    label: L10n.t("未安装"),
                                    detail: detail)
        }
    }

    private static func versionIn(_ fileName: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: "[0-9]+(?:\\.[0-9]+)+") else { return nil }
        let text = fileName as NSString
        guard let match = regex.firstMatch(in: fileName, range: NSRange(location: 0, length: text.length)) else { return nil }
        return text.substring(with: match.range)
    }

    /// 把界面里填的「自定义编译参数」拆成参数数组。
    /// 支持用空格分隔与单/双引号包裹带空格的参数；PHP 里不带 `-` 的名字会当作扩展名
    /// 转成 `--enable-<名字>`，其余工具原样附加。
    public static func parseArguments(_ raw: String, expandExtensionNames: Bool = false) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        var escaped = false
        func flush() {
            guard !current.isEmpty else { return }
            if expandExtensionNames && !current.hasPrefix("-") {
                result.append("--enable-\(current)")
            } else {
                result.append(current)
            }
            current = ""
        }
        for ch in raw {
            if escaped {
                current.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" {
                escaped = true
                continue
            }
            if let q = quote {
                if ch == q { quote = nil } else { current.append(ch) }
                continue
            }
            if ch == "\"" || ch == "'" {
                quote = ch
                continue
            }
            if ch.isWhitespace {
                flush()
                continue
            }
            current.append(ch)
        }
        flush()
        return result
    }

    /// 生成构建计划。`depsPrefix` 是依赖安装前缀，`installDir` 是主程序安装前缀，`sourceDir` 是主程序源码目录。
    /// `customArguments` 是用户在安装对话框里填的附加编译参数（configure / build 命令会拼上）。
    public static func plan(kind: DevToolKind,
                            depsPrefix: URL,
                            installDir: URL,
                            sourceDir: URL,
                            phpExtensions: [DevPHPExtension]? = nil,
                            customArguments: [String] = []) throws -> DevSourceBuildPlan {
        let j = jobs()
        let extra = customArguments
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
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j, "build", "redis"] + extra,
                                    environment: redisEnv)
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make",
                                    arguments: ["install", "redis", "PREFIX=\(installDir.path)"] + extra,
                                    environment: redisEnv)
                ])
        case .dnsmasq:
            return DevSourceBuildPlan(
                dependencies: [],
                dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j, "PREFIX=\(installDir.path)"] + extra)
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/make", arguments: ["install", "PREFIX=\(installDir.path)"] + extra)
                ])
        case .git:
            // git 没有 configure 脚本：直接 make。关闭需要额外工具链的组件，
            // 保留 HTTP（libcurl 头文件在 Xcode SDK 里）。prefix 写进 make 参数，install 时同样带上。
            let gitArgs = ["NO_GETTEXT=1", "NO_TCLTK=1", "NO_PERL=1", "NO_PYTHON=1",
                           "prefix=\(installDir.path)"] + extra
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
                ] + extra)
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
                ] + extra,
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
        case .php:
            return try phpPlan(depsPrefix: depsPrefix, installDir: installDir,
                               extensions: phpExtensions ?? DevPHPExtension.defaultSelection,
                               customArguments: extra)
        default:
            return try genericPlan(kind: kind, depsPrefix: depsPrefix, installDir: installDir,
                                   sourceDir: sourceDir, customArguments: extra)
        }
    }

    private static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 除 PHP / 现有 C 工具之外的源码编译计划。
    /// 每种工具都按自己的构建系统给出一套可执行的命令；需要 go / cargo / node / python / zig / dotnet 的
    /// 工具把工具链放在常见路径的 PATH 里，缺失时构建日志会明确报出找不到的可执行文件。
    private static func genericPlan(kind: DevToolKind,
                                    depsPrefix: URL,
                                    installDir: URL,
                                    sourceDir: URL,
                                    customArguments: [String]) throws -> DevSourceBuildPlan {
        let j = jobs()
        let extra = customArguments
        // 与 runBuildCommand 的 PATH 保持一致：应用安装的 bin 目录 + 常见工具链位置。
        let basePath = "\(NSHomeDirectory())/Library/Application Support/DeepSleep/DevTools/bin:\(NSHomeDirectory())/.cargo/bin:/usr/local/go/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        let installBin = installDir.appendingPathComponent("bin").path
        let q = shellQuoted
        func mkdirBin() -> DevBuildCommand {
            DevBuildCommand(executable: "/bin/mkdir", arguments: ["-p", installBin])
        }
        func shell(_ command: String) -> DevBuildCommand {
            DevBuildCommand(executable: "/bin/sh", arguments: ["-c", command])
        }
        func writeExecutable(path: String, content: String) -> [DevBuildCommand] {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
            return [
                DevBuildCommand(executable: "/bin/mkdir", arguments: ["-p", parent]),
                shell("printf '%s' \(q(content)) > \(q(path)) && chmod +x \(q(path))")
            ]
        }
        func goPlan(_ executables: [(name: String, package: String)]) -> DevSourceBuildPlan {
            var commands: [DevBuildCommand] = [mkdirBin()]
            for item in executables {
                commands.append(DevBuildCommand(
                    executable: "/usr/bin/env",
                    arguments: ["go", "build", "-trimpath"] + extra +
                        ["-o", "\(installBin)/\(item.name)", item.package],
                    environment: ["PATH": basePath]
                ))
            }
            return DevSourceBuildPlan(dependencies: [], dependencyCommands: [],
                                      commands: commands, installCommands: [])
        }
        func cargoPlan(_ binary: String) -> DevSourceBuildPlan {
            let built = sourceDir.appendingPathComponent("target/release/\(binary)").path
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [
                    mkdirBin(),
                    DevBuildCommand(executable: "/usr/bin/env",
                                    arguments: ["cargo", "build", "--release"] + extra,
                                    environment: ["PATH": basePath])
                ],
                installCommands: [
                    DevBuildCommand(executable: "/bin/cp", arguments: [built, "\(installBin)/\(binary)"])
                ])
        }
        func cmakeCommands(configureExtra: [String], installCommand: DevBuildCommand? = nil) -> DevSourceBuildPlan {
            let cmakeBin = depsPrefix.appendingPathComponent("cmake-src/CMake.app/Contents/bin/cmake").path
            let env = ["PATH": "\(depsPrefix.path)/cmake-src/CMake.app/Contents/bin:\(basePath)"]
            var cmds: [DevBuildCommand] = [
                DevBuildCommand(executable: cmakeBin,
                                arguments: ["-S", ".", "-B", "build",
                                            "-DCMAKE_BUILD_TYPE=Release",
                                            "-DCMAKE_INSTALL_PREFIX=\(installDir.path)"] + configureExtra + extra,
                                environment: env),
                DevBuildCommand(executable: cmakeBin,
                                arguments: ["--build", "build", "--parallel", j],
                                environment: env)
            ]
            let install: [DevBuildCommand] = installCommand.map { [$0] } ?? [
                DevBuildCommand(executable: cmakeBin, arguments: ["--install", "build"], environment: env)
            ]
            return DevSourceBuildPlan(dependencies: [cmake], dependencyCommands: [],
                                      commands: cmds, installCommands: install)
        }
        func configureMakePlan(configureArgs: [String],
                               environment: [String: String] = [:],
                               makeExtra: [String] = []) -> DevSourceBuildPlan {
            let makeArgs = ["-j", j] + makeExtra
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "./configure",
                                    arguments: configureArgs + extra,
                                    environment: environment),
                    DevBuildCommand(executable: "/usr/bin/make", arguments: makeArgs)
                ],
                installCommands: [DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])])
        }

        switch kind {
        case .go:
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/bin/bash",
                                    arguments: ["src/make.bash"] + extra,
                                    environment: ["PATH": basePath])
                ],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/ditto", arguments: [sourceDir.path, installDir.path])
                ])
        case .node:
            return configureMakePlan(configureArgs: ["--prefix=\(installDir.path)"])
        case .python:
            return configureMakePlan(configureArgs: ["--prefix=\(installDir.path)", "--with-ensurepip=install"])
        case .postgres:
            return configureMakePlan(configureArgs: ["--prefix=\(installDir.path)", "--without-readline"])
        case .mysql:
            return cmakeCommands(configureExtra: ["-DWITH_UNIT_TESTS=OFF", "-DWITH_ROUTER=OFF"])
        case .mailpit:
            return goPlan([("mailpit", ".")])
        case .llamaCpp:
            let copy = shell("mkdir -p \(q(installBin)) && cp build/bin/llama-server build/bin/llama-cli \(q(installBin))/ 2>/dev/null || true")
            return cmakeCommands(configureExtra: ["-DLLAMA_CURL=OFF", "-DLLAMA_BUILD_TESTS=OFF",
                                                  "-DLLAMA_BUILD_SERVER=ON"], installCommand: copy)
        case .mlx:
            let venv = installDir.appendingPathComponent("venv")
            let venvPython = venv.appendingPathComponent("bin/python").path
            let pipEnv = [
                "PATH": basePath,
                "PIP_DISABLE_PIP_VERSION_CHECK": "1",
                "PIP_NO_INPUT": "1"
            ]
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/usr/bin/env", arguments: ["python3", "-m", "venv", venv.path],
                                    environment: ["PATH": basePath]),
                    DevBuildCommand(executable: venvPython,
                                    arguments: ["-m", "pip", "install"] + extra + [sourceDir.path],
                                    environment: pipEnv)
                ],
                installCommands: [])
        case .caddy:
            return goPlan([("caddy", "./cmd/caddy")])
        case .cloudflared:
            return goPlan([("cloudflared", "./cmd/cloudflared")])
        case .frp:
            return goPlan([("frpc", "./cmd/frpc"), ("frps", "./cmd/frps")])
        case .gh:
            return goPlan([("gh", "./cmd/gh")])
        case .fzf:
            return goPlan([("fzf", ".")])
        case .ripgrep:
            return cargoPlan("rg")
        case .fd:
            return cargoPlan("fd")
        case .bat:
            return cargoPlan("bat")
        case .zoxide:
            return cargoPlan("zoxide")
        case .deno:
            return cargoPlan("deno")
        case .bun:
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/bin/sh",
                                    arguments: ["-c", "zig build -Doptimize=ReleaseFast " + extra.map(q).joined(separator: " ")],
                                    environment: ["PATH": basePath]),
                    mkdirBin()
                ],
                installCommands: [
                    DevBuildCommand(executable: "/bin/cp", arguments: ["zig-out/bin/bun", "\(installBin)/bun"])
                ])
        case .pnpm:
            let dest = installDir.appendingPathComponent("share/pnpm")
            let env = ["PATH": basePath]
            let wrapper = "#!/bin/sh\nDIR=\"$(cd \"$(dirname \"$0\")/..\" && pwd)\"\nexec node \"$DIR/share/pnpm/bin/pnpm.cjs\" \"$@\"\n"
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [
                    DevBuildCommand(executable: "/usr/bin/env", arguments: ["npm", "install", "--ignore-scripts"], environment: env),
                    DevBuildCommand(executable: "/usr/bin/env", arguments: ["npm", "run", "build"] + extra, environment: env)
                ],
                installCommands: [
                    DevBuildCommand(executable: "/bin/mkdir", arguments: ["-p", installDir.appendingPathComponent("share").path]),
                    DevBuildCommand(executable: "/usr/bin/ditto", arguments: [sourceDir.path, dest.path])
                ] + writeExecutable(path: "\(installBin)/pnpm", content: wrapper))
        case .composer:
            let dest = installDir.appendingPathComponent("share/composer")
            let wrapper = "#!/bin/sh\nDIR=\"$(cd \"$(dirname \"$0\")/..\" && pwd)\"\nexec php \"$DIR/share/composer/bin/composer\" \"$@\"\n"
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [DevBuildCommand(executable: "/bin/echo", arguments: ["composer source install"])],
                installCommands: [
                    DevBuildCommand(executable: "/bin/mkdir", arguments: ["-p", installDir.appendingPathComponent("share").path]),
                    DevBuildCommand(executable: "/usr/bin/ditto", arguments: [sourceDir.path, dest.path])
                ] + writeExecutable(path: "\(installBin)/composer", content: wrapper))
        case .wpCli:
            let dest = installDir.appendingPathComponent("share/wp-cli")
            let wrapper = "#!/bin/sh\nDIR=\"$(cd \"$(dirname \"$0\")/..\" && pwd)\"\nexec php \"$DIR/share/wp-cli/php/boot-fs.php\" \"$@\"\n"
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [DevBuildCommand(executable: "/bin/echo", arguments: ["wp-cli source install"])],
                installCommands: [
                    DevBuildCommand(executable: "/bin/mkdir", arguments: ["-p", installDir.appendingPathComponent("share").path]),
                    DevBuildCommand(executable: "/usr/bin/ditto", arguments: [sourceDir.path, dest.path])
                ] + writeExecutable(path: "\(installBin)/wp-cli", content: wrapper))
        case .imagemagick:
            return configureMakePlan(configureArgs: ["--prefix=\(installDir.path)", "--without-perl",
                                                     "--without-x", "--disable-docs"])
        case .sqlite:
            let custom = extra.map(q).joined(separator: " ")
            let script = "mkdir -p \(q(installBin)) && if [ -x ./configure ]; then ./configure --prefix=\(q(installDir.path)) \(custom) && make -j\(j) && make install; else cc -O2 -DSQLITE_THREADSAFE=1 -DSQLITE_ENABLE_FTS5 sqlite3.c shell.c -o \(q(installBin))/sqlite3 -lpthread -ldl; fi"
            return DevSourceBuildPlan(dependencies: [], dependencyCommands: [],
                                      commands: [shell(script)], installCommands: [])
        case .acmeSh:
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [DevBuildCommand(executable: "/bin/chmod", arguments: ["+x", "acme.sh"])],
                installCommands: [
                    DevBuildCommand(executable: "/usr/bin/ditto", arguments: [sourceDir.path, installDir.path])
                ])
        case .dotnet:
            let script = "mkdir -p \(q(installBin)) && if [ -d artifacts/bin/Release ]; then cp -R artifacts/bin/Release/. \(q(installDir.path))/; fi"
            return DevSourceBuildPlan(
                dependencies: [], dependencyCommands: [],
                commands: [DevBuildCommand(executable: "/bin/bash",
                                            arguments: ["./build.sh", "--configuration", "Release"] + extra,
                                            environment: ["PATH": basePath])],
                installCommands: [shell(script)])
        default:
            throw DevToolsError.unsupported(L10n.f("{0} 不支持源码编译", kind.displayName))
        }
    }

    /// 从 PHP 官方源码编译 CLI 与 FPM：按选择启用扩展，需要第三方库的扩展自动下载并编译静态依赖。
    private static func phpPlan(depsPrefix: URL,
                                installDir: URL,
                                extensions: [DevPHPExtension],
                                customArguments: [String]) throws -> DevSourceBuildPlan {
        let selected = Set(extensions.map(\.rawValue))
        let deps = phpDependencies(for: extensions)
        let sdk = sdkPath()
        let depsPath = depsPrefix.path

        var configureArgs: [String] = [
            "--prefix=\(installDir.path)",
            "--with-config-file-path=\(installDir.path)/etc",
            "--with-config-file-scan-dir=\(installDir.path)/etc/conf.d",
            "--disable-cgi",
            "--enable-fpm",
            "--with-iconv=\(sdk)/usr",
            "--with-zlib=\(depsPath)/zlib",
            "--without-pear"
        ]
        if !selected.contains("sqlite3") { configureArgs.append("--without-sqlite3") }
        if !selected.contains("pdo_sqlite") { configureArgs.append("--without-pdo-sqlite") }
        if !selected.contains("fileinfo") { configureArgs.append("--disable-fileinfo") }
        if selected.contains("sodium") { configureArgs.append("--with-sodium=\(depsPath)/libsodium") }
        if selected.contains("openssl") { configureArgs.append("--with-openssl=\(depsPath)/openssl") }
        if selected.contains("curl") { configureArgs.append("--with-curl=\(depsPath)/curl") }
        if selected.contains("mbstring") { configureArgs.append("--enable-mbstring") }
        if selected.contains("pdo_mysql") || selected.contains("mysqli") {
            configureArgs.append("--enable-mysqlnd")
        }
        if selected.contains("pdo_mysql") { configureArgs.append("--with-pdo-mysql=mysqlnd") }
        if selected.contains("mysqli") { configureArgs.append("--with-mysqli=mysqlnd") }
        if selected.contains("pdo_pgsql") { configureArgs.append("--with-pdo-pgsql") }
        if selected.contains("bcmath") { configureArgs.append("--enable-bcmath") }
        if selected.contains("exif") { configureArgs.append("--enable-exif") }
        if selected.contains("ftp") { configureArgs.append("--enable-ftp") }
        if selected.contains("pcntl") { configureArgs.append("--enable-pcntl") }
        if selected.contains("sockets") { configureArgs.append("--enable-sockets") }
        if selected.contains("gd") {
            configureArgs.append("--enable-gd")
            configureArgs.append("--with-jpeg")
            configureArgs.append("--with-freetype")
        }
        if selected.contains("zip") { configureArgs.append("--with-zip") }
        if selected.contains("intl") { configureArgs.append("--enable-intl") }
        if selected.contains("pgsql") { configureArgs.append("--with-pgsql") }
        if selected.contains("soap") { configureArgs.append("--enable-soap") }
        if selected.contains("calendar") { configureArgs.append("--enable-calendar") }
        if selected.contains("shmop") { configureArgs.append("--enable-shmop") }
        if selected.contains("sysvmsg") { configureArgs.append("--enable-sysvmsg") }
        if selected.contains("sysvsem") { configureArgs.append("--enable-sysvsem") }
        if selected.contains("sysvshm") { configureArgs.append("--enable-sysvshm") }
        configureArgs.append(contentsOf: customArguments)

        // 全部用显式 CFLAGS/LIBS 环境变量：不依赖宿主机是否装了 pkg-config。
        var env: [String: String] = [
            "LIBXML_CFLAGS": "-I\(sdk)/usr/include/libxml2",
            "LIBXML_LIBS": "-lxml2",
            "SQLITE_CFLAGS": "-I\(sdk)/usr/include",
            "SQLITE_LIBS": "-lsqlite3",
            "ZLIB_CFLAGS": "-I\(depsPath)/zlib/include",
            "ZLIB_LIBS": "-L\(depsPath)/zlib/lib -lz",
            "LIBSODIUM_CFLAGS": "-I\(depsPath)/libsodium/include",
            "LIBSODIUM_LIBS": "-L\(depsPath)/libsodium/lib -lsodium",
            "OPENSSL_CFLAGS": "-I\(depsPath)/openssl/include",
            "OPENSSL_LIBS": "-L\(depsPath)/openssl/lib -lssl -lcrypto",
            "ONIG_CFLAGS": "-I\(depsPath)/oniguruma/include",
            "ONIG_LIBS": "-L\(depsPath)/oniguruma/lib -lonig",
            "CURL_CFLAGS": "-I\(depsPath)/curl/include",
            "CURL_LIBS": "-L\(depsPath)/curl/lib -lcurl -L\(depsPath)/openssl/lib -lssl -lcrypto -L\(depsPath)/zlib/lib -lz",
            "CURL_FEATURES": "SSL",
            "PNG_CFLAGS": "-I\(depsPath)/libpng/include",
            "PNG_LIBS": "-L\(depsPath)/libpng/lib -lpng16 -L\(depsPath)/zlib/lib -lz",
            "JPEG_CFLAGS": "-I\(depsPath)/libjpeg-turbo/include",
            "JPEG_LIBS": "-L\(depsPath)/libjpeg-turbo/lib -ljpeg",
            "FREETYPE2_CFLAGS": "-I\(depsPath)/freetype/include/freetype2",
            "FREETYPE2_LIBS": "-L\(depsPath)/freetype/lib -lfreetype -L\(depsPath)/zlib/lib -lz",
            "LIBZIP_CFLAGS": "-I\(depsPath)/libzip/include",
            "LIBZIP_LIBS": "-L\(depsPath)/libzip/lib -lzip -L\(depsPath)/zlib/lib -lz",
            "ICU_CFLAGS": "-I\(depsPath)/icu/include",
            "ICU_LIBS": "-L\(depsPath)/icu/lib -licui18n -licuio -licuuc -licudata",
            "PGSQL_CFLAGS": "-I\(depsPath)/libpq/include",
            "PGSQL_LIBS": "-L\(depsPath)/libpq/lib -lpq -lpgcommon -lpgport -L\(depsPath)/openssl/lib -lssl -lcrypto -lm",
            // libcurl 的 macOS 网络初始化用到 CoreFoundation/SystemConfiguration/Security；
            // -framework 不能写在 CURL_LIBS 里（PHP 的宏会丢掉），放进 LDFLAGS 全局传给链接器。
            "LDFLAGS": "-framework CoreFoundation -framework SystemConfiguration -framework Security",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"
        ]
        // intl 的 configure 会用 pkg-config 探测 ICU 版本决定 C++ 标准；链接参数已经由 ICU_CFLAGS/ICU_LIBS 提供，
        // 这里只让那个版本探测返回成功，避免没有 pkg-config 的机器落到 C++11。
        if selected.contains("intl") { env["PKG_CONFIG"] = "/usr/bin/true" }
        let j = jobs()
        let copyConfig = "mkdir -p '\(installDir.path)/etc' '\(installDir.path)/bin' && cp php.ini-development '\(installDir.path)/etc/php.ini' && if [ -f '\(installDir.path)/sbin/php-fpm' ]; then cp '\(installDir.path)/sbin/php-fpm' '\(installDir.path)/bin/php-fpm'; fi"
        return DevSourceBuildPlan(
            dependencies: deps,
            dependencyCommands: [],
            commands: [
                DevBuildCommand(executable: "./configure", arguments: configureArgs, environment: env),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j])
            ],
            installCommands: [
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"]),
                DevBuildCommand(executable: "/bin/sh", arguments: ["-c", copyConfig])
            ])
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
        if dependency.name == "zlib" {
            // zlib 只安装静态库：PHP 直接链接 libz.a，不需要把 dylib 带进临时前缀。
            let copy = "mkdir -p '\(prefix.path)/include' '\(prefix.path)/lib' && cp zlib.h zconf.h '\(prefix.path)/include/' && cp libz.a '\(prefix.path)/lib/'"
            return [
                DevBuildCommand(executable: "./configure", arguments: ["--prefix=\(prefix.path)"]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j, "libz.a"]),
                DevBuildCommand(executable: "/bin/sh", arguments: ["-c", copy])
            ]
        }
        if dependency.name == "libsodium" || dependency.name == "oniguruma" {
            return [
                DevBuildCommand(executable: "./configure",
                                arguments: ["--prefix=\(prefix.path)", "--disable-shared", "--enable-static"]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
            ]
        }
        if dependency.name == "curl" {
            // libcurl 静态构建，依赖前面已经编好的 OpenSSL 与 zlib，避免 PHP 留下 dylib 依赖。
            let deps = prefix.deletingLastPathComponent()
            return [
                DevBuildCommand(executable: "./configure", arguments: [
                    "--prefix=\(prefix.path)",
                    "--disable-shared",
                    "--enable-static",
                    "--with-openssl=\(deps.path)/openssl",
                    "--with-zlib=\(deps.path)/zlib",
                    "--without-libpsl", "--without-brotli", "--without-zstd",
                    "--without-nghttp2", "--without-libidn2", "--without-librtmp",
                    "--without-libssh2", "--without-gssapi",
                    "--disable-ldap", "--disable-ldaps", "--disable-manual", "--disable-docs"
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
            ]
        }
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
        func shellQuoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        if dependency.name == "cmake" {
            let deps = prefix.deletingLastPathComponent()
            let cmake = deps.appendingPathComponent("cmake-src/CMake.app/Contents/bin/cmake").path
            return [DevBuildCommand(executable: "/bin/sh", arguments: ["-c", "test -x \(shellQuoted(cmake))"])]
        }
        if dependency.name == "libjpeg-turbo" {
            let deps = prefix.deletingLastPathComponent()
            let cmake = deps.appendingPathComponent("cmake-src/CMake.app/Contents/bin/cmake").path
            return [
                DevBuildCommand(executable: cmake, arguments: [
                    "-S", ".", "-B", "build",
                    "-DCMAKE_INSTALL_PREFIX=\(prefix.path)",
                    "-DCMAKE_BUILD_TYPE=Release",
                    "-DENABLE_SHARED=OFF", "-DENABLE_STATIC=ON",
                    "-DWITH_TURBOJPEG=OFF", "-DWITH_JAVA=OFF"
                ]),
                DevBuildCommand(executable: cmake, arguments: ["--build", "build", "--parallel", j]),
                DevBuildCommand(executable: cmake, arguments: ["--install", "build"])
            ]
        }
        if dependency.name == "libpng" {
            let deps = prefix.deletingLastPathComponent()
            let zlib = deps.appendingPathComponent("zlib").path
            let env = ["CPPFLAGS": "-I\(zlib)/include", "LDFLAGS": "-L\(zlib)/lib"]
            return [
                DevBuildCommand(executable: "./configure",
                                arguments: ["--prefix=\(prefix.path)", "--disable-shared", "--enable-static"],
                                environment: env),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
            ]
        }
        if dependency.name == "freetype" {
            let deps = prefix.deletingLastPathComponent()
            let zlib = deps.appendingPathComponent("zlib").path
            let env = ["CPPFLAGS": "-I\(zlib)/include", "LDFLAGS": "-L\(zlib)/lib"]
            return [
                DevBuildCommand(executable: "./configure", arguments: [
                    "--prefix=\(prefix.path)", "--disable-shared", "--enable-static",
                    "--without-bzip2", "--without-png", "--without-harfbuzz", "--without-brotli"
                ], environment: env),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["-j", j]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: ["install"])
            ]
        }
        if dependency.name == "libzip" {
            let deps = prefix.deletingLastPathComponent()
            let cmake = deps.appendingPathComponent("cmake-src/CMake.app/Contents/bin/cmake").path
            let zlib = deps.appendingPathComponent("zlib").path
            return [
                DevBuildCommand(executable: cmake, arguments: [
                    "-S", ".", "-B", "build",
                    "-DCMAKE_INSTALL_PREFIX=\(prefix.path)",
                    "-DCMAKE_BUILD_TYPE=Release",
                    "-DBUILD_SHARED_LIBS=OFF",
                    "-DENABLE_COMMONCRYPTO_ENCRYPTION=ON",
                    "-DENABLE_GNUTLS=OFF", "-DENABLE_MBEDTLS=OFF", "-DENABLE_OPENSSL=OFF",
                    "-DENABLE_BZIP2=OFF", "-DENABLE_LZMA=OFF", "-DENABLE_ZSTD=OFF",
                    "-DBUILD_TOOLS=OFF", "-DBUILD_REGRESS=OFF", "-DBUILD_EXAMPLES=OFF",
                    "-DBUILD_DOC=OFF", "-DENABLE_DTRACE=OFF",
                    "-DZLIB_ROOT=\(zlib)",
                    "-DZLIB_LIBRARY=\(zlib)/lib/libz.a",
                    "-DZLIB_INCLUDE_DIR=\(zlib)/include"
                ]),
                DevBuildCommand(executable: cmake, arguments: ["--build", "build", "--parallel", j]),
                DevBuildCommand(executable: cmake, arguments: ["--install", "build"])
            ]
        }
        if dependency.name == "icu" {
            // ICU 的源码目录是 source/；configure 和 make 都要在它里面运行。
            return [
                DevBuildCommand(executable: "/bin/sh", arguments: [
                    "-c", "cd source && ./configure --prefix=\(shellQuoted(prefix.path)) --disable-shared --enable-static --disable-samples --disable-tests --disable-extras --disable-dyload"
                ]),
                DevBuildCommand(executable: "/bin/sh", arguments: [
                    "-c", "cd source && /usr/bin/make -j\(j)"
                ]),
                DevBuildCommand(executable: "/bin/sh", arguments: [
                    "-c", "cd source && /usr/bin/make install"
                ])
            ]
        }
        if dependency.name == "libpq" {
            // PostgreSQL 的完整构建需要 bison 3；只编 libpq 时绕开解析器生成，
            // 用仓库自带的 Perl 脚本生成客户端编译需要的几个头文件。
            let deps = prefix.deletingLastPathComponent()
            let openssl = deps.appendingPathComponent("openssl").path
            return [
                DevBuildCommand(executable: "./configure", arguments: [
                    "--prefix=\(prefix.path)",
                    "--without-readline", "--without-zlib", "--without-icu",
                    "--without-ldap", "--without-bonjour",
                    "--with-openssl",
                    "--with-includes=\(openssl)/include",
                    "--with-libraries=\(openssl)/lib"
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/backend/utils", "errcodes.h", "NO_GENERATED_HEADERS=1"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/backend/utils/errcodes.h", "src/include/utils/errcodes.h"
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/backend", "submake-catalog-headers", "submake-nodes-headers", "submake-utils-headers", "-j", j
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/backend/utils/activity", "wait_event_types.h"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/backend/utils/activity/wait_event_types.h", "src/include/utils/wait_event_types.h"
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/backend/storage/lmgr", "lwlocknames.h"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/backend/storage/lmgr/lwlocknames.h", "src/include/storage/lwlocknames.h"
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/common", "libpgcommon_shlib.a", "-j", j
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/port", "libpgport_shlib.a", "-j", j
                ]),
                DevBuildCommand(executable: "/usr/bin/make", arguments: [
                    "-C", "src/interfaces/libpq", "libpq.a", "NO_GENERATED_HEADERS=1", "-j", j
                ]),
                DevBuildCommand(executable: "/bin/mkdir", arguments: [
                    "-p", "\(prefix.path)/include/libpq", "\(prefix.path)/lib"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/interfaces/libpq/libpq-fe.h",
                    "src/interfaces/libpq/libpq-events.h",
                    "src/include/postgres_ext.h",
                    "src/include/pg_config_ext.h",
                    "\(prefix.path)/include/"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/include/libpq/libpq-fs.h", "\(prefix.path)/include/libpq/"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/interfaces/libpq/libpq.a", "\(prefix.path)/lib/libpq.a"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/common/libpgcommon_shlib.a", "\(prefix.path)/lib/libpgcommon.a"
                ]),
                DevBuildCommand(executable: "/bin/cp", arguments: [
                    "src/port/libpgport_shlib.a", "\(prefix.path)/lib/libpgport.a"
                ])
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
