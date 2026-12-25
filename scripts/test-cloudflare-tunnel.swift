//
//  test-cloudflare-tunnel.swift
//  Deep Sleep 回归测试
//
//  Cloudflare Tunnel 的纯逻辑：子域名/根域名校验、hostname 拼接、
//  ingress YAML 生成、隧道列表 JSON 解析。不联网、不调用 cloudflared。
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
struct CloudflareTunnelTests {
    static func main() {
        check("子域名规范化去空格转小写", CloudflareTunnelConfig.normalizeSubdomain("  Blog-1 ") == "blog-1")
        check("合法子域名", CloudflareTunnelConfig.isValidSubdomain("blog"))
        check("合法子域名含数字连字符", CloudflareTunnelConfig.isValidSubdomain("my-blog-2"))
        check("中文子域名不合法", !CloudflareTunnelConfig.isValidSubdomain("博客"))
        check("下划线不合法", !CloudflareTunnelConfig.isValidSubdomain("my_blog"))
        check("连字符开头不合法", !CloudflareTunnelConfig.isValidSubdomain("-blog"))
        check("连字符结尾不合法", !CloudflareTunnelConfig.isValidSubdomain("blog-"))
        check("空子域名不合法", !CloudflareTunnelConfig.isValidSubdomain(""))
        check("超长子域名不合法", !CloudflareTunnelConfig.isValidSubdomain(String(repeating: "a", count: 64)))

        check("根域名去掉协议与路径",
              CloudflareTunnelConfig.normalizeZone(" https://Example.COM/some/path ") == "example.com")
        check("根域名去掉末尾点", CloudflareTunnelConfig.normalizeZone("example.com.") == "example.com")
        check("合法根域名", CloudflareTunnelConfig.isValidZone("example.com"))
        check("多级根域名合法", CloudflareTunnelConfig.isValidZone("sub.example.co.uk"))
        check("没有点的根域名不合法", !CloudflareTunnelConfig.isValidZone("example"))
        check("带非法字符的根域名不合法", !CloudflareTunnelConfig.isValidZone("exa*mple.com"))
        check("以连字符开头的标签不合法", !CloudflareTunnelConfig.isValidZone("-example.com"))

        check("hostname 拼接", CloudflareTunnelConfig.hostname(subdomain: " Blog ", zone: "https://example.com/") == "blog.example.com")
        check("缺 zone 时 hostname 为空", CloudflareTunnelConfig.hostname(subdomain: "blog", zone: "") == "")
        check("本地域名补 http", CloudflareTunnelConfig.originService("blog.test") == "http://blog.test")
        check("本地地址带协议不变", CloudflareTunnelConfig.originService("https://127.0.0.1:8443") == "https://127.0.0.1:8443")
        check("带端口补 http", CloudflareTunnelConfig.originService("127.0.0.1:8080") == "http://127.0.0.1:8080")

        let route1 = CloudflareRoute(localDomain: "blog.test", subdomain: "blog")
        let route2 = CloudflareRoute(localDomain: "127.0.0.1:8080", subdomain: "api")
        let state = CloudflareTunnelState(tunnelName: "deepsleep",
                                          tunnelID: "6f4a3c2b-1111-2222-3333-444455556666",
                                          zone: "example.com",
                                          routes: [route1, route2])
        let yaml = CloudflareTunnelConfig.yaml(state: state,
                                               credentialsFile: "/Users/mofan/.cloudflared/6f4a3c2b.json")
        check("YAML 写 tunnel 标识", yaml.contains("tunnel: 6f4a3c2b-1111-2222-3333-444455556666"))
        check("YAML 引号包 credentials-file 路径",
              yaml.contains("credentials-file: \"/Users/mofan/.cloudflared/6f4a3c2b.json\""))
        check("YAML 含 ingress 段", yaml.contains("ingress:"))
        check("YAML 含第一条 hostname", yaml.contains("- hostname: \"blog.example.com\""))
        check("YAML 含第一条 service", yaml.contains("service: \"http://blog.test\""))
        check("YAML 含第二条 hostname", yaml.contains("- hostname: \"api.example.com\""))
        check("YAML 含第二条 service", yaml.contains("service: \"http://127.0.0.1:8080\""))
        check("YAML 以 404 兜底", yaml.hasSuffix("- service: http_status:404\n"))
        check("tunnel 标识在缺少 ID 时退回隧道名",
              CloudflareTunnelConfig.yaml(state: CloudflareTunnelState(tunnelName: "deepsleep", tunnelID: nil,
                                                                        zone: "example.com", routes: [route1]),
                                           credentialsFile: "/tmp/c.json").hasPrefix("tunnel: deepsleep\n"))
        check("路径与引号被转义",
              CloudflareTunnelConfig.yaml(state: state, credentialsFile: "/tmp/a\"b.json").contains("credentials-file: \"/tmp/a\\\"b.json\""))
        check("空映射时仍有 ingress 与 404 兜底",
              CloudflareTunnelConfig.yaml(state: CloudflareTunnelState(zone: "example.com", routes: []),
                                           credentialsFile: "/tmp/c.json").hasSuffix("ingress:\n  - service: http_status:404\n"))
        check("hostname 带 zone 拼接", route1.hostname(zone: "example.com") == "blog.example.com")

        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","name":"deepsleep","deleted_at":null},
         {"id":"22222222-2222-2222-2222-222222222222","name":"other"}]
        """.data(using: .utf8)!
        let tunnels = CloudflareTunnelConfig.parseTunnelList(json)
        check("解析隧道列表数量", tunnels?.count == 2)
        check("解析隧道 id", tunnels?.first?.id == "11111111-1111-1111-1111-111111111111")
        check("解析隧道 name", tunnels?.first?.name == "deepsleep")
        check("缺 id 的条目跳过",
              CloudflareTunnelConfig.parseTunnelList("[{\"name\":\"x\"}]".data(using: .utf8)!)?.isEmpty == true)
        check("非法 JSON 返回 nil",
              CloudflareTunnelConfig.parseTunnelList("not json".data(using: .utf8)!) == nil)
        check("对象不是数组返回 nil",
              CloudflareTunnelConfig.parseTunnelList("{\"id\":\"x\"}".data(using: .utf8)!) == nil)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
