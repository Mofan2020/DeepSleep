//
//  test-devtools-source-php.swift
//  DeepSleep 回归测试
//
//  PHP 源码编译计划：扩展选择映射到 configure 参数、依赖顺序、构建命令。
//  纯计划检查，不编译也不联网。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
    }
}

@main
struct DevToolsSourcePHPTests {
    static func main() throws {
        let root = URL(fileURLWithPath: "/tmp/deepsleep-php-plan-test", isDirectory: true)
        let deps = root.appendingPathComponent("deps", isDirectory: true)
        let install = root.appendingPathComponent("install", isDirectory: true)
        let source = root.appendingPathComponent("src", isDirectory: true)

        check("扩展清单覆盖 25 项",
              DevPHPExtension.allCases.count == 25
                && DevPHPExtension.allCases.contains(.sodium)
                && DevPHPExtension.allCases.contains(.pdoMysql)
                && DevPHPExtension.allCases.contains(.pdoPgsql)
                && DevPHPExtension.allCases.contains(.pgsql)
                && DevPHPExtension.allCases.contains(.gd)
                && DevPHPExtension.allCases.contains(.zip)
                && DevPHPExtension.allCases.contains(.intl)
                && DevPHPExtension.allCases.contains(.soap)
                && DevPHPExtension.allCases.contains(.calendar)
                && DevPHPExtension.allCases.contains(.shmop)
                && DevPHPExtension.allCases.contains(.sysvmsg)
                && DevPHPExtension.allCases.contains(.sysvsem)
                && DevPHPExtension.allCases.contains(.sysvshm)
                && DevPHPExtension(rawValue: "pdo_sqlite") == .pdoSqlite)
        check("默认勾选全部扩展",
              DevPHPExtension.defaultSelection.count == DevPHPExtension.allCases.count)
        check("扩展说明非空",
              DevPHPExtension.allCases.allSatisfy { !$0.detail.isEmpty })

        // 默认全选：依赖顺序必须是顶层依赖先编，libjpeg-turbo/libzip 依赖 cmake，
        // libpng/freetype/libzip/curl 依赖 zlib，libpq/curl 依赖 openssl。
        let full = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                  installDir: install, sourceDir: source)
        let depNames = full.dependencies.map(\.name)
        check("默认依赖顺序正确",
              depNames == ["zlib", "cmake", "openssl", "libsodium", "oniguruma", "curl",
                           "libpq", "libpng", "libjpeg-turbo", "freetype", "libzip", "icu"],
              "\(depNames)")
        check("依赖都带 SHA-256",
              full.dependencies.allSatisfy { dep in
                  guard let sha = dep.sha256 else { return false }
                  return sha.count == 64
              })
        let cfg = full.commands.first
        let args = cfg?.arguments ?? []
        check("configure 启用 CLI 与 FPM",
              args.contains("--enable-fpm") && !args.contains("--disable-cgi") == false
                && args.contains("--with-config-file-path=\(install.path)/etc"))
        check("configure 指向各依赖前缀",
              args.contains("--with-sodium=\(deps.path)/libsodium")
                && args.contains("--with-openssl=\(deps.path)/openssl")
                && args.contains("--with-curl=\(deps.path)/curl")
                && args.contains("--enable-mbstring")
                && args.contains("--with-zlib=\(deps.path)/zlib"))
        check("configure 启用 MySQL 与常用扩展",
              args.contains("--enable-mysqlnd")
                && args.contains("--with-pdo-mysql=mysqlnd")
                && args.contains("--with-mysqli=mysqlnd")
                && args.contains("--enable-bcmath")
                && args.contains("--enable-exif")
                && args.contains("--enable-ftp")
                && args.contains("--enable-pcntl")
                && args.contains("--enable-sockets"))
        check("configure 启用 PostgreSQL、GD、ZIP、intl",
              args.contains("--with-pdo-pgsql")
                && args.contains("--enable-gd")
                && args.contains("--with-jpeg")
                && args.contains("--with-freetype")
                && args.contains("--with-zip")
                && args.contains("--enable-intl"))
        check("configure 不关闭默认扩展",
              !args.contains("--without-sqlite3")
                && !args.contains("--without-pdo-sqlite")
                && !args.contains("--disable-fileinfo"))
        let env = cfg?.environment ?? [:]
        check("依赖库环境变量齐备",
              (env["OPENSSL_CFLAGS"] ?? "").contains("\(deps.path)/openssl/include")
                && (env["OPENSSL_LIBS"] ?? "").contains("-lssl")
                && (env["LIBSODIUM_LIBS"] ?? "").contains("-lsodium")
                && (env["ONIG_LIBS"] ?? "").contains("-lonig")
                && (env["CURL_LIBS"] ?? "").contains("-lcurl"))
        check("新扩展依赖库环境变量齐备",
              (env["PNG_LIBS"] ?? "").contains("-lpng16")
                && (env["JPEG_LIBS"] ?? "").contains("-ljpeg")
                && (env["FREETYPE2_LIBS"] ?? "").contains("-lfreetype")
                && (env["LIBZIP_LIBS"] ?? "").contains("-lzip")
                && (env["ICU_LIBS"] ?? "").contains("-licui18n")
                && (env["ICU_LIBS"] ?? "").contains("-licuio")
                && (env["PGSQL_LIBS"] ?? "").contains("-lpq")
                && (env["PGSQL_LIBS"] ?? "").contains("-lpgcommon")
                && (env["PGSQL_LIBS"] ?? "").contains("-lssl")
                && env["PKG_CONFIG"] == "/usr/bin/true")
        check("系统库环境变量齐备",
              (env["LIBXML_CFLAGS"] ?? "").contains("libxml2")
                && (env["SQLITE_LIBS"] ?? "").contains("-lsqlite3")
                && (env["ZLIB_CFLAGS"] ?? "").contains("\(deps.path)/zlib/include"))
        check("安装命令写 php.ini 并复制 php-fpm",
              full.installCommands.count == 2
                && (full.installCommands.last?.arguments ?? []).joined().contains("php.ini")
                && (full.installCommands.last?.arguments ?? []).joined().contains("php-fpm"))

