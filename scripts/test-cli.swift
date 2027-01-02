//
//  test-cli.swift
//  DeepSleep 回归测试
//
//  命令行纯逻辑：全局选项、常用命令 → 控制方法映射、方法直通、类型转换、
//  JSON 与人工输出、帮助文本，以及 CLIClient 的 socket 往返（本地假服务器）。
//

import Foundation
import Darwin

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

private func plan(_ tokens: [String]) -> CLIRequestPlan? {
    guard case .control(let plan) = try? CLIPlanBuilder.resolve(tokens) else { return nil }
    return plan
}

private func errorMessage(_ tokens: [String]) -> String? {
    do {
        _ = try CLIPlanBuilder.resolve(tokens)
        return nil
    } catch let error as CLIError {
        return error.description
    } catch {
        return String(describing: error)
    }
}

@main
struct CLITests {

    static func main() {
        testGlobals()
        testCuratedCommands()
        testRawAndCall()
        testJSONAndRendering()
        testHelpAndCatalogCoverage()
        testClientRoundTrip()
        print("\n通过 \(passed)，失败 \(failed)")
        exit(failed == 0 ? 0 : 1)
    }

    static func testGlobals() {
        if let (globals, rest) = try? CLIGlobals.parse(["--json", "status"]) {
            check("全局 --json 被拿走", globals.json && rest == ["status"])
        } else {
            check("全局 --json 被拿走", false)
        }
        if let (globals, rest) = try? CLIGlobals.parse(["status", "--json"]) {
            check("命令后的 --json 也识别", globals.json && rest == ["status"])
        } else {
            check("命令后的 --json 也识别", false)
        }
        if let (globals, rest) = try? CLIGlobals.parse(["--timeout", "12", "--no-launch", "--app", "/tmp/X.app", "status"]) {
            check("全局 --timeout / --no-launch / --app",
                  globals.timeout == 12 && !globals.launchIfNeeded && globals.appPath == "/tmp/X.app"
                      && rest == ["status"])
        } else {
            check("全局 --timeout / --no-launch / --app", false)
        }
        if let (globals, rest) = try? CLIGlobals.parse(["--app=/tmp/A.app", "--timeout=5", "status"]) {
            check("--app= / --timeout= 写法", globals.appPath == "/tmp/A.app" && globals.timeout == 5 && rest == ["status"])
        } else {
            check("--app= / --timeout= 写法", false)
        }
        if let (globals, rest) = try? CLIGlobals.parse(["status", "--help"]) {
            check("命令后的 --help 触发帮助", globals.help && rest == ["status"])
        } else {
            check("命令后的 --help 触发帮助", false)
        }
    }

