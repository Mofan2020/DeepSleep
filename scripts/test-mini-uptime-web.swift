//
//  test-mini-uptime-web.swift
//  DeepSleep
//
//  Mini Uptime 本机 WebUI 的自测：请求解析、路由、JSON 渲染、双栈监听。
//
//  为什么双栈要单独测：`127.0.0.1` 通不代表 `::1` 通。只绑 v4 的机器上，
//  浏览器优先 IPv6 时会先试 `::1`、失败、回退 —— 用户看到的是「有时打不开」。
//  所以两个栈各自连一遍，谁起不来都要报错。
//
//  端口冲突也用真监听器占位来测：这类错误只能在真绑定时出现。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation
import Network

@main
struct MiniUptimeWebTests {

    // MARK: - 小工具

    static func parseHead(_ text: String)
        -> Result<MiniUptimeWebRequestParser.Request, MiniUptimeWebRequestParser.Failure>? {
        MiniUptimeWebRequestParser.parseHead(Data(text.utf8))
    }

    static func httpRequest(method: String, urlString: String) async
        -> (status: Int, headers: [String: String], body: String, error: String?) {
        guard let url = URL(string: urlString) else { return (0, [:], "", "bad url") }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 5
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (key, value) in http?.allHeaderFields ?? [:] {
                if let key = key as? String, let value = value as? String { headers[key] = value }
            }
            return (http?.statusCode ?? 0, headers, String(decoding: data, as: UTF8.self), nil)
        } catch {
            return (0, [:], "", error.localizedDescription)
        }
    }

    static func waitUntil(_ timeout: TimeInterval = 5,
                          _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// 读真实的英文译文表（源码里那份 XML plist）。
    ///
    /// 页面渲染要证明「英文下每条文案都有译文」：拿真表当翻译器渲染一遍，
    /// 再断言页面里没有汉字。缺一条译文就会在页面上冒中文 —— 这是唯一
    /// 能抓到「代码里写了新文案、表里忘了加」的办法。
    static func loadEnglishTable() -> [String: String] {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let url = root.appendingPathComponent("DeepSleep/Resources/en.lproj/Localizable.strings")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil),
              let table = plist as? [String: String] else { return [:] }
        return table
    }

    static func containsCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value) || (0x3000...0x303F).contains(scalar.value)
        }
    }

    // MARK: - 测试

    @MainActor
    static func main() async {
        var failures = 0

        // 独立的 UserDefaults suite：测试读写端口、IPv6 开关和 wasRunning，
        // 不能落到用户真实的偏好设置里。
        let suiteName = "com.skyc8266.deepsleep.tests.miniuptimeweb.\(UUID().uuidString)"
        guard let testDefaults = UserDefaults(suiteName: suiteName) else {
            print("无法创建测试 UserDefaults suite")
            exit(1)
        }
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
                failures += 1
            }
        }

        func checkEqual<T: Equatable>(_ name: String, _ lhs: T, _ rhs: T) {
            if lhs == rhs {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)：期望 \(rhs)，实际 \(lhs)")
                failures += 1
            }
        }

        // MARK: 请求解析

        print("\n== 请求解析 ==")

        if case .success(let request)? = parseHead("GET /healthz HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n") {
            checkEqual("方法解析出来", request.method, "GET")
            checkEqual("路径解析出来", request.path, "/healthz")
            checkEqual("版本解析出来", request.version, "HTTP/1.1")
        } else {
            check("标准 GET 能解析", false)
        }

        if case .success(let queryRequest)? = parseHead("GET /api/status?x=1&y=2 HTTP/1.1\r\n\r\n") {
            checkEqual("查询串被丢掉", queryRequest.path, "/api/status")
        } else {
            check("带查询串的请求能解析", false)
        }

        if case .success(let lowerCaseMethod)? = parseHead("get / HTTP/1.1\r\n\r\n") {
            checkEqual("小写方法统一成大写", lowerCaseMethod.method, "GET")
        } else {
            check("小写方法能解析", false)
        }

        if case .failure(let failure)? = parseHead("GARBAGE\r\n\r\n") {
            checkEqual("乱写的请求行判为格式错误", failure, MiniUptimeWebRequestParser.Failure.malformed)
        } else {
            check("乱写的请求行要报错", false)
        }

        checkEqual("半截请求继续等更多字节", parseHead("GET /heal"), nil)

        let oversized = String(repeating: "A", count: MiniUptimeWebRequestParser.maximumHeaderBytes + 10)
        if case .failure(let failure)? = parseHead(oversized) {
            checkEqual("超长请求头判为过大", failure, MiniUptimeWebRequestParser.Failure.tooLarge)
        } else {
            check("超长请求头要报错", false)
        }

        // MARK: 路由

        print("\n== 路由 ==")

        checkEqual("健康检查", MiniUptimeWebRouter.route(method: "GET", path: "/healthz"),
                   MiniUptimeWebRouter.Route.health)
        checkEqual("/health 也认", MiniUptimeWebRouter.route(method: "GET", path: "/health"),
                   MiniUptimeWebRouter.Route.health)
        checkEqual("HEAD 走同一条路由", MiniUptimeWebRouter.route(method: "HEAD", path: "/healthz"),
                   MiniUptimeWebRouter.Route.health)
        checkEqual("状态 JSON", MiniUptimeWebRouter.route(method: "GET", path: "/api/status"),
                   MiniUptimeWebRouter.Route.statusJSON)
        checkEqual("首页", MiniUptimeWebRouter.route(method: "GET", path: "/"),
                   MiniUptimeWebRouter.Route.page)
        checkEqual("未知路径 404", MiniUptimeWebRouter.route(method: "GET", path: "/nope"),
                   MiniUptimeWebRouter.Route.notFound)
        checkEqual("POST 一律拒绝", MiniUptimeWebRouter.route(method: "POST", path: "/healthz"),
                   MiniUptimeWebRouter.Route.methodNotAllowed)
        checkEqual("DELETE 一律拒绝", MiniUptimeWebRouter.route(method: "DELETE", path: "/api/status"),
                   MiniUptimeWebRouter.Route.methodNotAllowed)
        checkEqual("PUT 写路径也拒绝", MiniUptimeWebRouter.route(method: "PUT", path: "/api/monitors"),
                   MiniUptimeWebRouter.Route.methodNotAllowed)

        // MARK: 载荷投影

        print("\n== 载荷投影 ==")

        var upMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "官网", kind: .http, target: "https://example.com/health",
            intervalSeconds: 30, timeoutSeconds: 5))
        upMonitor.ingest(MiniUptimeProbeResult(monitorID: upMonitor.id, timestamp: Date(),
                                              kind: .http, succeeded: true,
                                              latencyMilliseconds: 42, detail: "HTTP 200"))
        upMonitor.ingest(MiniUptimeProbeResult(monitorID: upMonitor.id, timestamp: Date(),
                                              kind: .http, succeeded: false,
                                              latencyMilliseconds: 900, detail: "连接超时"))

        var downMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "关着的端口", kind: .tcp, target: "127.0.0.1", port: 9,
            intervalSeconds: 15, timeoutSeconds: 2, failureThreshold: 1))
        downMonitor.ingest(MiniUptimeProbeResult(monitorID: downMonitor.id, timestamp: Date(),
                                                kind: .tcp, succeeded: false,
                                                latencyMilliseconds: 30, detail: "连接被拒绝"))

        let pausedMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "暂停的", kind: .ping, target: "::1", intervalSeconds: 60,
            isEnabled: false))

        let payload = MiniUptimeWebPayload.make(
            from: [upMonitor, downMonitor, pausedMonitor], sampleLimit: 2)

        checkEqual("载荷条数", payload.monitors.count, 3)
        checkEqual("正常的有 1 条", payload.upCount, 1)
        checkEqual("故障的有 1 条", payload.downCount, 1)
        checkEqual("暂停的有 1 条", payload.pausedCount, 1)
        checkEqual("待测的有 0 条", payload.pendingCount, 0)

        let projectedUp = payload.monitors[0]
        checkEqual("HTTP 目标拼成 URL", projectedUp.target, "https://example.com/health")
        // 延迟取的是**最近一次**探测（成功 42 之后又失败了一次 900）。
        checkEqual("延迟带出来的是最近一次", projectedUp.latencyMilliseconds ?? -1, 900)
        checkEqual("最近结果序列只留 2 条", projectedUp.samples, [true, false])
        checkEqual("成功率是 1/2", projectedUp.successRate ?? -1, 0.5)

        let projectedDown = payload.monitors[1]
        checkEqual("TCP 目标带端口", projectedDown.target, "127.0.0.1:9")
        checkEqual("故障状态标记", projectedDown.status, "down")

        checkEqual("暂停标记", payload.monitors[2].status, "paused")

        // MARK: JSON

        print("\n== JSON ==")

        let state = MiniUptimeWebServerState(isRunning: true, port: 8787,
                                             ipv4Bound: true, ipv6Bound: true,
                                             startedAt: Date())
        let jsonData = MiniUptimeWebRenderer.statusJSON(payload: payload, state: state)
        let jsonText = String(decoding: jsonData, as: UTF8.self)
        check("状态 JSON 能解析", jsonObject(jsonText) != nil)

        if let object = jsonObject(jsonText) {
            let summary = object["summary"] as? [String: Any]
            checkEqual("汇总里的总数", summary?["total"] as? Int ?? -1, 3)
            checkEqual("汇总里的正常数", summary?["up"] as? Int ?? -1, 1)
            let monitors = object["monitors"] as? [[String: Any]]
            checkEqual("监控数组条数", monitors?.count ?? -1, 3)
            checkEqual("第一条的名字", monitors?.first?["name"] as? String ?? "", "官网")
            check("第一条有延迟字段", monitors?.first?["latencyMs"] != nil)
        }

        let healthData = MiniUptimeWebRenderer.healthJSON(state: state)
        if let health = jsonObject(String(decoding: healthData, as: UTF8.self)) {
            checkEqual("健康检查报 ok", health["status"] as? String ?? "", "ok")
            checkEqual("健康检查说 v4 绑上了", health["ipv4"] as? Bool ?? false, true)
            checkEqual("健康检查说 v6 绑上了", health["ipv6"] as? Bool ?? false, true)
            checkEqual("健康检查报端口", health["port"] as? Int ?? -1, 8787)
        } else {
            check("健康检查 JSON 能解析", false)
        }

        // 用户输入里的引号与换行不能把 JSON 打断，更不能顺手塞进响应头。
        var hostileMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "<script>\"\r\nX-Injected: 1", kind: .http,
            target: "https://example.com/", intervalSeconds: 30))
        hostileMonitor.ingest(MiniUptimeProbeResult(monitorID: hostileMonitor.id,
                                                   timestamp: Date(), kind: .http,
                                                   succeeded: true,
                                                   latencyMilliseconds: 3, detail: "HTTP 200"))
        let hostilePayload = MiniUptimeWebPayload.make(from: [hostileMonitor])
        let hostileBody = MiniUptimeWebRenderer.statusJSON(payload: hostilePayload, state: state)
        let hostileResponse = MiniUptimeWebServer.rawResponse(
            status: 200, reason: "OK",
            contentType: "application/json; charset=utf-8",
            body: hostileBody, headOnly: false)
        let hostileText = String(decoding: hostileResponse, as: UTF8.self)

        checkEqual("响应里只有一个头部/正文分隔",
                   hostileText.components(separatedBy: "\r\n\r\n").count, 2)
        check("响应头里没有注入的 X-Injected",
              !hostileText.prefix(400).contains("X-Injected: 1"),
              String(hostileText.prefix(200)))
        let hostileParsed = jsonObject(String(decoding: hostileBody, as: UTF8.self))
        let hostileMonitors = hostileParsed?["monitors"] as? [[String: Any]]
        checkEqual("恶意名字原样存进 JSON（转义正确才拿得回来）",
                   hostileMonitors?.first?["name"] as? String ?? "",
                   "<script>\"\r\nX-Injected: 1")

        // HEAD 不返回正文，但 Content-Length 仍按真实正文长度写。
        let headOnly = MiniUptimeWebServer.rawResponse(
            status: 200, reason: "OK", contentType: "application/json; charset=utf-8",
            body: healthData, headOnly: true)
        let headText = String(decoding: headOnly, as: UTF8.self)
        check("HEAD 响应没有正文",
              headText.components(separatedBy: "\r\n\r\n").count == 2
                && headText.hasSuffix("\r\n\r\n"))
        check("HEAD 仍带 Content-Length",
              headText.contains("Content-Length: \(healthData.count)"))

        // MARK: 维护事件、悬停详情、黄色/红色与有效期

        print("\n== 维护与有效期 ==")

        let richNow = Date(timeIntervalSince1970: 1_800_000_000)
        var richMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "站点", kind: .http, target: "https://example.com/health",
            intervalSeconds: 30, timeoutSeconds: 5, failureThreshold: 1))
        richMonitor.ingest(MiniUptimeProbeResult(
            monitorID: richMonitor.id, timestamp: richNow.addingTimeInterval(-120),
            kind: .http, succeeded: true, latencyMilliseconds: 42, detail: "HTTP 200"))
        richMonitor.ingest(MiniUptimeProbeResult(
            monitorID: richMonitor.id, timestamp: richNow.addingTimeInterval(-60),
            kind: .http, succeeded: false, latencyMilliseconds: 500,
            detail: "连接超时"), maintenanceActive: true)
        richMonitor.ingest(MiniUptimeProbeResult(
            monitorID: richMonitor.id, timestamp: richNow,
            kind: .http, succeeded: false, latencyMilliseconds: 900,
            detail: "连接被拒绝"))
        richMonitor.expiry = MiniUptimeExpiryInfo(
            domainExpiresAt: richNow.addingTimeInterval(10 * 86400),
            certificateExpiresAt: richNow.addingTimeInterval(-86400),
            domainCheckedAt: richNow,
            certificateCheckedAt: richNow)

        let richEvent = MiniUptimeMaintenanceEvent(
            title: "维护<升级>", note: "切换 \"线路\"",
            startsAt: richNow.addingTimeInterval(-30),
            endsAt: richNow.addingTimeInterval(3600))
        let richPayload = MiniUptimeWebPayload.make(
            from: [richMonitor], events: [richEvent], now: richNow)
        checkEqual("详细样本条数", richPayload.monitors[0].sampleDetails.count, 3)
        checkEqual("三档样本依次是绿黄红",
                   richPayload.monitors[0].sampleDetails.map(\.outcome),
                   ["ok", "warning", "failure"])
        checkEqual("维护样本带维护标记",
                   richPayload.monitors[0].sampleDetails[1].isMaintenance, true)
        checkEqual("监控处于维护中", richPayload.monitors[0].inMaintenance, true)
        checkEqual("维护标题带进载荷",
                   richPayload.monitors[0].maintenanceTitle, "维护<升级>")
        checkEqual("域名有效期为即将到期",
                   richPayload.monitors[0].domainExpiryState, "expiringSoon")
        checkEqual("证书有效期为已过期",
                   richPayload.monitors[0].certificateExpiryState, "expired")
        checkEqual("识别出域名目标", richPayload.monitors[0].hasDomainTarget, true)
        checkEqual("识别出证书目标", richPayload.monitors[0].hasCertificateTarget, true)
        checkEqual("载荷带维护事件", richPayload.maintenanceEvents.count, 1)
        checkEqual("维护事件阶段为进行中",
                   richPayload.maintenanceEvents.first?.phase, "active")
        checkEqual("维护中的监控计数", richPayload.maintenanceCount, 1)

        let richJSONData = MiniUptimeWebRenderer.statusJSON(payload: richPayload, state: state)
        if let richJSON = jsonObject(String(decoding: richJSONData, as: UTF8.self)) {
            let richMonitors = richJSON["monitors"] as? [[String: Any]]
            let first = richMonitors?.first
            checkEqual("JSON 带维护标记", first?["maintenance"] as? Bool, true)
            let details = first?["sampleDetails"] as? [[String: Any]]
            checkEqual("JSON 详细样本条数", details?.count, 3)
            checkEqual("JSON 末尾样本是红色档",
                       details?.last?["outcome"] as? String, "failure")
            check("JSON 样本带延迟字段", details?.last?["latencyMs"] != nil)
            check("JSON 样本带时间字段", details?.last?["timestamp"] != nil)
            let expiry = first?["expiry"] as? [String: Any]
            checkEqual("JSON 域名状态",
                       expiry?["domainState"] as? String, "expiringSoon")
            checkEqual("JSON 证书状态",
                       expiry?["certificateState"] as? String, "expired")
            check("JSON 有域名到期时间", expiry?["domainExpiresAt"] != nil)
            check("JSON 有证书到期时间", expiry?["certificateExpiresAt"] != nil)
            let events = richJSON["maintenanceEvents"] as? [[String: Any]]
            checkEqual("JSON 维护事件条数", events?.count, 1)
            checkEqual("JSON 维护事件标题",
                       events?.first?["title"] as? String, "维护<升级>")
            let summary = richJSON["summary"] as? [String: Any]
            checkEqual("JSON 汇总维护数", summary?["maintenance"] as? Int, 1)
        } else {
            check("维护 JSON 能解析", false)
        }

        let richPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: richPayload, state: state,
            translator: { $0 }, languageCode: "zh-Hans"), as: UTF8.self)
        check("色块悬停带 data-tip", richPage.contains("data-tip=\""))
        check("三档色块类都出现",
              richPage.contains("class=\"bar ok\"")
                && richPage.contains("class=\"bar warning\"")
                && richPage.contains("class=\"bar failure\""))
        check("悬停提示含时间、延迟与失败说明",
              richPage.contains("500 ms") && richPage.contains("连接超时")
                && richPage.contains("&#10;"))
        check("色块有悬停 tooltip 样式",
              richPage.contains(".bar-wrap:hover::after")
                && richPage.contains("content: attr(data-tip)"))
        check("维护事件区块出现",
              richPage.contains("维护事件") && richPage.contains("进行中"))
        check("维护横幅出现", richPage.contains("maintenance-banner"))
        check("维护监控显示维护徽标",
              richPage.contains("badge maintenance") && richPage.contains("维护中"))
        check("即将到期标黄",
              richPage.contains("expiry-warn") && richPage.contains("剩余 10 天"))
        check("已过期标红",
              richPage.contains("expiry-bad") && richPage.contains("已过期 1 天"))
        check("维护标题里的尖括号被转义",
              richPage.contains("维护&lt;升级&gt;")
                && !richPage.contains("维护<升级>"))
        check("维护说明里的引号被转义",
              richPage.contains("切换 &quot;线路&quot;"))

        // MARK: 状态页面

        print("\n== 状态页面 ==")

        let zhPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: payload, state: state,
            translator: { $0 }, languageCode: "zh-Hans"), as: UTF8.self)
        check("中文页面是完整 HTML",
              zhPage.contains("<!DOCTYPE html>") && zhPage.contains("</html>"))
        check("中文页面有标题", zhPage.contains("Mini Uptime 状态"))
        check("中文页面有延迟标签", zhPage.contains("延迟"), "")
        check("中文页面列出监控名", zhPage.contains("官网"))
        check("中文页面有状态徽标", zhPage.contains("正常"))
        check("页面不再有页脚说明", !zhPage.contains("只读页面") && !zhPage.contains("<footer"))
        check("页面带自动刷新", zhPage.contains("http-equiv=\"refresh\""))
        checkEqual("页面语言标记", zhPage.contains("lang=\"zh-Hans\""), true)
        check("页面没有表单控件（只读）",
              !zhPage.contains("<form") && !zhPage.contains("<input"),
              "页面里出现了表单元素")
        check("页面里没有内联脚本", !zhPage.contains("<script"))

        let englishTable = Self.loadEnglishTable()
        check("读到英文译文表", !englishTable.isEmpty,
              "读不到 DeepSleep/Resources/en.lproj/Localizable.strings")
        let englishTranslator: @MainActor (String) -> String = { key in
            englishTable[key] ?? key
        }

        // 英文页面里新增文案全部有译文。监控名、说明用 ASCII，免得用户数据里的汉字误判。
        var enRichMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "Example Site", kind: .http, target: "https://example.com/health",
            intervalSeconds: 30, timeoutSeconds: 5, failureThreshold: 1))
        enRichMonitor.ingest(MiniUptimeProbeResult(
            monitorID: enRichMonitor.id, timestamp: richNow,
            kind: .http, succeeded: false, latencyMilliseconds: 500,
            detail: "timeout"))
        enRichMonitor.expiry = MiniUptimeExpiryInfo(
            domainExpiresAt: richNow.addingTimeInterval(10 * 86400),
            certificateExpiresAt: richNow.addingTimeInterval(-86400),
            domainCheckedAt: richNow, certificateCheckedAt: richNow)
        let enRichEvent = MiniUptimeMaintenanceEvent(
            title: "Network upgrade", note: "Core switch",
            startsAt: richNow.addingTimeInterval(-30),
            endsAt: richNow.addingTimeInterval(3600))
        let enRichPayload = MiniUptimeWebPayload.make(
            from: [enRichMonitor], events: [enRichEvent], now: richNow)
        let enRichPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: enRichPayload, state: state,
            translator: englishTranslator, languageCode: "en"), as: UTF8.self)
        check("英文页面有域名/证书有效期标签",
              enRichPage.contains("Domain expiry")
                && enRichPage.contains("Certificate expiry"))
        check("英文页面有维护事件区块",
              enRichPage.contains("Maintenance events"))
        check("英文页面里没有汉字（新增文案缺译会暴露）",
              !Self.containsCJK(enRichPage),
              Self.containsCJK(enRichPage) ? String(enRichPage.filter {
                  $0.unicodeScalars.contains { s in (0x4E00...0x9FFF).contains(s.value) }
              }.prefix(40)) : "")

        // 这个用例要判「英文页面里没有汉字」，所以监控名和目标都用 ASCII ——
        // 监控名是用户数据，混进来会误判。
        var asciiMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "Example Site", kind: .http, target: "https://example.com/health",
            intervalSeconds: 30, timeoutSeconds: 5))
        asciiMonitor.ingest(MiniUptimeProbeResult(monitorID: asciiMonitor.id,
                                                 timestamp: Date(), kind: .http,
                                                 succeeded: true,
                                                 latencyMilliseconds: 88,
                                                 detail: "HTTP 200"))
        let asciiPayload = MiniUptimeWebPayload.make(from: [asciiMonitor])

        let enPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: asciiPayload, state: state,
            translator: englishTranslator, languageCode: "en"), as: UTF8.self)
        check("英文页面有英文标题", enPage.contains("Mini Uptime Status"))
        check("英文页面有英文标签",
              enPage.contains("Latency") && enPage.contains("Success rate"))
        checkEqual("英文页面语言标记", enPage.contains("lang=\"en\""), true)
        check("英文页面里的状态徽标是英文", enPage.contains("Normal"))
        check("英文页面里没有汉字（缺译会在这里暴露）",
              !Self.containsCJK(enPage),
              Self.containsCJK(enPage)
                ? "仍有汉字：" + String(enPage.filter { $0.unicodeScalars.contains { s in
                    (0x4E00...0x9FFF).contains(s.value) } }.prefix(40))
                : "")

        // 实时系统状态：有数据时出区块，一项都没有时整段不出。
        let statusPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: payload, state: state,
            system: MiniUptimeSystemStatus(
                cpuPercent: 12.5, memoryPercent: 64.0, cpuTemperatureCelsius: 48.2,
                downloadBytesPerSecond: 1_500_000, uploadBytesPerSecond: 80_000,
                loadAverage: 1.85),
            translator: { $0 }, languageCode: "zh-Hans"), as: UTF8.self)
        check("系统状态区块出现", statusPage.contains("系统状态"))
        check("系统状态显示 CPU 与内存", statusPage.contains("12.5%") && statusPage.contains("64.0%"))
        check("系统状态显示温度", statusPage.contains("48.2°C"))
        check("系统状态显示负载", statusPage.contains("1.85"))

        let noStatusPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: payload, state: state,
            system: MiniUptimeSystemStatus(),
            translator: { $0 }, languageCode: "zh-Hans"), as: UTF8.self)
        check("没有系统数据时不出区块", !noStatusPage.contains("系统状态"))

        let enStatusPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: asciiPayload, state: state,
            system: MiniUptimeSystemStatus(cpuPercent: 12.5, memoryPercent: 64.0),
            translator: englishTranslator, languageCode: "en"), as: UTF8.self)
        check("英文系统状态没有汉字", !Self.containsCJK(enStatusPage))

        let emptyPageZH = String(decoding: MiniUptimeWebRenderer.page(
            payload: MiniUptimeWebPayload.make(from: []), state: state,
            translator: { $0 }, languageCode: "zh-Hans"), as: UTF8.self)
        check("没有监控时给出空状态说明", emptyPageZH.contains("还没有监控"))

        let emptyPageEN = String(decoding: MiniUptimeWebRenderer.page(
            payload: MiniUptimeWebPayload.make(from: []), state: state,
            translator: englishTranslator, languageCode: "en"), as: UTF8.self)
        check("英文空状态也有译文", emptyPageEN.contains("No monitors yet"))
        check("英文空状态里没有汉字", !Self.containsCJK(emptyPageEN))

        // 用户输入里的尖括号必须被转义，不能变成真的脚本标签。
        let xssMonitor = MiniUptimeMonitor(config: MiniUptimeMonitorConfig(
            name: "<script>alert(1)</script>", kind: .http,
            target: "https://example.com/\"onmouseover=alert(2)", intervalSeconds: 30))
        let xssPage = String(decoding: MiniUptimeWebRenderer.page(
            payload: MiniUptimeWebPayload.make(from: [xssMonitor]), state: state,
            translator: { $0 }, languageCode: "zh-Hans"), as: UTF8.self)
        check("尖括号被转义", xssPage.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        check("页面里没有可执行的 script 标签", !xssPage.contains("<script"))
        check("引号被转义", xssPage.contains("&quot;onmouseover"))

        // MARK: 双栈监听

        print("\n== 双栈监听 ==")

        let server = MiniUptimeWebServer(
            monitorsProvider: { [upMonitor, downMonitor, pausedMonitor] },
            translator: { $0 },
            languageCode: { "zh-Hans" },
            defaults: testDefaults)
        server.start(port: 0)

        let started = await waitUntil { server.state.isRunning || server.state.error != nil }
        check("服务在超时内给出结果", started)
        checkEqual("启动没有报错", server.state.error ?? "", "")
        check("IPv4 绑上了", server.state.ipv4Bound)
        check("IPv6 绑上了", server.state.ipv6Bound)
        let port = server.state.port
        check("端口号有效", port > 0, "\(port)")

        if port > 0 {
            let v4Health = await httpRequest(method: "GET",
                                             urlString: "http://127.0.0.1:\(port)/healthz")
            checkEqual("IPv4 健康检查 200", v4Health.status, 200)
            check("IPv4 健康检查体是 JSON", jsonObject(v4Health.body) != nil, v4Health.body)

            let v6Health = await httpRequest(method: "GET",
                                             urlString: "http://[::1]:\(port)/healthz")
            checkEqual("IPv6 健康检查 200", v6Health.status, 200)
            if let object = jsonObject(v6Health.body) {
                checkEqual("IPv6 那一路也报双栈在位",
                           object["ipv6"] as? Bool ?? false, true)
            } else {
                check("IPv6 健康检查体是 JSON", false, v6Health.body)
            }

            let v4Status = await httpRequest(method: "GET",
                                            urlString: "http://127.0.0.1:\(port)/api/status")
            checkEqual("IPv4 状态端点 200", v4Status.status, 200)
            if let object = jsonObject(v4Status.body),
               let monitors = object["monitors"] as? [[String: Any]] {
                checkEqual("状态端点带出 3 条监控", monitors.count, 3)
                check("状态端点带出名字",
                      monitors.contains { ($0["name"] as? String) == "官网" })
            } else {
                check("状态端点体是 JSON", false, v4Status.body)
            }

            let v6Status = await httpRequest(method: "GET",
                                            urlString: "http://[::1]:\(port)/api/status")
            checkEqual("IPv6 状态端点 200", v6Status.status, 200)

            let page = await httpRequest(method: "GET", urlString: "http://127.0.0.1:\(port)/")
            checkEqual("首页 200", page.status, 200)
            check("首页是 HTML 页面", page.body.contains("<!DOCTYPE html>"), page.body.prefix(80).description)
            check("首页写着页面标题", page.body.contains("Mini Uptime 状态"))
            check("首页内容类型是 text/html",
                  (page.headers["Content-Type"] ?? page.headers["content-type"] ?? "")
                    .contains("text/html"),
                  "\(page.headers)")

            let missing = await httpRequest(method: "GET",
                                           urlString: "http://127.0.0.1:\(port)/nope")
            checkEqual("未知路径 404", missing.status, 404)

            let write = await httpRequest(method: "POST",
                                         urlString: "http://127.0.0.1:\(port)/api/status")
            checkEqual("POST 被拒 405", write.status, 405)
            check("405 带 Allow 头",
                  (write.headers["Allow"] ?? write.headers["allow"] ?? "").contains("GET"),
                  "\(write.headers)")

            let headRequest = await httpRequest(method: "HEAD",
                                               urlString: "http://127.0.0.1:\(port)/healthz")
            checkEqual("HEAD 200", headRequest.status, 200)
            checkEqual("HEAD 没有正文", headRequest.body, "")

            let health = jsonObject(v4Health.body)
            checkEqual("请求计数在涨", (health?["requests"] as? Int ?? 0) > 0, true)
        }

        checkEqual("本机地址那一行只在双栈都在时给",
                   server.state.localAddress ?? "", "http://127.0.0.1:\(port)/")

        check("运行中记下 wasRunning=true",
              testDefaults.bool(forKey: MiniUptimeWebServer.wasRunningKey))

        server.stop()
        checkEqual("停止后不再运行", server.state.isRunning, false)
        checkEqual("停止后没有本机地址", server.state.localAddress, nil)
        check("停止后记下 wasRunning=false",
              !testDefaults.bool(forKey: MiniUptimeWebServer.wasRunningKey))

        // 上次开着 → 启动时自动恢复；上次关着 → 什么都不做。
        testDefaults.set(true, forKey: MiniUptimeWebServer.wasRunningKey)
        server.restoreAfterLaunch()
        let restored = await waitUntil { server.state.isRunning || server.state.error != nil }
        check("restoreAfterLaunch 按上次状态恢复运行", restored && server.state.isRunning)
        server.stop()

        let idleServer = MiniUptimeWebServer(
            monitorsProvider: { [] }, translator: { $0 }, languageCode: { "zh-Hans" },
            defaults: testDefaults)
        idleServer.restoreAfterLaunch()
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("上次关着时 restoreAfterLaunch 不启动", !idleServer.state.isRunning)

        // 启动过程中点停止：绑定完成后不应该又变成运行中。
        let racer = MiniUptimeWebServer(
            monitorsProvider: { [] }, translator: { $0 }, languageCode: { "zh-Hans" },
            defaults: testDefaults)
        testDefaults.set(false, forKey: MiniUptimeWebServer.wasRunningKey)
        racer.start(port: 0)
        racer.stop()
        try? await Task.sleep(nanoseconds: 300_000_000)
        check("启动途中停止后不会又被拉起来", !racer.state.isRunning,
              racer.state.isRunning ? "实际仍在运行" : "")

        // MARK: 端口冲突

        print("\n== 端口冲突 ==")

        // 先占住一个 IPv4 回环端口，再让服务去绑它。
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: 0)!)
        let blocker = try? NWListener(using: parameters)
        blocker?.start(queue: .global())
        let blockerReady = await waitUntil { blocker?.port != nil }
        check("占位监听器起来了", blockerReady)
        let blockedPort = blocker?.port?.rawValue ?? 0

        if blockedPort > 0 {
            let conflicted = MiniUptimeWebServer(
                monitorsProvider: { [] }, translator: { $0 }, languageCode: { "zh-Hans" },
                defaults: testDefaults)
            conflicted.start(port: blockedPort)
            _ = await waitUntil { conflicted.state.isRunning || conflicted.state.error != nil }

            check("端口被占时整体失败，不假装在跑", !conflicted.state.isRunning)
            check("端口被占时不谎报单栈可用",
                  !conflicted.state.ipv4Bound && !conflicted.state.ipv6Bound)
            check("端口被占时给出原因", conflicted.state.error != nil,
                  conflicted.state.error ?? "")
            check("原因里点明端口被占用",
                  (conflicted.state.error ?? "").contains("占用"),
                  conflicted.state.error ?? "")
            checkEqual("失败时没有本机地址", conflicted.state.localAddress, nil)
        }

        blocker?.cancel()

        print("\n=== 结果 ===")
        if failures == 0 {
            print("  全部通过")
        } else {
            print("  失败 \(failures) 项")
        }
        exit(failures == 0 ? 0 : 1)
    }
}
