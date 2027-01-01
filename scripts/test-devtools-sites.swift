//
//  test-devtools-sites.swift
//  DeepSleep 回归测试
//
//  开发者工具：站点配置生成（Nginx / Caddy / Apache）、站点类型、端口映射、
//  CORS、重写规则、手动配置模式，以及旧存档字段兼容。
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

@main
struct DevToolsSitesTests {
    static func main() {
        let serverID = UUID()
        let phpID = UUID()
        let siteID = UUID()
        var site = DevSite(id: siteID, name: "Demo", domain: "a.test", documentRoot: "/tmp/site-a",
                           serverInstallationID: serverID, phpInstallationID: phpID,
                           protocolMode: .both, siteType: .staticSite)
        site.rewriteRules = [DevRewriteRule(pattern: "^/old/(.*)$", replacement: "/new/$1", action: .rewrite)]
        site.cors = DevCORSConfig(mode: .list, origins: ["https://app.example.com", "example.org"])

        var context = DevSpecContext(sites: [site], sitesRoot: URL(fileURLWithPath: "/tmp/sites"))
        context.siteCertificates[siteID] = DevSiteCertificateFiles(certificatePath: "/tmp/c.crt", privateKeyPath: "/tmp/c.key")
        context.phpEndpointBySite[siteID] = "127.0.0.1:9000"
        context.phpFPMEndpoint = "127.0.0.1:9000"
        context.portMap = [80: 8080, 443: 8443]

        // 端口映射
        checkEqual("portMap 映射 80→8080", 8080, context.listenPort(80))
        checkEqual("portMap 未映射端口保持原样", 8081, context.listenPort(8081))

        // 内部转发端口分配：8080 被占用时不能连带让 80 端口启动失败
        checkEqual("80 默认内部端口 8080", 8080,
                   DevToolsPortPlanner.internalPort(external: 80, used: [], externals: [80], occupied: []) ?? -1)
        checkEqual("8080 被占用时 80 顺延到 8081", 8081,
                   DevToolsPortPlanner.internalPort(external: 80, used: [], externals: [80], occupied: [8080]) ?? -1)
        checkEqual("8080 与 8081 都被占用时顺延到 8082", 8082,
                   DevToolsPortPlanner.internalPort(external: 80, used: [], externals: [80], occupied: [8080, 8081]) ?? -1)
        checkEqual("顺延时跳过其它外部端口 8081", 8082,
                   DevToolsPortPlanner.internalPort(external: 80, used: [], externals: [80, 8081], occupied: [8080]) ?? -1)
        checkEqual("顺延时跳过已用内部端口", 8082,
                   DevToolsPortPlanner.internalPort(external: 80, used: [8081], externals: [80], occupied: [8080]) ?? -1)
        checkEqual("443 默认内部端口 8443", 8443,
                   DevToolsPortPlanner.internalPort(external: 443, used: [], externals: [443], occupied: []) ?? -1)
        check("低端口偏移超出 65535 返回 nil", DevToolsPortPlanner.internalPort(external: 65000, used: [], externals: [], occupied: []) == nil)

        // 诊断重算配置时必须沿用运行中服务已分配的端口，而不是因为自己的 worker
        // 正监听着 8080 就顺延到 8083（那会误报配置漂移和“端口没有在监听”）。
        checkEqual("已有生效规则 80→8080 时沿用 8080，即使 8080 正被自己占用", 8080,
                   DevToolsPortPlanner.reusableInternalPort(active: 8080, used: [], externals: [80]) ?? -1)
        check("已有规则与其它内部端口冲突时不沿用", DevToolsPortPlanner.reusableInternalPort(active: 8080, used: [8080], externals: [80]) == nil)
        check("已有规则非法时不沿用", DevToolsPortPlanner.reusableInternalPort(active: 0, used: [], externals: [80]) == nil)
        check("已有规则与外部端口冲突时不沿用", DevToolsPortPlanner.reusableInternalPort(active: 80, used: [], externals: [80]) == nil)

        // Nginx 静态站点（HTTP + HTTPS）
        let nginx = (try? DevToolsLaunchPlans.renderSiteFile(for: site, serverKind: .nginx,
                                                              defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                              context: context)) ?? ""
        check("nginx 生成 HTTP 与 HTTPS 两段 server", nginx.components(separatedBy: "server {").count - 1 == 2)
        check("nginx HTTP 端口走映射 8080", nginx.contains("listen 127.0.0.1:8080;"))
        check("nginx HTTPS 端口走映射 8443 并启用 ssl", nginx.contains("listen 127.0.0.1:8443 ssl;"))
        check("nginx 写入 server_name", nginx.contains("server_name a.test;"))
        check("nginx 写入证书路径", nginx.contains("ssl_certificate /tmp/c.crt;") && nginx.contains("ssl_certificate_key /tmp/c.key;"))
        check("nginx 写入 root", nginx.contains("root /tmp/site-a;"))
        check("nginx 写入重写规则", nginx.contains("rewrite ^/old/(.*)$ /new/$1 last;"))
        check("nginx 写入 CORS 白名单 map 变量", nginx.contains("add_header Access-Control-Allow-Origin \"$deepsleep_cors_"))
        check("nginx CORS 附上 Vary Origin", nginx.contains("add_header Vary Origin always;"))
        check("nginx CORS map 名取站点 id 前八位", nginx.contains("$deepsleep_cors_" + siteID.uuidString.prefix(8).lowercased()))
        check("nginx CORS 处理 OPTIONS 预检", nginx.contains("if ($request_method = OPTIONS)"))

        // nginx 直接监听：portMap 为恒等映射时站点直接绑定 80/443
        var directContext = context
        directContext.portMap = [80: 80, 443: 443]
        directContext.directListen = true
        let directNginx = (try? DevToolsLaunchPlans.renderSiteFile(for: site, serverKind: .nginx,
                                                                   defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                   context: directContext)) ?? ""
        check("nginx 直接监听 HTTP 端口 80", directNginx.contains("listen 127.0.0.1:80;"))
        check("nginx 直接监听 HTTPS 端口 443", directNginx.contains("listen 127.0.0.1:443 ssl;"))
        check("nginx 直接监听不再出现转发后的 8080/8443", !directNginx.contains("listen 127.0.0.1:8080;") && !directNginx.contains("listen 127.0.0.1:8443"))

        // Nginx PHP 站点
        var phpSite = DevSite(name: "PHP", domain: "php.test", documentRoot: "/tmp/site-php",
                              serverInstallationID: serverID, phpInstallationID: phpID,
                              protocolMode: .http, siteType: .php)
        var phpContext = context
        phpContext.siteCertificates = [:]
        phpContext.phpEndpointBySite = [phpSite.id: "127.0.0.1:9010"]
        let phpNginx = (try? DevToolsLaunchPlans.renderSiteFile(for: phpSite, serverKind: .nginx,
                                                                 defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                 context: phpContext)) ?? ""
        check("nginx PHP 站点走站点自己的 FPM 端点", phpNginx.contains("fastcgi_pass 127.0.0.1:9010;"))
        check("nginx PHP 站点含 SCRIPT_FILENAME", phpNginx.contains("fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;"))

        // Nginx 反向代理
        var proxySite = DevSite(name: "Proxy", domain: "proxy.test", serverInstallationID: serverID,
                                protocolMode: .http, siteType: .reverseProxy, upstreamURL: "http://127.0.0.1:3000")
        let proxyNginx = (try? DevToolsLaunchPlans.renderSiteFile(for: proxySite, serverKind: .nginx,
                                                                   defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                   context: phpContext)) ?? ""
        check("nginx 反代写入 proxy_pass", proxyNginx.contains("proxy_pass http://127.0.0.1:3000;"))
        check("nginx 反代带上 WebSocket 升级头", proxyNginx.contains("proxy_set_header Upgrade $http_upgrade;"))

        // Nginx 重定向
        var redirectSite = DevSite(name: "Redirect", domain: "go.test", serverInstallationID: serverID,
                                   protocolMode: .http, siteType: .redirect,
                                   redirectTarget: "https://example.com/new", redirectStatus: 302)
        let redirectNginx = (try? DevToolsLaunchPlans.renderSiteFile(for: redirectSite, serverKind: .nginx,
                                                                      defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                      context: phpContext)) ?? ""
        check("nginx 重定向写入 return 302", redirectNginx.contains("return 302 https://example.com/new;"))

        // 站点自定义端口
        var customPortSite = site
        customPortSite.httpPort = 8081
        customPortSite.httpsPort = 8444
        customPortSite.protocolMode = .http
        customPortSite.cors = DevCORSConfig()
        customPortSite.rewriteRules = []
        var customContext = context
        customContext.portMap = [80: 8080, 443: 8443, 8081: 8081, 8444: 8444]
        let customNginx = (try? DevToolsLaunchPlans.renderSiteFile(for: customPortSite, serverKind: .nginx,
                                                                    defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                    context: customContext)) ?? ""
        check("nginx 使用站点自定义端口 8081", customNginx.contains("listen 127.0.0.1:8081;"))
        check("nginx 仅 HTTP 时不输出 HTTPS 段", !customNginx.contains("ssl"))

        // Caddy 站点
        var caddySite = site
        caddySite.rewriteRules = [DevRewriteRule(pattern: "^/old/(.*)$", replacement: "/new/$1", action: .rewrite),
                                  DevRewriteRule(pattern: "^/go/(.*)$", replacement: "https://x.test/$1", action: .redirect301)]
        caddySite.cors = DevCORSConfig(mode: .any)
        let caddy = (try? DevToolsLaunchPlans.renderSiteFile(for: caddySite, serverKind: .caddy,
                                                              defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                              context: context)) ?? ""
        check("caddy 同时生成 HTTP 与 HTTPS 两个站点块", caddy.contains("http://a.test:8080 {") && caddy.contains("https://a.test:8443 {"))
        check("caddy 写入 tls 证书", caddy.contains("\ttls /tmp/c.crt /tmp/c.key"))
        check("caddy 内部重写转换成 {re.*} 占位符", caddy.contains("rewrite @deepsleep_rule_1 /new/{re.deepsleep_rule_1.1}"))
        check("caddy 外部跳转生成 redir 301", caddy.contains("redir @deepsleep_rule_2 https://x.test/{re.deepsleep_rule_2.1} 301"))
        check("caddy 写入 root 与 file_server", caddy.contains("\troot * /tmp/site-a") && caddy.contains("\tfile_server"))
        check("caddy 允许所有来源", caddy.contains("\theader Access-Control-Allow-Origin *"))
        check("caddy 处理 OPTIONS 预检", caddy.contains("\t@deepsleep_options method OPTIONS") && caddy.contains("respond @deepsleep_options \"\" 204"))

        var caddyProxy = proxySite
        caddyProxy.cors = DevCORSConfig()
        let caddyProxyFile = (try? DevToolsLaunchPlans.renderSiteFile(for: caddyProxy, serverKind: .caddy,
                                                                       defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                       context: phpContext)) ?? ""
        check("caddy 反代生成 reverse_proxy", caddyProxyFile.contains("\treverse_proxy http://127.0.0.1:3000"))

        var caddyRedirect = redirectSite
        caddyRedirect.cors = DevCORSConfig()
        let caddyRedirectFile = (try? DevToolsLaunchPlans.renderSiteFile(for: caddyRedirect, serverKind: .caddy,
                                                                          defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                          context: phpContext)) ?? ""
        check("caddy 重定向生成 redir 302", caddyRedirectFile.contains("\tredir https://example.com/new 302"))

        // Apache 站点
        let apache = (try? DevToolsLaunchPlans.renderSiteFile(for: site, serverKind: .apache,
                                                               defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                               context: context)) ?? ""
        check("apache 生成两个 VirtualHost", apache.components(separatedBy: "<VirtualHost ").count - 1 == 2)
        check("apache HTTP 端口走映射", apache.contains("<VirtualHost 127.0.0.1:8080>"))
        check("apache HTTPS 端口走映射并开启 SSL", apache.contains("<VirtualHost 127.0.0.1:8443>") && apache.contains("SSLEngine on"))
        check("apache 写入证书与私钥", apache.contains("SSLCertificateFile \"/tmp/c.crt\"") && apache.contains("SSLCertificateKeyFile \"/tmp/c.key\""))
        check("apache 写入 RewriteRule", apache.contains("RewriteRule \"^/old/(.*)$\" \"/new/$1\" [L]"))
        check("apache CORS 使用 SetEnvIf", apache.contains("SetEnvIf Origin") && apache.contains("Header always set Access-Control-Allow-Origin"))

        var apachePHP = phpSite
        apachePHP.cors = DevCORSConfig()
        let apachePHPFile = (try? DevToolsLaunchPlans.renderSiteFile(for: apachePHP, serverKind: .apache,
                                                                      defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                      context: phpContext)) ?? ""
        check("apache PHP 站点用 FilesMatch 限制 .php", apachePHPFile.contains("<FilesMatch \"\\.php$\">"))
        check("apache PHP 站点走站点自己的 FPM 端点", apachePHPFile.contains("SetHandler \"proxy:fcgi://127.0.0.1:9010\""))

        var apacheProxy = proxySite
        apacheProxy.cors = DevCORSConfig()
        let apacheProxyFile = (try? DevToolsLaunchPlans.renderSiteFile(for: apacheProxy, serverKind: .apache,
                                                                        defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                        context: phpContext)) ?? ""
        check("apache 反代写入 ProxyPass", apacheProxyFile.contains("ProxyPass / http://127.0.0.1:3000"))

        var apacheRedirect = redirectSite
        apacheRedirect.cors = DevCORSConfig()
        let apacheRedirectFile = (try? DevToolsLaunchPlans.renderSiteFile(for: apacheRedirect, serverKind: .apache,
                                                                          defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                          context: phpContext)) ?? ""
        check("apache 重定向写入 Redirect 302", apacheRedirectFile.contains("Redirect 302 / https://example.com/new"))

        // 手动配置模式
        var manual = site
        manual.manualConfig = true
        manual.rawConfig = "server {\n    listen 9999;\n}\n"
        let manualNginx = (try? DevToolsLaunchPlans.renderSiteFile(for: manual, serverKind: .nginx,
                                                                   defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                   context: context)) ?? ""
        checkEqual("手动配置直接返回原始内容", "server {\n    listen 9999;\n}\n", manualNginx)

        var emptyManual = manual
        emptyManual.rawConfig = "   \n"
        check("手动配置为空时抛错", (try? DevToolsLaunchPlans.renderSiteFile(for: emptyManual, serverKind: .nginx,
                                                                           defaultHTTPPort: 80, defaultHTTPSPort: 443,
                                                                           context: context)) == nil)

        // 旧存档兼容：只有 httpsEnabled
        let legacy = """
        {"id":"\(UUID().uuidString)","name":"Old","domain":"old.test","documentRoot":"/tmp/old","serverInstallationID":"\(serverID.uuidString)","httpsEnabled":true}
        """
        let decoded = try? JSONDecoder().decode(DevSite.self, from: Data(legacy.utf8))
        check("旧站点 JSON 可以解码", decoded != nil)
        checkEqual("旧 httpsEnabled=true 映射为仅 HTTPS", DevSiteProtocol.https, decoded?.protocolMode)
        checkEqual("旧站点默认静态网站", DevSiteType.staticSite, decoded?.siteType)
        checkEqual("旧站点默认不启用 CORS", DevCORSMode.off, decoded?.cors.mode)
        checkEqual("旧站点默认不使用手动配置", false, decoded?.manualConfig)

        let legacySettings = try? JSONDecoder().decode(DevToolsSettings.self, from: Data("{\"downloadPolicy\":\"automatic\"}".utf8))
        checkEqual("旧设置缺少 adminerPort 时用默认 8090", 8090, legacySettings?.adminerPort)
        checkEqual("旧设置默认确认退出", true, legacySettings?.confirmQuitWithServices)

        // 内置重写规则文件
        let ruleFiles = DevRewriteRuleFiles.builtIn
        check("内置至少 10 个重写规则文件", ruleFiles.count >= 10)
        checkEqual("规则文件标题不重复", ruleFiles.count, Set(ruleFiles.map(\.title)).count)
        checkEqual("规则文件 id 不重复", ruleFiles.count, Set(ruleFiles.map(\.id)).count)
        check("规则文件包含 default-php、wordpress、discuz", ["default-php", "wordpress", "discuz"].allSatisfy { id in ruleFiles.contains { $0.id == id } })
        let allTemplates = ruleFiles.flatMap { $0.rules }
        check("规则文件至少包含一条规则", allTemplates.count >= ruleFiles.count / 2)
        check("规则文件正则全部有效", allTemplates.allSatisfy { (try? NSRegularExpression(pattern: $0.pattern)) != nil })
        check("规则文件替换内容非空", allTemplates.allSatisfy { !$0.replacement.trimmingCharacters(in: .whitespaces).isEmpty })
        if let discuz = ruleFiles.first(where: { $0.id == "discuz" }) {
            check("Discuz 规则文件包含多条伪静态规则", discuz.rules.count >= 5)
            let rulesA = discuz.makeRules()
            let rulesB = discuz.makeRules()
            checkEqual("规则文件生成规则数量一致", rulesA.count, discuz.rules.count)
            check("每次应用规则文件生成的规则 id 独立", zip(rulesA, rulesB).allSatisfy { $0.id != $1.id })
        }

        // rewriteRuleFileID 持久化
        let siteWithRuleFile = DevSite(name: "WP", domain: "wp.test", documentRoot: "/tmp/wp",
                                       serverInstallationID: serverID, rewriteRuleFileID: "wordpress")
        let ruleFileData = try? JSONEncoder().encode(siteWithRuleFile)
        let ruleFileDecoded = ruleFileData.flatMap { try? JSONDecoder().decode(DevSite.self, from: $0) }
        checkEqual("站点重写规则文件 id 可以保存与读取", "wordpress", ruleFileDecoded?.rewriteRuleFileID)

        // certificateCAID 持久化
        let presetCA = UUID()
        let siteWithCA = DevSite(name: "CA", domain: "ca.test", documentRoot: "/tmp/ca",
                                 serverInstallationID: serverID, protocolMode: .https,
                                 certificateCAID: presetCA)
        let siteWithCAData = try? JSONEncoder().encode(siteWithCA)
        let siteWithCADecoded = siteWithCAData.flatMap { try? JSONDecoder().decode(DevSite.self, from: $0) }
        checkEqual("站点自动签发 CA id 可以保存与读取", presetCA, siteWithCADecoded?.certificateCAID)

        // CORS 正则
        checkEqual("CORS 空来源永不匹配", "^$", DevToolsLaunchPlans.corsOriginPattern([]))
        checkEqual("CORS 裸域名允许 http/https", "^(?:https?://example\\.org|https://a\\.example\\.com)$",
                   DevToolsLaunchPlans.corsOriginPattern(["example.org", "https://a.example.com"]))

        // nginx 主配置与 include 路径带空格时也要加引号（真实 macOS 路径含 Application Support）
        let fm = FileManager.default
        let spaceRoot = fm.temporaryDirectory.appendingPathComponent("DeepSleep DevTools \(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: spaceRoot) }
        let spacePaths = DevToolsPaths(root: spaceRoot)
        let spaceInstall = spacePaths.packageDirectory(kind: .nginx, version: "1.30.9")
        try? fm.createDirectory(at: spaceInstall.appendingPathComponent("sbin"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: spaceInstall.appendingPathComponent("conf"), withIntermediateDirectories: true)
        let fakeBinary = spaceInstall.appendingPathComponent("sbin/nginx")
        fm.createFile(atPath: fakeBinary.path, contents: Data())
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeBinary.path)
        fm.createFile(atPath: spaceInstall.appendingPathComponent("conf/mime.types").path, contents: Data())
        fm.createFile(atPath: spaceInstall.appendingPathComponent("conf/fastcgi_params").path, contents: Data())
        let spacePHPID = UUID()
        let spaceSiteID = UUID()
        let spaceSite = DevSite(id: spaceSiteID, name: "Space", domain: "space.test",
                                documentRoot: "/tmp/space-site",
                                serverInstallationID: UUID(), phpInstallationID: spacePHPID,
                                protocolMode: .http, siteType: .php)
        var spaceContext = DevSpecContext(sites: [spaceSite], sitesRoot: spacePaths.sitesDirectory,
                                          portMap: [80: 80], directListen: true)
        spaceContext.phpEndpointBySite[spaceSiteID] = "127.0.0.1:9000"
        let spaceNginx = DevInstallation(kind: .nginx, version: "1.30.9", method: .prebuilt,
                                         relativePath: "packages/nginx/1.30.9",
                                         config: ["httpPort": .int(80), "httpsPort": .int(443),
                                                  "listenMode": .string("direct"), "serverName": .string("localhost")])
        var directSite = spaceSite
        directSite.serverInstallationID = spaceNginx.id
        spaceContext.sites = [directSite]
        let spacePlan = (try? DevToolsLaunchPlans.plan(for: spaceNginx, paths: spacePaths, context: spaceContext))
        let spaceMain = spacePlan?.configFiles.first(where: { $0.relativePath == "nginx.conf" })?.content ?? ""
        let spaceSiteContent = spacePlan?.configFiles.first(where: { $0.relativePath.hasPrefix("sites/") })?.content ?? ""
        check("nginx 主配置路径含空格时加引号", spaceMain.contains("pid \"") && spaceMain.contains("error_log \"") && spaceMain.contains("access_log \"") && spaceMain.contains("include \""))
        check("nginx 主配置直接监听带 user 指令", spaceMain.contains("user \(NSUserName()) staff;"))
        check("nginx 直接监听站点绑定 80", spaceSiteContent.contains("listen 127.0.0.1:80;"))
        check("nginx PHP 站点的 fastcgi_params include 加引号", spaceSiteContent.contains("include \"\(spaceInstall.appendingPathComponent("conf/fastcgi_params").path)\";"))

        // Redis：目录和 pidfile 带空格时必须加双引号，否则 Redis 解析成多个参数
        // （FATAL CONFIG FILE ERROR: wrong number of arguments）。
        let redisVersion = "8.12.2"
        let redisInstallDir = spacePaths.packageDirectory(kind: .redis, version: redisVersion)
        let redisBinary = redisInstallDir.appendingPathComponent("bin/redis-server")
        try? fm.createDirectory(at: redisBinary.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: redisBinary.path, contents: Data())
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: redisBinary.path)
        let spaceRedis = DevInstallation(kind: .redis, version: redisVersion, method: .prebuilt,
                                         relativePath: "packages/redis/\(redisVersion)")
        let redisPlan = try? DevToolsLaunchPlans.plan(for: spaceRedis, paths: spacePaths,
                                                      context: DevSpecContext(sitesRoot: spacePaths.sitesDirectory))
        let redisConf = redisPlan?.configFiles.first(where: { $0.relativePath == "redis.conf" })?.content ?? ""
        let redisData = spacePaths.dataDirectory(kind: .redis, version: redisVersion)
        let redisRuntime = spacePaths.runtimeDirectory(kind: .redis, version: redisVersion)
        check("Redis 配置存在", !redisConf.isEmpty)
        check("Redis dir 带空格时加双引号",
              redisConf.contains("dir \"\(redisData.path)\"") && redisData.path.contains(" "),
              redisConf)
        check("Redis pidfile 带空格时加双引号",
              redisConf.contains("pidfile \"\(redisRuntime.appendingPathComponent("redis.pid").path)\""),
              redisConf)
        check("Redis 启动参数仍传配置文件路径",
              redisPlan?.arguments.first?.hasSuffix("redis.conf") == true)

        // PostgreSQL：数据目录权限必须是 0700（应用创建默认 0755，启动会 FATAL invalid permissions）。
        let pgVersion = "19.0"
        let pgData = spacePaths.dataDirectory(kind: .postgres, version: pgVersion)
        try? fm.createDirectory(at: pgData, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pgData.path)
        try? DevToolsDataDirectoryPolicy.enforce(for: .postgres, dataDirectory: pgData)
        let pgMode = ((try? fm.attributesOfItem(atPath: pgData.path)[.posixPermissions] as? Int) ?? 0) & 0o777
        checkEqual("PostgreSQL 数据目录收紧为 0700", 0o700, pgMode)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pgData.path)
        try? DevToolsDataDirectoryPolicy.enforce(for: .mysql, dataDirectory: pgData)
        let mysqlMode = ((try? fm.attributesOfItem(atPath: pgData.path)[.posixPermissions] as? Int) ?? 0) & 0o777
        checkEqual("其它数据库的数据目录权限不受影响", 0o755, mysqlMode)
        check("空 PostgreSQL 数据目录需要重新 initdb",
              DevToolsDataDirectoryPolicy.needsPostgresInitialization(dataDirectory: pgData))
        try? "19".write(to: pgData.appendingPathComponent("PG_VERSION"), atomically: true, encoding: .utf8)
        check("已有 PG_VERSION 的 PostgreSQL 数据目录不重置",
              !DevToolsDataDirectoryPolicy.needsPostgresInitialization(dataDirectory: pgData))

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