    static func testCuratedCommands() {
        if let p = plan(["status"]) {
            check("status → status", p.method == "status")
        } else { check("status → status", false) }

        if let p = plan(["hold", "display", "idle-system", "--minutes", "30"]) {
            let kinds = p.params["kinds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            check("hold 解析类型与分钟", p.method == "hold" && kinds == ["display", "idle-system"]
                    && p.params["minutes"]?.intValue == 30)
        } else { check("hold 解析类型与分钟", false) }

        if let p = plan(["hold"]) {
            let kinds = p.params["kinds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            check("hold 默认 idle-system", kinds == ["idle-system"])
        } else { check("hold 默认 idle-system", false) }

        if let p = plan(["hold", "display,all"]) {
            let kinds = p.params["kinds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            check("hold 逗号分隔", kinds == ["display", "all"])
        } else { check("hold 逗号分隔", false) }

        check("release → release", plan(["release"])?.method == "release")
        check("sleep → sleep_now", plan(["sleep"])?.method == "sleep_now")

        if let p = plan(["assertion", "display", "on"]) {
            check("assertion on", p.method == "set_assertion" && p.params["kind"]?.stringValue == "display"
                    && p.params["enabled"]?.boolValue == true)
        } else { check("assertion on", false) }

        if let p = plan(["sleep-disabled", "off"]) {
            check("sleep-disabled off", p.method == "set_sleep_disabled" && p.params["enabled"]?.boolValue == false)
        } else { check("sleep-disabled off", false) }

        if let p = plan(["countdown", "45"]) {
            check("countdown 45", p.method == "countdown_start" && p.params["minutes"]?.intValue == 45)
        } else { check("countdown 45", false) }
        check("countdown cancel", plan(["countdown", "cancel"])?.method == "countdown_cancel")

        if let p = plan(["wake", "in", "30", "--note", "下载完成"]) {
            check("wake in", p.method == "schedule_wake" && p.params["in_minutes"]?.intValue == 30
                    && p.params["note"]?.stringValue == "下载完成")
        } else { check("wake in", false) }

        if let p = plan(["wake", "repeat", "07:30", "--weekdays", "mon,wed,sun"]) {
            let days = p.params["weekdays"]?.arrayValue?.compactMap(\.intValue) ?? []
            check("wake repeat 星期映射", p.method == "schedule_wake_repeating"
                    && p.params["time"]?.stringValue == "07:30" && days == [2, 4, 1])
        } else { check("wake repeat 星期映射", false) }

        if let p = plan(["wake", "list"]) {
            check("wake list", p.method == "wake_schedules_list")
        } else { check("wake list", false) }
        if let p = plan(["wake", "cancel", "abc"]) {
            check("wake cancel", p.method == "cancel_wake" && p.params["id"]?.stringValue == "abc")
        } else { check("wake cancel", false) }

        if let p = plan(["server-mode", "on"]) {
            check("server-mode on", p.method == "server_mode" && p.params["enabled"]?.boolValue == true)
        } else { check("server-mode on", false) }
        if let p = plan(["server-mode", "config", "--idle-minutes", "15"]) {
            check("server-mode config", p.method == "server_mode_config"
                    && p.params["idle_threshold_minutes"]?.intValue == 15)
        } else { check("server-mode config", false) }

        if let p = plan(["logs", "--count", "20", "--errors"]) {
            check("logs → log_read", p.method == "log_read" && p.params["count"]?.intValue == 20
                    && p.params["errors_only"]?.boolValue == true)
        } else { check("logs → log_read", false) }
        check("logs clear", plan(["logs", "clear"])?.method == "log_clear")

        check("blockers 走 external_activity_status", plan(["blockers"])?.method == "external_activity_status"
                && plan(["blockers"])?.view == "blockers")
        check("rivals view", plan(["rivals"])?.view == "rivals")
        check("changes view", plan(["changes"])?.view == "changes")

        if let p = plan(["audio", "volume", "music", "50"]) {
            check("audio volume 百分数归一化", p.method == "audio_set_volume"
                    && p.params["volume"]?.doubleValue == 0.5 && p.params["key"]?.stringValue == "music")
        } else { check("audio volume 百分数归一化", false) }

        if let p = plan(["chmod", "apply", "/tmp/x", "755"]) {
            check("chmod apply 755 → 493", p.method == "chmod_apply" && p.params["mode"]?.intValue == 493)
        } else { check("chmod apply 755 → 493", false) }
        if let p = plan(["chmod", "apply", "/tmp/x", "0644"]) {
            check("chmod apply 0644 → 420", p.params["mode"]?.intValue == 420)
        } else { check("chmod apply 0644 → 420", false) }

        if let p = plan(["quick-quit", "--dry-run"]) {
            check("quick-quit --dry-run", p.method == "quick_quit_run" && p.params["dry_run"]?.boolValue == true)
        } else { check("quick-quit --dry-run", false) }

        if let p = plan(["uninstall", "--confirm", "UNINSTALL"]) {
            check("uninstall 需确认", p.method == "uninstall" && p.params["confirm"]?.stringValue == "UNINSTALL")
        } else { check("uninstall 需确认", false) }
        check("uninstall 无确认报错", errorMessage(["uninstall"])?.contains("UNINSTALL") == true)

        if let p = plan(["hosts", "editors-set", "--uids", "501,502", "--names", "a,b"]) {
            let uids = p.params["uids"]?.arrayValue?.compactMap(\.intValue) ?? []
            let names = p.params["usernames"]?.arrayValue?.compactMap(\.stringValue) ?? []
            check("hosts editors-set", p.method == "hosts_editors_set" && uids == [501, 502] && names == ["a", "b"])
        } else { check("hosts editors-set", false) }

        if let p = plan(["devtools", "install", "php", "8.5.8", "--method", "sourceBuild"]) {
            check("devtools install", p.method == "devtools_install" && p.params["kind"]?.stringValue == "php"
                    && p.params["version"]?.stringValue == "8.5.8" && p.params["method"]?.stringValue == "sourceBuild")
        } else { check("devtools install", false) }

        if let p = plan(["preferences", "set", "a=1", "--b", "true"]) {
            check("preferences set key=value 与 --b",
                  p.method == "preferences_set" && p.params["a"]?.intValue == 1 && p.params["b"]?.boolValue == true)
        } else { check("preferences set key=value 与 --b", false) }

        if let p = plan(["backup", "create", "--categories", "settings,hosts"]) {
            let categories = p.params["categories"]?.arrayValue?.compactMap(\.stringValue) ?? []
            check("backup create 分类", p.method == "backup_create" && categories == ["settings", "hosts"])
        } else { check("backup create 分类", false) }

        if let p = plan(["nice", "set", "123", "5"]) {
            check("nice set", p.method == "nice_set" && p.params["pid"]?.intValue == 123
                    && p.params["value"]?.intValue == 5)
        } else { check("nice set", false) }
        if let p = plan(["nice", "chrome"]) {
            check("nice 关键词列表", p.method == "nice_list" && p.params["query"]?.stringValue == "chrome")
        } else { check("nice 关键词列表", false) }

        check("未知命令报用法错误", errorMessage(["definitely-not-a-command"])?.contains("未知命令") == true)
        check("assertion 缺参数报错", errorMessage(["assertion", "display"]) != nil)
    }

    static func testRawAndCall() {
        if let p = plan(["log_read", "--count", "5", "--errors_only", "true"]) {
            check("方法直通按类型转换", p.method == "log_read"
                    && p.params["count"]?.intValue == 5
                    && p.params["errors_only"]?.boolValue == true)
        } else { check("方法直通按类型转换", false) }

        if let p = plan(["log_read", "--count", "5"]) {
            check("方法直通可省略可选参数", p.params["errors_only"] == nil)
        } else { check("方法直通可省略可选参数", false) }

        if let p = plan(["devtools_start", "--id", "abc"]) {
            check("方法直通传字符串参数", p.method == "devtools_start" && p.params["id"]?.stringValue == "abc")
        } else { check("方法直通传字符串参数", false) }

        let missing = errorMessage(["devtools_start"])
        check("方法直通缺必填参数报错", missing?.contains("缺少必填参数") == true && missing?.contains("--id") == true)

        if let p = plan(["quick_quit_target_add", "--bundle_id", "com.a.b"]) {
            check("方法直通接受 snake_case 选项", p.method == "quick_quit_target_add"
                    && p.params["bundle_id"]?.stringValue == "com.a.b")
        } else { check("方法直通接受 snake_case 选项", false) }
        check("方法直通拒绝位置参数", errorMessage(["quick_quit_target_add", "com.a.b"])?.contains("位置参数") == true
                && plan(["log_read", "5"]) == nil)

        if let p = plan(["call", "hold", "kinds=[\"display\"]", "minutes=30"]) {
            let kinds = p.params["kinds"]?.arrayValue?.compactMap(\.stringValue) ?? []
            check("call 值按 JSON 推断", p.method == "hold" && kinds == ["display"] && p.params["minutes"]?.intValue == 30)
        } else { check("call 值按 JSON 推断", false) }

        if let p = plan(["call", "log_read", "--params", "{\"count\":3}"]) {
            check("call --params JSON 对象", p.params["count"]?.intValue == 3)
        } else { check("call --params JSON 对象", false) }

        check("call 未知方法报错", errorMessage(["call", "nope"])?.contains("未知控制方法") == true)
        check("call --params 非对象报错", errorMessage(["call", "log_read", "--params", "[1]"]) != nil)
    }

    static func testJSONAndRendering() {
        let value: JSONValue = .object([
            "b": .array([.bool(true), .null]),
            "a": .string("引号\"与\n换行"),
            "n": .number(3)
        ])
        let compact = CLIJSON.compact(value)
        check("JSON 紧凑且键排序", compact.hasPrefix("{\"a\":\"引号\\\"与\\n换行\",\"b\":[true,null],\"n\":3}"))
        check("JSON 整数不写小数点", CLIJSON.compact(.number(12)) == "12")

        let statusResult: JSONValue = .object([
            "summary": .string("保持：display"),
            "active_assertions": .array([.string("display")]),
            "server_mode_phase": .string("off"),
            "helper_ready": .bool(true)
        ])
        let human = CLIRenderer.render(plan: cliPlan("status"), result: statusResult, json: false)
        check("status 人工输出包含摘要与助手", human.contains("保持：display") && human.contains("生效保持项：display")
                && human.contains("助手：就绪"))
        let json = CLIRenderer.render(plan: cliPlan("status"), result: statusResult, json: true)
        check("--json 输出原始单行 JSON", json.hasPrefix("{") && !json.contains("\n")
                && json.contains("\"summary\":\"保持：display\""))

        let logResult: JSONValue = .object([
            "total": .number(2),
            "file_path": .string("/tmp/app.log"),
            "entries": .array([
                .object(["date": .string("2027-01-01T10:00:00Z"), "text": .string("第一条"), "is_error": .bool(false)]),
                .object(["date": .string("2027-01-01T10:01:00Z"), "text": .string("坏了"), "is_error": .bool(true)])
            ])
        ])
        let logText = CLIRenderer.render(plan: cliPlan("log_read"), result: logResult, json: false)
        check("logs 人工输出按最新在前并标错误", logText.contains("共 2 条") && logText.contains("[错误] 坏了")
                && logText.range(of: "坏了")!.lowerBound < logText.range(of: "第一条")!.lowerBound)

        let external: JSONValue = .object([
            "blockers": .array([.object(["name": .string("caffeinate"), "pid": .number(42),
                                          "is_self": .bool(false), "is_preventing_system_sleep": .bool(true),
                                          "assertions": .array([.object(["type": .string("PreventUserIdleSystemSleep"),
                                                                        "reason": .string("下载")])])])]),
            "rivals": .array([.object(["name": .string("Amphetamine"), "bundle_id": .string("com.x"),
                                       "note": .string("可能修改")])]),
            "changes": .array([.object(["date": .string("2027-01-01T10:00:00Z"), "by_self": .bool(false),
                                        "key": .string("sleep"), "old_value": .string("0"),
                                        "new_value": .string("1")])])
        ])
        let blockers = CLIRenderer.render(plan: CLIRequestPlan(method: "external_activity_status", params: .object([:]), view: "blockers"),
                                          result: external, json: false)
        check("blockers 人工输出", blockers.contains("caffeinate") && blockers.contains("阻止系统睡眠")
                && blockers.contains("下载"))
        let changes = CLIRenderer.render(plan: CLIRequestPlan(method: "external_activity_status", params: .object([:]), view: "changes"),
                                         result: external, json: false)
        check("changes 人工输出外部来源", changes.contains("外部改动") && changes.contains("sleep：0 → 1"))
    }

    static func testHelpAndCatalogCoverage() {
        let help = CLIUsage.help()
        check("帮助列出全局选项与所有分组", help.contains("--json") && help.contains("唤醒与状态")
                && help.contains("开发者工具") && help.contains("备份与维护"))
        check("帮助里的用法未被截断", help.contains("devtools status|installations")
                && help.contains("wake in <分钟>"))
        var allImplemented = true
        var failures: [String] = []
        for spec in CLICommandTable.curated {
            do {
                _ = try CLIPlanBuilder.curatedPlan(spec.name, CLIArgs([]))
            } catch let error as CLIError {
                if error.description.hasPrefix("未知命令") {
                    allImplemented = false
                    failures.append(spec.name)
                }
            } catch {
                allImplemented = false
                failures.append(spec.name)
            }
            if CLIUsage.help(topic: spec.name).contains("没有找到") { allImplemented = false }
        }
        check("每个常用命令都在 switch 里有实现", allImplemented, failures.joined(separator: ", "))
        check("常用命令分组都有归属", CLICommandTable.curated.allSatisfy { !$0.group.isEmpty })
        check("命令名不重复", Set(CLICommandTable.curated.map(\.name)).count == CLICommandTable.curated.count)
        check("methods 输出行数等于目录工具数", CLIUsage.methods(filter: nil, json: false).split(separator: "\n").count == ControlCatalog.tools.count)
        check("describe 输出参数与用法", CLIUsage.describe(ControlCatalog.tools[0]).contains("用法：deepsleep"))
        check("methods --json 是数组", CLIUsage.methods(filter: "log_read", json: true).hasPrefix("["))
    }

    static func testClientRoundTrip() {
        let path = "/tmp/deepsleep_cli_test_\(getpid()).sock"
        unlink(path)
        guard let listener = try? UnixSocket.makeListener(at: path) else {
            check("测试 socket 监听创建", false)
            return
        }
        defer {
            Darwin.close(listener)
            unlink(path)
        }

        let captured = Capture()
        DispatchQueue.global().async {
            guard let conn = try? acceptConnection(listener) else { return }
            defer { Darwin.close(conn) }
            guard let request = try? UnixSocket.readFrame(conn, as: ControlRequest.self) else { return }
            captured.record(request)
            let response = ControlResponse.success(id: request.id, result: .object([
                "echo": request.params ?? .null
            ]))
            try? UnixSocket.sendFrame(conn, response)
        }

        let client = CLIClient(config: CLIClientConfig(socketPath: path, appPath: nil, timeout: 5, launchIfNeeded: false))
        let result = client.call(method: "log_read", params: .object(["count": .number(3)]))
        switch result {
        case .success(let value):
            check("CLIClient 收到结果", value["echo"]?["count"]?.intValue == 3)
        case .failure(let error):
            check("CLIClient 收到结果", false, error.description)
        }
        if let request = captured.request {
            check("服务端收到方法与参数", request.method == "log_read" && request.params?["count"]?.intValue == 3)
        } else {
            check("服务端收到方法与参数", false)
        }

        // 失败响应要映射成远端错误（退出码 1）。
        let failPath = "/tmp/deepsleep_cli_test_fail_\(getpid()).sock"
        unlink(failPath)
        guard let failListener = try? UnixSocket.makeListener(at: failPath) else { return }
        DispatchQueue.global().async {
            guard let conn = try? acceptConnection(failListener) else { return }
            defer { Darwin.close(conn) }
            if let request = try? UnixSocket.readFrame(conn, as: ControlRequest.self) {
                try? UnixSocket.sendFrame(conn, ControlResponse.failure(id: request.id, code: "invalid_params", message: "参数不对"))
            }
        }
        let failClient = CLIClient(config: CLIClientConfig(socketPath: failPath, appPath: nil, timeout: 5, launchIfNeeded: false))
        switch failClient.call(method: "x", params: .object([:])) {
        case .failure(let error):
            check("失败响应映射为远端错误", error.exitCode == 1 && error.description.contains("参数不对"))
        case .success:
            check("失败响应映射为远端错误", false)
        }
        Darwin.close(failListener)
        unlink(failPath)

        // 没有 socket 且不自动拉起时给连接错误（退出码 3）。
        let nobody = CLIClient(config: CLIClientConfig(socketPath: "/tmp/deepsleep_no_such_socket_\(getpid()).sock",
                                                       appPath: nil, timeout: 2, launchIfNeeded: false))
        switch nobody.call(method: "status", params: .object([:])) {
        case .failure(let error):
            check("连不上应用时退出码 3", error.exitCode == 3)
        case .success:
            check("连不上应用时退出码 3", false)
        }
    }
}

private func acceptConnection(_ listener: Int32) throws -> Int32 {
    let fd = Darwin.accept(listener, nil, nil)
    guard fd >= 0 else { throw SocketError.connectFailed(String(cString: strerror(errno))) }
    return fd
}

private final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ControlRequest?
    var request: ControlRequest? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
    func record(_ request: ControlRequest) {
        lock.lock(); stored = request; lock.unlock()
    }
}
