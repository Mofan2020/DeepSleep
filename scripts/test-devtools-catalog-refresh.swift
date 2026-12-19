//
//  test-devtools-catalog-refresh.swift
//  DeepSleep 回归测试
//
//  版本目录刷新：上游 JSON / GitHub Releases / 列表页解析、模板版本号替换、
//  校验值与大小填充、旧版本保留与去重、单工具失败不影响其它工具。
//  全部走注入的假 HTTP 层，不连公网。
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

private final class StubFetcher: DevCatalogHTTPFetching, @unchecked Sendable {
    var getRoutes: [String: DevCatalogHTTPResponse] = [:]
    var headRoutes: [String: DevCatalogHTTPResponse] = [:]
    var requested: [String] = []
    private let lock = NSLock()

    func fetch(_ url: URL, method: String, headers: [String: String]) async throws -> DevCatalogHTTPResponse {
        let key = url.absoluteString
        lock.lock()
        requested.append("\(method) \(key)")
        lock.unlock()
        if method == "HEAD" {
            return headRoutes[key] ?? DevCatalogHTTPResponse(statusCode: 404)
        }
        guard let response = getRoutes[key] else {
            throw URLError(.unsupportedURL)
        }
        return response
    }

    func json(_ url: String, _ object: Any) {
        let data = try! JSONSerialization.data(withJSONObject: object, options: [])
        getRoutes[url] = DevCatalogHTTPResponse(statusCode: 200, data: data)
    }

    func text(_ url: String, _ string: String, status: Int = 200) {
        getRoutes[url] = DevCatalogHTTPResponse(statusCode: status, data: Data(string.utf8))
    }

    func head(_ url: String, status: Int = 200, length: Int64? = nil) {
        headRoutes[url] = DevCatalogHTTPResponse(statusCode: status, contentLength: length)
    }
}