        // 只选 sqlite3：不拉第三方依赖，其余默认扩展明确关闭。
        let minimal = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                     installDir: install, sourceDir: source,
                                                     phpExtensions: [.sqlite3])
        check("最小选择不引入第三方依赖", minimal.dependencies.map(\.name) == ["zlib"])
        let minArgs = minimal.commands.first?.arguments ?? []
        check("未选扩展被关闭",
              minArgs.contains("--without-pdo-sqlite")
                && minArgs.contains("--disable-fileinfo")
                && !minArgs.contains("--enable-mbstring")
                && !minArgs.contains("--with-sodium=\(deps.path)/libsodium"))
        check("未选扩展的环境仍可 configure", minimal.commands.first?.environment["LIBXML_CFLAGS"] != nil)

        // 只选 curl：自动带上 openssl 与 zlib，且 openssl 排在 curl 前。
        let curlOnly = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                      installDir: install, sourceDir: source,
                                                      phpExtensions: [.curl])
        check("curl 自动带 OpenSSL 且顺序正确",
              curlOnly.dependencies.map(\.name) == ["zlib", "openssl", "curl"])
        check("curl configure 参数存在",
              (curlOnly.commands.first?.arguments ?? []).contains("--with-curl=\(deps.path)/curl"))

        // 依赖构建命令。
        let zlibDep = DevSourceDependency(name: "zlib", fileName: "zlib-1.3.1.tar.gz",
                                          archive: .tarGz, urls: [], sha256: nil)
        let zlibCmds = DevToolsSourceBuilder.dependencyCommands(for: zlibDep,
                                                                 prefix: deps.appendingPathComponent("zlib"))
        check("zlib 只构建静态库",
              zlibCmds.contains { $0.arguments.contains("libz.a") }
                && !zlibCmds.contains { $0.arguments.contains("install") })
        let curlDep = DevSourceDependency(name: "curl", fileName: "curl-8.17.0.tar.gz",
                                          archive: .tarGz, urls: [], sha256: nil)
        let curlCmds = DevToolsSourceBuilder.dependencyCommands(for: curlDep,
                                                                 prefix: deps.appendingPathComponent("curl"))
        check("curl 静态构建引用 OpenSSL 与 zlib",
              (curlCmds.first?.arguments ?? []).contains("--disable-shared")
                && (curlCmds.first?.arguments ?? []).contains("--with-openssl=\(deps.path)/openssl")
                && (curlCmds.first?.arguments ?? []).contains("--with-zlib=\(deps.path)/zlib"))
        let sodiumDep = DevSourceDependency(name: "libsodium", fileName: "libsodium-1.0.23.tar.gz",
                                            archive: .tarGz, urls: [], sha256: nil)
        let sodiumCmds = DevToolsSourceBuilder.dependencyCommands(for: sodiumDep,
                                                                   prefix: deps.appendingPathComponent("libsodium"))
        check("libsodium 使用静态配置",
              (sodiumCmds.first?.arguments ?? []).contains("--disable-shared"))

        // 新增依赖的构建命令。
        let cmakeDep = DevSourceDependency(name: "cmake", fileName: "cmake-4.1.2-macos-universal.tar.gz",
                                           archive: .tarGz, urls: [], sha256: nil)
        let cmakeCmds = DevToolsSourceBuilder.dependencyCommands(for: cmakeDep,
                                                                  prefix: deps.appendingPathComponent("cmake"))
        check("cmake 依赖校验可执行文件",
              cmakeCmds.count == 1 && cmakeCmds[0].arguments.joined().contains("cmake-src/CMake.app/Contents/bin/cmake"))
        let jpegDep = DevSourceDependency(name: "libjpeg-turbo", fileName: "libjpeg-turbo-3.0.4.tar.gz",
                                          archive: .tarGz, urls: [], sha256: nil)
        let jpegCmds = DevToolsSourceBuilder.dependencyCommands(for: jpegDep,
                                                                 prefix: deps.appendingPathComponent("libjpeg-turbo"))
        check("libjpeg-turbo 用 CMake 静态构建",
              (jpegCmds.first?.executable ?? "").contains("cmake-src/CMake.app/Contents/bin/cmake")
                && (jpegCmds.first?.arguments ?? []).contains("-DENABLE_SHARED=OFF"))
        let zipDep = DevSourceDependency(name: "libzip", fileName: "libzip-1.11.4.tar.xz",
                                         archive: .tarXz, urls: [], sha256: nil)
        let zipCmds = DevToolsSourceBuilder.dependencyCommands(for: zipDep,
                                                               prefix: deps.appendingPathComponent("libzip"))
        check("libzip 用 CMake 静态构建并启用 CommonCrypto",
              (zipCmds.first?.arguments ?? []).contains("-DENABLE_COMMONCRYPTO_ENCRYPTION=ON")
                && (zipCmds.first?.arguments ?? []).contains("-DZLIB_LIBRARY=\(deps.path)/zlib/lib/libz.a"))
        let pqDep = DevSourceDependency(name: "libpq", fileName: "postgresql-17.6.tar.bz2",
                                        archive: .tarBz2, urls: [], sha256: nil)
        let pqCmds = DevToolsSourceBuilder.dependencyCommands(for: pqDep,
                                                              prefix: deps.appendingPathComponent("libpq"))
        check("libpq 只生成客户端头文件并用 OpenSSL 构建",
              (pqCmds.first?.arguments ?? []).contains("--with-openssl")
                && pqCmds.contains { $0.arguments.contains("NO_GENERATED_HEADERS=1") }
                && pqCmds.contains { $0.arguments.contains("libpgcommon_shlib.a") }
                && pqCmds.contains { $0.arguments.contains("src/backend/utils/errcodes.h") })
        let icuDep = DevSourceDependency(name: "icu", fileName: "icu4c-78.1-sources.tgz",
                                         archive: .tarGz, urls: [], sha256: nil)
        let icuCmds = DevToolsSourceBuilder.dependencyCommands(for: icuDep,
                                                               prefix: deps.appendingPathComponent("icu"))
        check("ICU 在 source 子目录里构建",
              icuCmds.count == 3 && icuCmds.allSatisfy { $0.arguments.joined().contains("cd source") })

        // 新增扩展的依赖组合。
        let pgOnly = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                    installDir: install, sourceDir: source,
                                                    phpExtensions: [.pdoPgsql])
        check("pdo_pgsql 自动带 OpenSSL 与 libpq",
              pgOnly.dependencies.map(\.name) == ["zlib", "openssl", "libpq"])
        let gdOnly = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                    installDir: install, sourceDir: source,
                                                    phpExtensions: [.gd])
        check("gd 自动带 CMake、libpng、libjpeg-turbo、freetype",
              gdOnly.dependencies.map(\.name) == ["zlib", "cmake", "libpng", "libjpeg-turbo", "freetype"])
        let zipOnly = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                     installDir: install, sourceDir: source,
                                                     phpExtensions: [.zip])
        check("zip 自动带 CMake 与 libzip",
              zipOnly.dependencies.map(\.name) == ["zlib", "cmake", "libzip"])
        let intlOnly = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                      installDir: install, sourceDir: source,
                                                      phpExtensions: [.intl])
        check("intl 自动带 ICU",
              intlOnly.dependencies.map(\.name) == ["zlib", "icu"])

        // 依赖说明随选择变化。
        let mbReq = DevToolsSourceBuilder.sourceRequirements(for: .php, phpExtensions: [.mbstring])
            .map(\.name)
        check("mbstring 依赖说明列出 oniguruma",
              mbReq.contains("oniguruma") && !mbReq.contains("libsodium"))
        let fullReq = DevToolsSourceBuilder.sourceRequirements(for: .php).map(\.name)
        check("默认源码编译依赖说明完整",
              fullReq.contains("libsodium") && fullReq.contains("openssl")
                && fullReq.contains("oniguruma") && fullReq.contains("curl")
                && fullReq.contains("cmake") && fullReq.contains("libpq")
                && fullReq.contains("libpng") && fullReq.contains("libjpeg-turbo")
                && fullReq.contains("freetype") && fullReq.contains("libzip")
                && fullReq.contains("icu"))

        // 自定义编译参数：PHP 裸扩展名转 --enable-，其余原样；所有软件包都有源码计划。
        check("自定义参数解析（PHP 扩展名展开）",
              DevToolsSourceBuilder.parseArguments("soap calendar --with-foo=/path", expandExtensionNames: true)
                == ["--enable-soap", "--enable-calendar", "--with-foo=/path"])
        check("自定义参数解析（其它工具原样）",
              DevToolsSourceBuilder.parseArguments("--with-x=1 \"a b\"", expandExtensionNames: false)
                == ["--with-x=1", "a b"])
        let customPlan = try DevToolsSourceBuilder.plan(kind: .php, depsPrefix: deps,
                                                        installDir: install, sourceDir: source,
                                                        phpExtensions: [], customArguments: ["--enable-soap"])
        let configureLine = customPlan.commands.first?.arguments.joined(separator: " ") ?? ""
        check("PHP 自定义参数进入 configure", configureLine.contains("--enable-soap"))
        var planFailures: [String] = []
        for kind in DevToolKind.allCases {
            do {
                let p = try DevToolsSourceBuilder.plan(kind: kind, depsPrefix: deps,
                                                       installDir: install, sourceDir: source)
                if p.commands.isEmpty && p.installCommands.isEmpty {
                    planFailures.append("\(kind.rawValue): 空计划")
                }
            } catch {
                planFailures.append("\(kind.rawValue): \(error)")
            }
        }
        check("所有软件包都能生成源码编译计划", planFailures.isEmpty,
              planFailures.prefix(3).joined(separator: "，"))

        print("—— 通过 \(passed)，失败 \(failed) ——")
        if failed > 0 { exit(1) }
    }
}
