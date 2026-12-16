//
//  test-mini-uptime-expiry.swift
//  DeepSleep
//
//  Mini Uptime 域名 / 证书有效期：纯规则与 RDAP 解析自测。
//  不联网 —— 真实 RDAP 与 TLS 握手只在应用与手工验证脚本里跑。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation

@main
struct MiniUptimeExpiryTests {

    static func main() {
        var failures = 0
        var passes = 0

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                passes += 1
                print("  [通过] \(name)")
            } else {
                failures += 1
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
            }
        }

        func checkEqual<T: Equatable>(_ name: String, _ lhs: T, _ rhs: T) {
            if lhs == rhs {
                passes += 1
                print("  [通过] \(name)")
            } else {
                failures += 1
                print("  [失败] \(name)：期望 \(rhs)，实际 \(lhs)")
            }
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // MARK: 目标判定

        print("\n== 目标判定 ==")

        let httpsConfig = MiniUptimeMonitorConfig(
            name: "官网", kind: .http, target: "https://example.com/health")
        checkEqual("HTTPS 域名识别",
                   MiniUptimeExpiryProbe.domainName(for: httpsConfig), "example.com")
        checkEqual("HTTPS 证书目标",
                   MiniUptimeExpiryProbe.tlsTarget(for: httpsConfig)?.host, "example.com")
        checkEqual("HTTPS 证书默认端口",
                   MiniUptimeExpiryProbe.tlsTarget(for: httpsConfig)?.port, 443)

        let httpConfig = MiniUptimeMonitorConfig(
            name: "明文", kind: .http, target: "http://example.com")
        checkEqual("HTTP 也查域名有效期",
                   MiniUptimeExpiryProbe.domainName(for: httpConfig), "example.com")
        check("HTTP 不查证书有效期",
              MiniUptimeExpiryProbe.tlsTarget(for: httpConfig) == nil)

        let httpsPortConfig = MiniUptimeMonitorConfig(
            name: "自定义端口", kind: .http, target: "https://example.com:8443/api")
        checkEqual("HTTPS 自定义端口",
                   MiniUptimeExpiryProbe.tlsTarget(for: httpsPortConfig)?.port, 8443)

        let ipv4Config = MiniUptimeMonitorConfig(
            name: "IP", kind: .ping, target: "127.0.0.1")
        checkEqual("IPv4 字面量不是域名",
                   MiniUptimeExpiryProbe.domainName(for: ipv4Config), nil)
        check("IPv4 没有有效期查询",
              !MiniUptimeExpiryProbe.needsLookup(ipv4Config))

        let ipv6Config = MiniUptimeMonitorConfig(
            name: "v6", kind: .ping, target: "::1")
        checkEqual("IPv6 字面量不是域名",
                   MiniUptimeExpiryProbe.domainName(for: ipv6Config), nil)

        checkEqual("localhost 不是域名",
                   MiniUptimeExpiryProbe.domainName(fromHost: "localhost"), nil)
        checkEqual("多级域名保留",
                   MiniUptimeExpiryProbe.domainName(fromHost: "Sub.Example.co.uk"),
                   "sub.example.co.uk")
        checkEqual("非法的数字点串也不是域名",
                   MiniUptimeExpiryProbe.domainName(fromHost: "999.1.1.1"), nil)

        let tcpConfig = MiniUptimeMonitorConfig(
            name: "库", kind: .tcp, target: "db.example.com", port: 5432)
        checkEqual("TCP 域名查域名有效期",
                   MiniUptimeExpiryProbe.domainName(for: tcpConfig), "db.example.com")
        check("TCP 不查证书",
              MiniUptimeExpiryProbe.tlsTarget(for: tcpConfig) == nil)

        let httpsIP = MiniUptimeMonitorConfig(
            name: "IP HTTPS", kind: .http, target: "https://192.168.1.32")
        check("IP 的 HTTPS 仍可查证书",
              MiniUptimeExpiryProbe.tlsTarget(for: httpsIP)?.host == "192.168.1.32")
        checkEqual("IP 的 HTTPS 不查域名",
                   MiniUptimeExpiryProbe.domainName(for: httpsIP), nil)

        // MARK: 有效期状态

        print("\n== 有效期状态 ==")

        checkEqual("没有日期是未知",
                   MiniUptimeExpiryRules.state(expiresAt: nil, now: now), .unknown)
        checkEqual("100 天后到期是有效",
                   MiniUptimeExpiryRules.state(
                    expiresAt: now.addingTimeInterval(100 * 86400), now: now), .valid)
        checkEqual("10 天后到期是即将到期",
                   MiniUptimeExpiryRules.state(
                    expiresAt: now.addingTimeInterval(10 * 86400), now: now), .expiringSoon)
        checkEqual("刚好 30 天算即将到期",
                   MiniUptimeExpiryRules.state(
                    expiresAt: now.addingTimeInterval(30 * 86400), now: now), .expiringSoon)
        checkEqual("已经过期",
                   MiniUptimeExpiryRules.state(
                    expiresAt: now.addingTimeInterval(-60), now: now), .expired)
        checkEqual("刚好到期算已过期",
                   MiniUptimeExpiryRules.state(expiresAt: now, now: now), .expired)
        checkEqual("剩余天数向下取整",
                   MiniUptimeExpiryRules.daysRemaining(
                    expiresAt: now.addingTimeInterval(12 * 86400 + 3600), now: now), 12)

        // MARK: 刷新节奏

        print("\n== 刷新节奏 ==")

        check("没查过需要刷新",
              MiniUptimeExpiryRules.needsRefresh(checkedAt: nil, now: now))
        check("1 小时前查过不刷新",
              !MiniUptimeExpiryRules.needsRefresh(
                checkedAt: now.addingTimeInterval(-3600), now: now))
        check("25 小时前查过要刷新",
              MiniUptimeExpiryRules.needsRefresh(
                checkedAt: now.addingTimeInterval(-25 * 3600), now: now))

        var info = MiniUptimeExpiryInfo()
        check("无记录时需要刷新",
              MiniUptimeExpiryProbe.needsRefresh(httpsConfig, info: info, now: now))
        info.domainCheckedAt = now
        info.certificateCheckedAt = nil
        check("域名查过、证书没查过仍要刷新",
              MiniUptimeExpiryProbe.needsRefresh(httpsConfig, info: info, now: now))
        info.certificateCheckedAt = now
        check("两项都查过不刷新",
              !MiniUptimeExpiryProbe.needsRefresh(httpsConfig, info: info, now: now))
        check("只读 HTTP 域名时只认域名时间",
              MiniUptimeExpiryProbe.needsRefresh(
                httpConfig,
                info: MiniUptimeExpiryInfo(domainCheckedAt: now),
                now: now) == false)

        // MARK: RDAP 解析

        print("\n== RDAP 解析 ==")

        let rdap = """
        {"objectClassName":"domain","ldhName":"example.com",
         "events":[
           {"eventAction":"registration","eventDate":"1995-08-14T04:00:00Z"},
           {"eventAction":"expiration","eventDate":"2027-08-13T04:00:00Z"},
           {"eventAction":"last changed","eventDate":"2026-08-14T07:01:38Z"}
         ]}
        """
        let parsed = MiniUptimeExpiryProbe.expirationDate(fromRDAP: Data(rdap.utf8))
        check("解析出到期日期", parsed != nil)
        if let parsed {
            let components = Calendar(identifier: .gregorian).dateComponents(
                in: TimeZone(secondsFromGMT: 0)!,
                from: parsed)
            checkEqual("到期年份", components.year, 2027)
            checkEqual("到期月份", components.month, 8)
            checkEqual("到期日", components.day, 13)
        }

        let fractional = """
        {"events":[{"eventAction":"expiration","eventDate":"2028-01-02T03:04:05.123Z"}]}
        """
        check("带小数秒也能解析",
              MiniUptimeExpiryProbe.expirationDate(fromRDAP: Data(fractional.utf8)) != nil)

        let noExpiry = """
        {"events":[{"eventAction":"registration","eventDate":"1995-08-14T04:00:00Z"}]}
        """
        check("没有 expiration 事件返回 nil",
              MiniUptimeExpiryProbe.expirationDate(fromRDAP: Data(noExpiry.utf8)) == nil)
        check("非法 JSON 返回 nil",
              MiniUptimeExpiryProbe.expirationDate(fromRDAP: Data("not json".utf8)) == nil)
        check("空对象返回 nil",
              MiniUptimeExpiryProbe.expirationDate(fromRDAP: Data("{}".utf8)) == nil)

        print("\n通过 \(passes) 项，失败 \(failures) 项")
        if failures > 0 { exit(1) }
    }
}
