//
//  test-devtools-catalog.swift
//  DeepSleep 回归测试
//
//  开发者工具：内置软件目录的完整性、默认端口、hosts / zsh 托管区块与 PEM 拆分。
//  不联网、不写用户文件。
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

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

private func catalogURL() -> URL {
    let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    return cwd.appendingPathComponent("DeepSleep/Resources/devtools-catalog.json")
}

@main
struct DevToolsCatalogTests {
    static func main() {
        let catalog = (try? DevToolsCatalog.load(from: catalogURL())) ?? DevToolsCatalog(entries: [])
        check("目录可以加载", !catalog.entries.isEmpty)
        checkEqual("目录包含全部工具", DevToolKind.allCases.count, catalog.entries.count)

        var missingKinds: [String] = []
        for kind in DevToolKind.allCases where catalog.entry(for: kind) == nil {
            missingKinds.append(kind.rawValue)
        }
        check("每种工具都在目录里", missingKinds.isEmpty, missingKinds.joined(separator: ","))

        var emptyRelease: [String] = []
        var badURL: [String] = []
        var noParts: [String] = []
        for entry in catalog.entries {
            if entry.releases.isEmpty { emptyRelease.append(entry.kind.rawValue) }
            for release in entry.releases {
                for option in release.options where option.method != .pythonVenv {
                    for part in option.parts {
                        if part.urls.isEmpty { noParts.append("\(entry.kind.rawValue)@\(release.version)") }
                        for candidate in part.urls where !candidate.url.hasPrefix("https://") {
                            badURL.append(candidate.url)
                        }
                    }
                }
            }
        }
        check("每个工具至少有一个版本", emptyRelease.isEmpty, emptyRelease.joined(separator: ","))
        check("每个下载项都有候选地址", noParts.isEmpty, noParts.prefix(3).joined(separator: ","))
        check("所有下载地址都是 https", badURL.isEmpty, badURL.prefix(2).joined(separator: ","))

        let totalVersions = catalog.entries.reduce(0) { $0 + $1.releases.count }
        check("版本总数不少于 200", totalVersions >= 200, "共 \(totalVersions) 个版本")
        let missingSource = catalog.entries.flatMap { entry in
            entry.releases
                .filter { !$0.options.contains { $0.method == .sourceBuild } }
                .map { "\(entry.kind.rawValue) \($0.version)" }
        }
        check("每一种、每一个版本都有源码编译选项", missingSource.isEmpty,
              missingSource.prefix(3).joined(separator: ","))

        if let nodeRelease = catalog.releases(for: .node).first {
            let methods = catalog.availableMethods(kind: .node, version: nodeRelease.version)
            check("Node 使用预编译安装", methods.contains(.prebuilt), "\(methods)")
            check("Node 同时提供源码编译", methods.contains(.sourceBuild), "\(methods)")
        } else {
            check("Node 有可用版本", false)
        }

        if let nginxRelease = catalog.releases(for: .nginx).first {
            let methods = catalog.availableMethods(kind: .nginx, version: nginxRelease.version)
            check("nginx 使用源码编译", methods == [.sourceBuild], "\(methods)")
        } else {
            check("nginx 有可用版本", false)
        }

        if let mlxRelease = catalog.releases(for: .mlx).first {
            let methods = catalog.availableMethods(kind: .mlx, version: mlxRelease.version)
            check("MLX 使用 Python 虚拟环境", methods.contains(.pythonVenv), "\(methods)")
            check("MLX 同时提供源码编译", methods.contains(.sourceBuild), "\(methods)")
        } else {
            check("MLX 有可用版本", false)
        }

        if let phpRelease = catalog.releases(for: .php).first,
           let option = catalog.option(kind: .php, version: phpRelease.version, method: .prebuilt) {
            let extra = option.extraParts
            check("PHP 附带 php-fpm", extra.contains { part in
                part.urls.contains { $0.url.contains("fpm") }
            })
            check("PHP 主包只有 cli", option.parts.allSatisfy { part in
                part.urls.allSatisfy { $0.url.contains("cli") }
            })
        } else {
            check("PHP 有可选版本", false)
        }

        // 默认端口：Web 服务器 80 / 443，dnsmasq 避开 53 与 mDNS
        for kind in [DevToolKind.nginx, .caddy, .apache] {
            let defaults = DevToolSpec.schema(for: kind).defaults()
            checkEqual("\(kind.displayName) 默认 HTTP 端口 80", 80, defaults["httpPort"]?.intValue)
            checkEqual("\(kind.displayName) 默认 HTTPS 端口 443", 443, defaults["httpsPort"]?.intValue)
        }
        checkEqual("dnsmasq 默认 DNS 端口 5354", 5354,
                   DevToolSpec.schema(for: .dnsmasq).defaults()["dnsPort"]?.intValue)

        // Hosts 托管区块
        let original = "127.0.0.1\tlocalhost\n255.255.255.255\tbroadcasthost\n"
        let withBlock = DevToolsHostsBlock.apply(to: original, domains: ["a.test", "b.deepsleep.host", "A.TEST"])
        check("hosts 保留原有内容", withBlock.contains("127.0.0.1\tlocalhost"))
        check("hosts 写入托管区块", withBlock.contains(DevToolsHostsBlock.startMarker))
        checkEqual("hosts 域名去重并小写", 1, withBlock.components(separatedBy: "127.0.0.1 a.test").count - 1)
        check("hosts 包含 127.0.0.1 映射", withBlock.contains("127.0.0.1 b.deepsleep.host"))

        let replaced = DevToolsHostsBlock.apply(to: withBlock, domains: ["c.test"])
        checkEqual("hosts 替换不累积", 1, replaced.components(separatedBy: DevToolsHostsBlock.startMarker).count - 1)
        check("hosts 旧域名被移除", !replaced.contains("a.test"))

        let domains = DevToolsHostsBlock.domains(in: replaced)
        checkEqual("hosts 读回域名", ["c.test"], domains)

        let removed = DevToolsHostsBlock.apply(to: replaced, domains: [])
        check("hosts 清空时删除区块", !removed.contains(DevToolsHostsBlock.startMarker))
        check("hosts 清空时保留原有内容", removed.contains("127.0.0.1\tlocalhost"))

        // zsh 托管区块
        let zsh = "export PATH=\"/usr/local/bin:$PATH\"\nalias ll='ls -l'\n"
        let zshWithBlock = DevToolsZshBlock.apply(to: zsh, binDirectory: "/Users/x/Library/DevTools/bin")
        check("zsh 保留原有内容", zshWithBlock.contains("alias ll='ls -l'"))
        check("zsh 写入托管区块", DevToolsZshBlock.containsBlock(zshWithBlock))
        check("zsh 导出 bin 目录", zshWithBlock.contains("export PATH=\"/Users/x/Library/DevTools/bin:$PATH\""))
        let zshReplaced = DevToolsZshBlock.apply(to: zshWithBlock, binDirectory: "/tmp/bin")
        checkEqual("zsh 替换不累积", 1, zshReplaced.components(separatedBy: DevToolsZshBlock.startMarker).count - 1)
        check("zsh 旧路径被替换", !zshReplaced.contains("/Users/x/Library/DevTools/bin"))
        let zshRemoved = DevToolsZshBlock.apply(to: zshReplaced, binDirectory: nil)
        check("zsh 关闭时删除区块", !DevToolsZshBlock.containsBlock(zshRemoved))
        check("zsh 删除区块后保留 alias", zshRemoved.contains("alias ll='ls -l'"))

        // PEM 拆分
        let pem = """
        -----BEGIN CERTIFICATE-----
        MIIBabc
        -----END CERTIFICATE-----
        -----BEGIN PRIVATE KEY-----
        MIIEvQ
        -----END PRIVATE KEY-----
        """
        let parts = DevToolsPEM.split(pem)
        check("PEM 拆出证书", parts.certificate?.contains("BEGIN CERTIFICATE") == true
              && parts.certificate?.contains("PRIVATE KEY") == false)
        check("PEM 拆出私钥", parts.privateKey?.contains("BEGIN PRIVATE KEY") == true
              && parts.privateKey?.contains("CERTIFICATE") == false)
        check("PEM 证书内容完整", parts.certificate?.contains("MIIBabc") == true)
        check("PEM 私钥内容完整", parts.privateKey?.contains("MIIEvQ") == true)

        // 软件包分类与展示顺序
        checkEqual("分类筛选顺序为用户指定的六类加本地模型",
                   [.web, .network, .runtime, .mail, .dns, .database, .cli, .llm], DevToolCategory.displayOrder)
        checkEqual("PHP 归到编程语言", .runtime, DevToolKind.php.category)
        checkEqual("Node.js 归到编程语言", .runtime, DevToolKind.node.category)
        checkEqual("Go 归到编程语言", .runtime, DevToolKind.go.category)
        checkEqual(".NET 归到编程语言", .runtime, DevToolKind.dotnet.category)
        checkEqual("Python 归到编程语言", .runtime, DevToolKind.python.category)
        checkEqual("Nginx 归到 Web 服务器", .web, DevToolKind.nginx.category)
        checkEqual("Caddy 归到 Web 服务器", .web, DevToolKind.caddy.category)
        checkEqual("Apache 归到 Web 服务器", .web, DevToolKind.apache.category)
        checkEqual("Cloudflare Tunnel 归到内网穿透", .network, DevToolKind.cloudflared.category)
        checkEqual("frp 归到内网穿透", .network, DevToolKind.frp.category)
        checkEqual("Mailpit 归到邮件", .mail, DevToolKind.mailpit.category)
        checkEqual("dnsmasq 归到 DNS", .dns, DevToolKind.dnsmasq.category)
        for kind in [DevToolKind.postgres, .mysql, .redis] {
            checkEqual("\(kind.displayName) 归到数据库", .database, kind.category)
        }
        for kind in [DevToolKind.llamaCpp, .mlx] {
            checkEqual("\(kind.displayName) 归到本地模型", .llm, kind.category)
        }
        let listedKinds = DevToolCategory.displayOrder.flatMap { category in
            DevToolKind.allCases.filter { $0.category == category }
        }
        checkEqual("每个软件包恰好出现在一个分类", DevToolKind.allCases.count, listedKinds.count)
        check("每个分类至少有一个软件包", DevToolCategory.displayOrder.allSatisfy { category in
            DevToolKind.allCases.contains { $0.category == category }
        })
        check("分类标题都不为空", DevToolCategory.displayOrder.allSatisfy { !$0.title.isEmpty && !$0.symbol.isEmpty })

        // 旧用户目录（只有前 17 种工具）与内置目录合并：新工具不能消失，用户刷新过的
        // 版本要继续生效，用户那份没有版本的种类回退到内置版本。
        let staleEntries = Array(catalog.entries.prefix(17))
        let merged = DevToolsCatalog.mergedEntries(user: staleEntries, bundled: catalog.entries)
        checkEqual("合并旧目录后仍包含全部工具", catalog.entries.count, merged.count)
        check("合并旧目录后新工具在列", merged.contains { $0.kind == .ripgrep && !$0.releases.isEmpty }
              && merged.contains { $0.kind == .acmeSh || $0.kind == .ripgrep })
        let emptyUser = staleEntries.map { entry -> DevToolCatalogEntry in
            if entry.kind == .node {
                return DevToolCatalogEntry(kind: .node, releases: [])
            }
            return entry
        }
        let mergedEmpty = DevToolsCatalog.mergedEntries(user: emptyUser, bundled: catalog.entries)
        check("用户目录里没有版本时回退内置版本",
              mergedEmpty.first { $0.kind == .node }?.releases.isEmpty == false)
        check("合并保留用户刷新过的版本",
              DevToolsCatalog.mergedEntries(user: catalog.entries, bundled: catalog.entries)
                .first { $0.kind == .node }?.releases.first?.version == catalog.entry(for: .node)?.releases.first?.version)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