@main
struct CatalogRefreshTests {
    static func main() async {
        let catalogPath = URL(fileURLWithPath: "DeepSleep/Resources/devtools-catalog.json")
        guard let data = try? Data(contentsOf: catalogPath),
              let base = try? JSONDecoder().decode(DevToolsCatalogFile.self, from: data) else {
            print("无法读取内置目录：\(catalogPath.path)")
            exit(1)
        }
        check("内置目录包含全部工具", base.entries.count == DevToolKind.allCases.count)

        // MARK: Node.js
        do {
            let stub = StubFetcher()
            stub.json("https://nodejs.org/dist/index.json", [
                ["version": "v30.3.0", "lts": false, "files": ["osx-arm64-tar", "osx-x64-tar"]],
                ["version": "v29.0.0-rc.1", "lts": false, "files": ["osx-arm64-tar"]],
                ["version": "v28.2.0", "lts": "Krypton", "files": ["osx-arm64-tar", "osx-x64-tar"]],
                ["version": "v26.4.0", "lts": "Iron", "files": ["osx-arm64-tar", "osx-x64-tar"]],
                ["version": "v24.9.0", "lts": "Jod", "files": ["osx-arm64-tar"]],
                ["version": "v31.0.0", "lts": false, "files": ["linux-x64-tar"]]
            ])
            for (version, armHash, x64Hash) in [
                ("30.3.0", "a", "b"), ("28.2.0", "c", "d"), ("26.4.0", "e", "f"), ("24.9.0", "g", "h")
            ] {
                let armFile = "node-v\(version)-darwin-arm64.tar.gz"
                let x64File = "node-v\(version)-darwin-x64.tar.gz"
                let lines = "\(String(repeating: armHash, count: 64))  \(armFile)\n\(String(repeating: x64Hash, count: 64))  \(x64File)\n"
                stub.text("https://nodejs.org/dist/v\(version)/SHASUMS256.txt", lines)
                stub.head("https://nodejs.org/dist/v\(version)/\(armFile)", length: 12345)
                stub.head("https://nodejs.org/dist/v\(version)/\(x64File)", length: 12345)
            }
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.node])
            check("node 刷新成功", result.failedKinds.isEmpty, "\(result.failedKinds)")
            checkEqual("node 选中最新版与两条 LTS 线", ["30.3.0", "28.2.0", "26.4.0"],
                       Array(result.catalogFile.entries.first { $0.kind == .node }?.releases.prefix(3).map { $0.version } ?? []))
            let releases = result.catalogFile.entries.first { $0.kind == .node }?.releases ?? []
            check("node 不选预发布版", !releases.contains { $0.version.contains("rc") || $0.version == "31.0.0" })
            if let latest = releases.first, let arm = latest.options.first(where: { $0.arch == .arm64 }), let x64 = latest.options.first(where: { $0.arch == .x86_64 }) {
                checkEqual("node arm64 文件名", "node-v30.3.0-darwin-arm64.tar.gz", arm.fileName)
                checkEqual("node arm64 校验值来自 SHASUMS256", String(repeating: "a", count: 64), arm.sha256 ?? "")
                checkEqual("node arm64 大小来自 HEAD", 12345, arm.sizeBytes)
                check("node 官方地址更新", arm.urls.contains { $0.channel == .official && $0.url.hasSuffix("v30.3.0/node-v30.3.0-darwin-arm64.tar.gz") })
                check("node 国内镜像地址跟随版本", arm.urls.filter { $0.channel == .chinaMirror }.allSatisfy { $0.url.contains("30.3.0") && !$0.url.contains("26.15.1") })
                checkEqual("node x64 文件名", "node-v30.3.0-darwin-x64.tar.gz", x64.fileName)
            } else {
                check("node 最新版同时给出两种架构", false)
            }
            check("node 旧版本仍保留在目录里", releases.contains { $0.version == "26.15.1" })
            check("node 新增版本被记入 addedReleases", result.addedReleases.contains("Node.js 30.3.0"))
            check("node 刷新后仍包含原名次版本之外的历史版本", releases.count >= 4)
        }

        // MARK: Caddy（GitHub Releases 模式）
        do {
            let stub = StubFetcher()
            let templateEntry = base.entries.first { $0.kind == .caddy }!
            let template = templateEntry.releases.first!
            let armTemplate = template.options.first { $0.arch == .arm64 }!
            let x64Template = template.options.first { $0.arch == .x86_64 }!
            let oldVersion = template.version
            let newVersion = "2.12.0"
            let armName = armTemplate.fileName.replacingOccurrences(of: oldVersion, with: newVersion)
            let x64Name = x64Template.fileName.replacingOccurrences(of: oldVersion, with: newVersion)
            let assets: [[String: Any]] = [
                ["name": armName, "size": 111,
                 "digest": "sha256:" + String(repeating: "1", count: 64),
                 "browser_download_url": "https://github.com/caddyserver/caddy/releases/download/v2.12.0/\(armName)"],
                ["name": x64Name, "size": 222,
                 "digest": "sha256:" + String(repeating: "2", count: 64),
                 "browser_download_url": "https://github.com/caddyserver/caddy/releases/download/v2.12.0/\(x64Name)"]
            ]
            stub.json("https://api.github.com/repos/caddyserver/caddy/releases?per_page=15", [
                ["tag_name": "v2.12.1-beta.1", "prerelease": true, "draft": false, "assets": assets],
                ["tag_name": "v2.12.0", "prerelease": false, "draft": false, "assets": assets],
                ["tag_name": "v2.11.9", "prerelease": false, "draft": true, "assets": []]
            ])
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.caddy])
            let releases = result.catalogFile.entries.first { $0.kind == .caddy }?.releases ?? []
            checkEqual("caddy 取到最新正式版", "2.12.0", releases.first?.version ?? "")
            check("caddy 跳过预发布", !releases.contains { $0.version.contains("beta") })
            let arm = releases.first?.options.first { $0.arch == .arm64 }
            checkEqual("caddy arm64 文件名", armName, arm?.fileName ?? "")
            checkEqual("caddy arm64 大小来自资产", 111, arm?.sizeBytes)
            checkEqual("caddy arm64 校验值来自资产 digest", String(repeating: "1", count: 64), arm?.sha256 ?? "")
            check("caddy 官方地址指向新资产", arm?.urls.contains { $0.channel == .official && $0.url.contains("v2.12.0") } == true)
            check("caddy 代理地址指向新资产", arm?.urls.filter { $0.channel == .githubProxy }.allSatisfy { $0.url.contains("v2.12.0") && !$0.url.contains("v2.11.9") } == true)
            check("caddy 旧版本保留", releases.contains { $0.version == "2.11.9" })
        }

        // MARK: Apache（列表页 + .sha256 + HEAD）
        do {
            let stub = StubFetcher()
            stub.text("https://dlcdn.apache.org/httpd/",
                      "<a href=\"httpd-2.4.74.tar.bz2\">httpd-2.4.74.tar.bz2</a> <a href=\"httpd-2.4.73.tar.bz2\">x</a> <a href=\"httpd-2.4.71.tar.bz2\">y</a> <a href=\"httpd-2.4.75-alpha.tar.bz2\">z</a>")
            for version in ["2.4.74", "2.4.73", "2.4.71"] {
                let url = "https://dlcdn.apache.org/httpd/httpd-\(version).tar.bz2"
                stub.head(url, length: 9000)
                stub.text("\(url).sha256", "\(String(repeating: "9", count: 64)) *httpd-\(version).tar.bz2\n")
            }
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.apache])
            let releases = result.catalogFile.entries.first { $0.kind == .apache }?.releases ?? []
            checkEqual("apache 取最新三个版本", ["2.4.74", "2.4.73", "2.4.71"], Array(releases.prefix(3).map { $0.version }))
            let first = releases.first?.options.first
            checkEqual("apache 文件名替换", "httpd-2.4.74.tar.bz2", first?.fileName ?? "")
            checkEqual("apache 校验值来自 .sha256", String(repeating: "9", count: 64), first?.sha256 ?? "")
            checkEqual("apache 大小来自 HEAD", 9000, first?.sizeBytes)
            check("apache 清华镜像带新版本号", first?.urls.contains { $0.channel == .chinaMirror && $0.url.contains("2.4.74") } == true)
        }

        // MARK: PostgreSQL（EDB 页面 + 逐个探测 build 序号）
        do {
            let stub = StubFetcher()
            stub.text("https://www.enterprisedb.com/downloads/postgres-postgresql-downloads",
                      "postgresql-20.0-5-windows-x64.exe postgresql-18.7-4-windows-x64.exe")
            stub.head("https://get.enterprisedb.com/postgresql/postgresql-20.0-2-osx-binaries.zip", length: 4242)
            stub.head("https://get.enterprisedb.com/postgresql/postgresql-18.7-3-osx-binaries.zip", length: 4343)
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.postgres])
            let releases = result.catalogFile.entries.first { $0.kind == .postgres }?.releases ?? []
            checkEqual("postgres 两个新版本都识别", ["20.0", "18.7"], Array(releases.prefix(2).map { $0.version }))
            checkEqual("postgres 使用探测到的 build 序号", "postgresql-20.0-2-osx-binaries.zip", releases.first?.options.first?.fileName ?? "")
            checkEqual("postgres 大小来自 HEAD", 4242, releases.first?.options.first?.sizeBytes)
            check("postgres 从最大 build 序号往下探测", stub.requested.contains { $0 == "HEAD https://get.enterprisedb.com/postgresql/postgresql-20.0-8-osx-binaries.zip" } && !stub.requested.contains { $0 == "HEAD https://get.enterprisedb.com/postgresql/postgresql-20.0-1-osx-binaries.zip" })
        }

        // MARK: Python（同一版本多天构建取最新日期 + 镜像日期与文件名同步）
        do {
            let stub = StubFetcher()
            let templateEntry = base.entries.first { $0.kind == .python }!
            let template = templateEntry.releases.first!
            let armTemplate = template.options.first { $0.arch == .arm64 }!
            func asset(_ version: String, date: String, arch: String, urlArch: String, digestChar: String) -> [String: Any] {
                let name = "cpython-\(version)+\(date)-\(arch)-apple-darwin-install_only.tar.gz"
                return ["name": name, "size": 777,
                        "digest": "sha256:" + String(repeating: digestChar, count: 64),
                        "browser_download_url": "https://github.com/astral-sh/python-build-standalone/releases/download/\(date)/\(name.replacingOccurrences(of: "+", with: "%2B"))"]
            }
            stub.json("https://api.github.com/repos/astral-sh/python-build-standalone/releases?per_page=5", [
                ["tag_name": "20261215", "assets": [asset("3.15.3", date: "20261215", arch: "aarch64", urlArch: "aarch64", digestChar: "a"),
                                                    asset("3.15.3", date: "20261215", arch: "x86_64", urlArch: "x86_64", digestChar: "b")]],
                ["tag_name": "20261208", "assets": [asset("3.15.3", date: "20261208", arch: "aarch64", urlArch: "aarch64", digestChar: "c"),
                                                    asset("3.15.3", date: "20261208", arch: "x86_64", urlArch: "x86_64", digestChar: "d")]]
            ])
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.python])
            let release = result.catalogFile.entries.first { $0.kind == .python }?.releases.first
            let arm = release?.options.first { $0.arch == .arm64 }
            check("python 同一版本取日期最大的构建", arm?.fileName.contains("20261215") == true, arm?.fileName ?? "")
            check("python 取最新日期的校验值", arm?.sha256 == String(repeating: "a", count: 64))
            check("python 高校镜像日期跟随最新构建", arm?.urls.filter { $0.channel == .chinaMirror }.allSatisfy { $0.url.contains("20261215") && !$0.url.contains("20261208") } == true)
            check("python 官方与代理地址指向最新日期", arm?.urls.filter { $0.channel != .chinaMirror }.allSatisfy { $0.url.contains("20261215") } == true)
            _ = armTemplate
        }

        // MARK: Mailpit（GitHub tag 带 v，版本号不应带 v）
        do {
            let stub = StubFetcher()
            let template = base.entries.first { $0.kind == .mailpit }!.releases.first!
            let assets: [[String: Any]] = [
                ["name": "mailpit-darwin-arm64.tar.gz", "size": 10, "digest": "sha256:" + String(repeating: "5", count: 64),
                 "browser_download_url": "https://github.com/axllent/mailpit/releases/download/v1.36.0/mailpit-darwin-arm64.tar.gz"]
            ]
            stub.json("https://api.github.com/repos/axllent/mailpit/releases?per_page=15", [
                ["tag_name": "v1.36.0", "prerelease": false, "draft": false, "assets": assets]
            ])
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.mailpit])
            let release = result.catalogFile.entries.first { $0.kind == .mailpit }?.releases.first
            checkEqual("mailpit 版本号去掉 v 前缀", "1.36.0", release?.version ?? "")
            check("mailpit 代理地址没有 vv 拼写", release?.options.first?.urls.filter { $0.channel == .githubProxy }.allSatisfy { $0.url.contains("/download/v1.36.0/") && !$0.url.contains("vv1.36.0") } == true)
            _ = template
        }

        // MARK: llama.cpp（上游把每个构建都标成 prerelease，仍需接受）
        do {
            let stub = StubFetcher()
            stub.json("https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=15", [
                ["tag_name": "b13468", "prerelease": true, "draft": false,
                 "assets": [["name": "llama-b13468-bin-macos-arm64.tar.gz", "size": 20,
                             "digest": "sha256:" + String(repeating: "6", count: 64),
                             "browser_download_url": "https://github.com/ggml-org/llama.cpp/releases/download/b13468/llama-b13468-bin-macos-arm64.tar.gz"]]]
            ])
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.llamaCpp])
            let release = result.catalogFile.entries.first { $0.kind == .llamaCpp }?.releases.first
            checkEqual("llama.cpp 接受 prerelease 标记的构建", "b13468", release?.version ?? "")
        }

        // MARK: 失败隔离与合并去重
        do {
            let stub = StubFetcher()
            stub.text("https://go.dev/dl/?mode=json&include=all", "not json", status: 500)
            let updater = DevToolsCatalogUpdater(fetcher: stub, maxReleasesPerKind: 4)
            let result = await updater.refresh(current: base, kinds: [.go])
            check("上游失败记入 failedKinds", result.failedKinds[.go] != nil)
            check("上游失败时该工具目录不变", result.updatedKinds.isEmpty && result.catalogFile.entries.first { $0.kind == .go }?.releases == base.entries.first { $0.kind == .go }?.releases)
            check("失败工具不产生 addedReleases", result.addedReleases.isEmpty)
        }
        do {
            let stub = StubFetcher()
            stub.text("https://pypi.org/pypi/mlx/json", "{\"info\":{\"version\":\"0.34.0\"}}")
            let updater = DevToolsCatalogUpdater(fetcher: stub, maxReleasesPerKind: 4)
            let result = await updater.refresh(current: base, kinds: [.mlx])
            check("mlx 从 PyPI 取到新版本", result.catalogFile.entries.first { $0.kind == .mlx }?.releases.first?.version == "0.34.0")
            checkEqual("mlx 合并后条目不超过上限", 2, result.catalogFile.entries.first { $0.kind == .mlx }?.releases.count ?? -1)
            check("mlx 旧版本仍然保留", result.catalogFile.entries.first { $0.kind == .mlx }?.releases.contains { $0.version == base.entries.first { $0.kind == .mlx }!.releases[0].version } == true)
        }
        do {
            let stub = StubFetcher()
            stub.text("https://pypi.org/pypi/mlx/json", "{\"info\":{\"version\":\"0.33.0\"}}")
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.mlx])
            check("版本没变化时不重复添加", result.addedReleases.isEmpty)
            let count = result.catalogFile.entries.first { $0.kind == .mlx }?.releases.count ?? 0
            checkEqual("版本没变化时条目数不变", base.entries.first { $0.kind == .mlx }?.releases.count, count)
        }

        // MARK: 未知或异常响应
        do {
            let stub = StubFetcher()
            stub.text("https://nginx.org/download/", "<html>empty</html>")
            let updater = DevToolsCatalogUpdater(fetcher: stub)
            let result = await updater.refresh(current: base, kinds: [.nginx])
            check("列表页没有版本时记为失败", result.failedKinds[.nginx] != nil)
            check("列表页没有版本时目录不变", result.catalogFile.entries.first { $0.kind == .nginx }?.releases == base.entries.first { $0.kind == .nginx }?.releases)
        }

        print("\n结果：通过 \(passed) 项，失败 \(failed) 项")
        exit(failed == 0 ? 0 : 1)
    }
}
