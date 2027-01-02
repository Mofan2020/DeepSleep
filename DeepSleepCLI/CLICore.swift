//
//  CLICore.swift
//  deepsleep
//
//  命令行的纯逻辑：全局选项解析、参数解析、人工命令映射到控制接口、
//  任意控制方法直通、输出格式化与帮助文本。不碰 socket、不碰应用状态，
//  单独编译就能用 scripts/test-cli.swift 验证。
//
//  设计：
//  - 常用操作有面向人的命令（status / hold / logs / devtools ...），
//    参数是位置参数与 `--kebab-case` 选项。
//  - 其余所有操作走控制接口的方法名直通（方法名与 MCP 工具清单一致），
//    选项名就是接口参数名（snake_case），按清单里的类型转换。
//  - `call <方法> key=value ...` 是最后兜底：值按 JSON 推断类型。
//  - 老的 `open -a "Deep Sleep" --args --status` 仍在 AppDelegate 里，
//    这里不替代它。
//

import Foundation

// MARK: - 错误

enum CLIError: Error, CustomStringConvertible {
    /// 参数或命令用法不对（退出码 2）。
    case usage(String)
    /// 连不上应用（退出码 3）。
    case connection(String)
    /// 应用返回了失败（退出码 1）。
    case remote(code: String, message: String)

    var description: String {
        switch self {
        case .usage(let message): return message
        case .connection(let message): return message
        case .remote(_, let message): return message
        }
    }

    var exitCode: Int32 {
        switch self {
        case .usage: return 2
        case .connection: return 3
        case .remote: return 1
        }
    }
}

// MARK: - 全局选项

struct CLIGlobals {
    var json = false
    var appPath: String?
    var timeout: TimeInterval = 240
    var launchIfNeeded = true
    var help = false
    var version = false

    /// 解析命令前面的全局选项；命令后面的 `--json` 也一并拿掉。
    static func parse(_ tokens: [String]) throws -> (globals: CLIGlobals, rest: [String]) {
        var globals = CLIGlobals()
        var rest: [String] = []
        var index = 0
        var leading = true
        while index < tokens.count {
            let token = tokens[index]
            if leading {
                switch token {
                case "--json":
                    globals.json = true
                    index += 1
                    continue
                case "--no-launch":
                    globals.launchIfNeeded = false
                    index += 1
                    continue
                case "--help", "-h":
                    globals.help = true
                    index += 1
                    continue
                case "--version", "-v":
                    globals.version = true
                    index += 1
                    continue
                case "--app":
                    guard index + 1 < tokens.count else {
                        throw CLIError.usage("--app 需要一个应用路径")
                    }
                    globals.appPath = tokens[index + 1]
                    index += 2
                    continue
                case "--timeout":
                    guard index + 1 < tokens.count, let value = Double(tokens[index + 1]) else {
                        throw CLIError.usage("--timeout 需要一个秒数")
                    }
                    globals.timeout = value
                    index += 2
                    continue
                default:
                    if token.hasPrefix("--app=") {
                        globals.appPath = String(token.dropFirst(6))
                        index += 1
                        continue
                    }
                    if token.hasPrefix("--timeout=") {
                        let raw = String(token.dropFirst(10))
                        guard let value = Double(raw) else {
                            throw CLIError.usage("--timeout 需要一个秒数")
                        }
                        globals.timeout = value
                        index += 1
                        continue
                    }
                    leading = false
                }
            }
            if token == "--json" {
                globals.json = true
                index += 1
                continue
            }
            if token == "--help" || token == "-h" {
                globals.help = true
                index += 1
                continue
            }
            rest.append(token)
            index += 1
        }
        return (globals, rest)
    }
}

// MARK: - 参数

/// 解析过的命令参数：位置参数、`--名字 值` / `--名字=值`、以及不带值的开关。
struct CLIArgs {
    var positional: [String] = []
    var values: [String: [String]] = [:]
    var bare: Set<String> = []

    init(_ tokens: [String]) {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if token.hasPrefix("--") && token.count > 2 {
                let body = String(token.dropFirst(2))
                if let equals = body.firstIndex(of: "=") {
                    let name = String(body[..<equals])
                    let value = String(body[body.index(after: equals)...])
                    values[name, default: []].append(value)
                    index += 1
                } else if index + 1 < tokens.count, !tokens[index + 1].hasPrefix("--") {
                    values[body, default: []].append(tokens[index + 1])
                    index += 2
                } else {
                    bare.insert(body)
                    index += 1
                }
            } else {
                positional.append(token)
                index += 1
            }
        }
    }

    func str(_ name: String) -> String? { values[name]?.last }
    func strs(_ name: String) -> [String] { values[name] ?? [] }
    func has(_ name: String) -> Bool { values[name] != nil || bare.contains(name) }
    func isOn(_ name: String) -> Bool {
        if bare.contains(name) { return true }
        guard let raw = str(name)?.lowercased() else { return false }
        return ["true", "1", "yes", "on"].contains(raw)
    }

    func int(_ name: String) throws -> Int? {
        guard let raw = str(name) else { return nil }
        guard let value = Int(raw) else {
            throw CLIError.usage("--\(name) 需要整数，收到「\(raw)」")
        }
        return value
    }

    func double(_ name: String) throws -> Double? {
        guard let raw = str(name) else { return nil }
        guard let value = Double(raw) else {
            throw CLIError.usage("--\(name) 需要数字，收到「\(raw)」")
        }
        return value
    }

    func require(_ index: Int, _ usage: String) throws -> String {
        guard index < positional.count else {
            throw CLIError.usage("缺少参数。用法：\(usage)")
        }
        return positional[index]
    }

    func optional(_ index: Int) -> String? {
        index < positional.count ? positional[index] : nil
    }
}

// MARK: - 值转换

enum CLIValueParser {

    static func bool(_ raw: String) -> Bool? {
        switch raw.lowercased() {
        case "true", "1", "yes", "on", "y": return true
        case "false", "0", "no", "off", "n": return false
        default: return nil
        }
    }

    /// 命令行值 → JSON 值。true/false、整数、小数、JSON 数组/对象按类型，
    /// 其余保持字符串。
    static func loose(_ raw: String) -> JSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let flag = bool(trimmed), trimmed.lowercased() == "true" || trimmed.lowercased() == "false" {
            return .bool(flag)
        }
        if let int = Int(trimmed) { return .number(Double(int)) }
        if trimmed.contains(".") || trimmed.contains("e") || trimmed.contains("E"),
           let double = Double(trimmed) { return .number(double) }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            if let data = trimmed.data(using: .utf8),
               let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
                return value
            }
        }
        return .string(raw)
    }

    /// 按控制清单里的参数类型转换一个或多个值。
    static func typed(values: [String], bare: Bool, param: ControlParam?) throws -> JSONValue {
        let type = param?.type ?? ""
        if type == "array" {
            let itemType = param?.itemsType ?? "string"
            var elements: [JSONValue] = []
            for raw in values {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("[") {
                    guard let data = trimmed.data(using: .utf8),
                          let array = try? JSONDecoder().decode(JSONValue.self, from: data),
                          case .array(let items) = array else {
                        throw CLIError.usage("--\(param?.name ?? "") 需要 JSON 数组或逗号分隔值")
                    }
                    elements.append(contentsOf: items)
                } else {
                    for part in trimmed.split(separator: ",") {
                        elements.append(single(String(part), type: itemType, name: param?.name ?? ""))
                    }
                }
            }
            return .array(elements)
        }
        if bare && (type == "boolean" || type.isEmpty) {
            return .bool(true)
        }
        guard let raw = values.last else {
            throw CLIError.usage("--\(param?.name ?? "参数") 需要一个值")
        }
        return single(raw, type: type, name: param?.name ?? "")
    }

    private static func single(_ raw: String, type: String, name: String) -> JSONValue {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        switch type {
        case "integer":
            return Int(trimmed).map { .number(Double($0)) } ?? .string(raw)
        case "number":
            return Double(trimmed).map { .number($0) } ?? .string(raw)
        case "boolean":
            return bool(trimmed).map { .bool($0) } ?? .string(raw)
        case "string":
            return .string(raw)
        case "object", "array":
            if let data = trimmed.data(using: .utf8),
               let value = try? JSONDecoder().decode(JSONValue.self, from: data) {
                return value
            }
            return .string(raw)
        default:
            return loose(raw)
        }
    }
}

// MARK: - 请求计划

struct CLIRequestPlan {
    let method: String
    let params: JSONValue
    /// 渲染用的分类；nil 表示按 method 渲染。
    var view: String?
}

enum CLIResolved {
    case control(CLIRequestPlan)
    case help(String?)
    case version
    case methods(filter: String?)
    case describe(String)
}

func cliPlan(_ method: String,
             _ pairs: [(String, JSONValue?)] = [],
             view: String? = nil) -> CLIRequestPlan {
    var object: [String: JSONValue] = [:]
    for (key, value) in pairs {
        if let value, !value.isNull { object[key] = value }
    }
    return CLIRequestPlan(method: method, params: .object(object), view: view)
}

// MARK: - 命令表

struct CLICommandSpec {
    let name: String
    let usage: String
    let summary: String
    let group: String
}

enum CLICommandTable {

    static let curated: [CLICommandSpec] = [
        // 唤醒与状态
        CLICommandSpec(name: "status", usage: "status",
                       summary: "显示当前状态摘要", group: "唤醒与状态"),
        CLICommandSpec(name: "hold", usage: "hold <kinds...> [--minutes N]",
                       summary: "保持清醒。类型：idle-system / display / system / disk-idle / all，可逗号分隔；--minutes 到点自动释放",
                       group: "唤醒与状态"),
        CLICommandSpec(name: "release", usage: "release",
                       summary: "释放全部保持", group: "唤醒与状态"),
        CLICommandSpec(name: "sleep", usage: "sleep",
                       summary: "立即进入睡眠", group: "唤醒与状态"),
        CLICommandSpec(name: "assertion", usage: "assertion <kind> <on|off>",
                       summary: "开关单项保持能力", group: "唤醒与状态"),
        CLICommandSpec(name: "sleep-disabled", usage: "sleep-disabled <on|off>",
                       summary: "完全禁止或恢复系统睡眠（需要完全控制）", group: "唤醒与状态"),
        CLICommandSpec(name: "countdown", usage: "countdown <分钟> | countdown cancel",
                       summary: "开始或取消倒计时睡眠", group: "唤醒与状态"),
        CLICommandSpec(name: "wake", usage: "wake in <分钟> | wake at <时间> [--note 备注] | wake repeat <时间> --weekdays mon,tue [--note 备注] | wake list | wake cancel <id>",
                       summary: "计划唤醒：一次 / 每周重复 / 列表 / 取消", group: "唤醒与状态"),
        CLICommandSpec(name: "server-mode", usage: "server-mode <on|off|status> | server-mode config [--idle-minutes N] [--detect kernelIdle|eventTap]",
                       summary: "服务器模式：永不睡眠 + 空闲后关屏锁屏", group: "唤醒与状态"),

        // 设置
        CLICommandSpec(name: "power", usage: "power get | power set <key> <value>",
                       summary: "读取或修改电源设置（sleep / displaysleep / disksleep 等）", group: "设置"),
        CLICommandSpec(name: "helper", usage: "helper status|install|uninstall|update-check|update",
                       summary: "特权助手状态与更新", group: "设置"),
        CLICommandSpec(name: "preferences", usage: "preferences get | preferences set key=value ...",
                       summary: "读取或修改偏好设置", group: "设置"),
        CLICommandSpec(name: "update", usage: "update status|check|install|discard | update settings key=value ...",
                       summary: "应用更新：状态 / 检查 / 安装 / 设置", group: "设置"),

        // 活动与日志
        CLICommandSpec(name: "external", usage: "external [status|scan|clear]",
                       summary: "外部活动：阻止休眠的进程、争夺电源控制的程序、电源设置改动", group: "活动与日志"),
        CLICommandSpec(name: "blockers", usage: "blockers",
                       summary: "列出当前阻止休眠的进程", group: "活动与日志"),
        CLICommandSpec(name: "rivals", usage: "rivals",
                       summary: "列出其他会修改电源设置的程序", group: "活动与日志"),
        CLICommandSpec(name: "changes", usage: "changes",
                       summary: "列出检测到的电源设置改动", group: "活动与日志"),
        CLICommandSpec(name: "logs", usage: "logs [--count N] [--errors] | logs clear",
                       summary: "读取或清空应用运行日志", group: "活动与日志"),

        // 监控与散热
        CLICommandSpec(name: "monitor", usage: "monitor [status] | monitor config | monitor set key=value ...",
                       summary: "系统监控快照与告警阈值", group: "监控与散热"),
        CLICommandSpec(name: "thermal", usage: "thermal",
                       summary: "温度快照", group: "监控与散热"),
        CLICommandSpec(name: "fan", usage: "fan status|refresh|accept-disclaimer | fan enable <on|off> | fan mode <automatic|fixed|rule> --fan N [--rpm N] [--min-temp C --max-temp C] [--target-fan N]",
                       summary: "风扇状态与控制", group: "监控与散热"),
        CLICommandSpec(name: "alerts", usage: "alerts list | alerts toggle <id> <on|off> | alerts remove <id>",
                       summary: "告警规则", group: "监控与散热"),
        CLICommandSpec(name: "automation", usage: "automation list|evaluate|toggle <id> <on|off>|remove <id>",
                       summary: "自动化规则", group: "监控与散热"),

        // 系统工具
        CLICommandSpec(name: "quick-quit", usage: "quick-quit [--dry-run] | quick-quit status|add <bundle-id> [name]|remove <bundle-id>|clear|candidates",
                       summary: "快速退出选定应用", group: "系统工具"),
        CLICommandSpec(name: "hang", usage: "hang get|check|ignore <pid>|force-quit <pid>|restart <pid> [--bundle-id ...] [--app-name ...]",
                       summary: "未响应应用检测与处理", group: "系统工具"),
        CLICommandSpec(name: "audio", usage: "audio [status] | audio on|off | audio menu-bar <on|off> | audio volume <key> <0-100> | audio mute <key>",
                       summary: "逐应用音量控制", group: "系统工具"),
        CLICommandSpec(name: "nice", usage: "nice [list [关键词]] | nice set <pid> <value>",
                       summary: "进程优先级查询与设置", group: "系统工具"),
        CLICommandSpec(name: "hosts", usage: "hosts read | editors | editors-set [--uids 501,502] [--names a,b] | write <文件> | write-content <内容>",
                       summary: "Hosts 读写与编辑白名单", group: "系统工具"),
        CLICommandSpec(name: "quarantine", usage: "quarantine scan <路径> [--no-recursive] [--no-hidden] | clear <路径> | clear-paths <路径...> | repair-app [路径]",
                       summary: "Quarantine 属性扫描与清除", group: "系统工具"),
        CLICommandSpec(name: "lsof", usage: "lsof listening | port <端口> | pid <pid> | path <路径>",
                       summary: "端口与文件占用查询", group: "系统工具"),
        CLICommandSpec(name: "chmod", usage: "chmod read <路径> | chmod apply <路径> <八进制或十进制 mode>",
                       summary: "文件权限读取与修改", group: "系统工具"),
        CLICommandSpec(name: "codesign", usage: "codesign identities | inspect <路径> | sign <路径> [--identity <id>] [--bundle]",
                       summary: "代码签名身份、检查与签名", group: "系统工具"),
        CLICommandSpec(name: "shellconfig", usage: "shellconfig files | read <名字> | write <名字> <内容> | restore <名字>",
                       summary: "Shell 配置读写", group: "系统工具"),
        CLICommandSpec(name: "diagnostics", usage: "diagnostics [--text] | diagnostics focus <症状>",
                       summary: "系统诊断报告与按症状排查", group: "系统工具"),
        CLICommandSpec(name: "wol", usage: "wol scan | wol send <MAC> [--broadcast 地址] [--port N]",
                       summary: "网络唤醒：扫描与发送魔术包", group: "系统工具"),
        CLICommandSpec(name: "scheduling", usage: "scheduling status|enable|disable|run|restore-baselines|interval <秒>",
                       summary: "智能进程调度", group: "系统工具"),
        CLICommandSpec(name: "plist", usage: "plist open <路径> | close | restore | set-top <key> <JSON 值> | update <路径> <JSON 值>",
                       summary: "Plist 编辑器操作", group: "系统工具"),
        CLICommandSpec(name: "upscale", usage: "upscale jobs | add <路径...> [--method M] [--factor N] [--output-directory 目录] | set-method <M> | cancel [id] | clear-finished | remove <id>",
                       summary: "图片超分队列", group: "系统工具"),
        CLICommandSpec(name: "keepalive", usage: "keepalive list | trigger <id> | toggle <id> <on|off> | remove <id> | restore-template <id>",
                       summary: "AI 保活任务", group: "系统工具"),
        CLICommandSpec(name: "hermes-web", usage: "hermes-web status|open|create-shortcut|remove-shortcut",
                       summary: "Hermes Web 面板", group: "系统工具"),

        // 开发者工具
        CLICommandSpec(name: "devtools", usage: "devtools status|installations|catalog|refresh-catalog|diagnostics|sites|databases | install <kind> <version> [--method M] | progress <kind> <version> | cancel <kind> <version> | start|stop|restart|state|uninstall <id> | log <id> [--max-bytes N] | build-log <kind> <version> | ports <port> | terminate-port <port> --confirm | settings get | settings set key=value ... | adminer install|start|stop | php-modules <id>",
                       summary: "开发者工具：软件包、服务、站点、数据库与诊断", group: "开发者工具"),
        CLICommandSpec(name: "deploy", usage: "deploy status|apps|records",
                       summary: "部署状态、可部署应用与记录", group: "开发者工具"),
        CLICommandSpec(name: "tunnel", usage: "tunnel status",
                       summary: "Cloudflare 内网穿透状态", group: "开发者工具"),
        CLICommandSpec(name: "certs", usage: "certs list",
                       summary: "证书中心列表", group: "开发者工具"),
        CLICommandSpec(name: "trustme", usage: "trustme status|refresh|authorize-all|check-folders|refresh-permissions",
                       summary: "TrustMe 系统信任", group: "开发者工具"),
        CLICommandSpec(name: "ddns", usage: "ddns status|sync-all|refresh-records",
                       summary: "DDNS 状态与同步", group: "开发者工具"),
        CLICommandSpec(name: "uptime", usage: "uptime status|pause|resume|probe <id>",
                       summary: "Mini Uptime 监控", group: "开发者工具"),
        CLICommandSpec(name: "network", usage: "network whois <目标> | dns <主机> [--type A] [--server 地址] | ping <主机> [--count N]",
                       summary: "网络工具：Whois / DNS / Ping", group: "开发者工具"),
        CLICommandSpec(name: "photo", usage: "photo status|scan|stop|resume",
                       summary: "照片管理", group: "开发者工具"),

        // 备份与维护
        CLICommandSpec(name: "backup", usage: "backup list | create [--categories a,b] | restore <文件名> | delete <文件名> | import <路径> | export <文件名> <目标路径>",
                       summary: "备份中心", group: "备份与维护"),
        CLICommandSpec(name: "uninstall", usage: "uninstall --confirm UNINSTALL",
                       summary: "卸载 Deep Sleep（会删除应用、配置与助手）", group: "备份与维护")
    ]

    static let builtins: [(name: String, usage: String, summary: String)] = [
        ("help", "help [命令或方法]", "显示帮助"),
        ("methods", "methods [关键词]", "列出全部控制方法"),
        ("describe", "describe <方法>", "显示某个控制方法的参数"),
        ("call", "call <方法> [key=value ...] [--params JSON]", "直接调用任意控制方法")
    ]

    static let byName: [String: CLICommandSpec] = {
        Dictionary(uniqueKeysWithValues: curated.map { ($0.name, $0) })
    }()

    static let names: Set<String> = Set(curated.map(\.name))
}

// MARK: - 解析到计划

enum CLIPlanBuilder {

    static func resolve(_ tokens: [String]) throws -> CLIResolved {
        guard let command = tokens.first else { return .help(nil) }
        let rest = Array(tokens.dropFirst())
        switch command {
        case "help", "-h":
            return .help(rest.first)
        case "version", "-v", "--version":
            return .version
        case "methods":
            let filter = rest.joined(separator: " ").trimmingCharacters(in: .whitespaces)
            return .methods(filter: filter.isEmpty ? nil : filter)
        case "describe":
            guard let method = rest.first else {
                throw CLIError.usage("describe 需要一个控制方法名。运行 `deepsleep methods` 查看全部方法。")
            }
            return .describe(method)
        case "call":
            return .control(try callPlan(rest))
        default:
            break
        }
        if CLICommandTable.names.contains(command) {
            return .control(try curatedPlan(command, CLIArgs(rest)))
        }
        if ControlCatalog.tool(named: command) != nil {
            return .control(try rawPlan(command, CLIArgs(rest)))
        }
        throw CLIError.usage("未知命令或控制方法：\(command)。\n运行 `deepsleep help` 查看命令，`deepsleep methods` 列出全部控制方法。")
    }

    // MARK: 任意方法直通

    /// 方法名直通：`deepsleep devtools_start --id <uuid>`。选项名就是控制接口的参数名，
    /// 按 MCP 工具清单里的类型转换。
    static func rawPlan(_ method: String, _ args: CLIArgs) throws -> CLIRequestPlan {
        guard let tool = ControlCatalog.tool(named: method) else {
            throw CLIError.usage("未知控制方法：\(method)")
        }
        if !args.positional.isEmpty {
            throw CLIError.usage("直通调用只接受 --参数 值 形式的选项，收到多余的位置参数：\(args.positional.joined(separator: " "))")
        }
        let params = try buildParams(for: tool, args: args)
        return CLIRequestPlan(method: method, params: params, view: nil)
    }

    private static func buildParams(for tool: ControlTool, args: CLIArgs) throws -> JSONValue {
        var out: [String: JSONValue] = [:]
        let paramMap = Dictionary(uniqueKeysWithValues: tool.params.map { ($0.name, $0) })

        // 必填参数检查。
        var missing: [String] = []
        for param in tool.params where param.required {
            if args.str(param.name) == nil && !args.bare.contains(param.name) && args.values[param.name] == nil {
                missing.append(param.name)
            }
        }
        if !missing.isEmpty {
            throw CLIError.usage("\(tool.name) 缺少必填参数：\(missing.map { "--\($0)" }.joined(separator: " "))\n用法：\(describeUsage(tool))")
        }

        // 声明过的参数按类型转换。
        for param in tool.params {
            let values = args.values[param.name]
            let isBare = args.bare.contains(param.name)
            guard values != nil || isBare else { continue }
            let value = try CLIValueParser.typed(values: values ?? [], bare: isBare, param: param)
            out[param.name] = value
        }

        // 清单里没有的参数也宽松接收（部分参数清单没列全，handler 会自己校验）。
        for (name, values) in args.values where paramMap[name] == nil {
            if values.count > 1 {
                out[name] = .array(values.map { CLIValueParser.loose($0) })
            } else {
                out[name] = CLIValueParser.loose(values.last ?? "")
            }
        }
        for name in args.bare where paramMap[name] == nil && out[name] == nil {
            out[name] = .bool(true)
        }
        return .object(out)
    }

    /// 通用直通：`call <方法> key=value ...`，值按 JSON 推断类型。
    static func callPlan(_ tokens: [String]) throws -> CLIRequestPlan {
        guard let method = tokens.first else {
            throw CLIError.usage("call 需要一个控制方法名，例如 `deepsleep call hold kinds=display minutes=30`")
        }
        guard ControlCatalog.tool(named: method) != nil else {
            throw CLIError.usage("未知控制方法：\(method)。运行 `deepsleep methods` 查看全部方法。")
        }
        let args = CLIArgs(Array(tokens.dropFirst()))
        if let json = args.str("params") {
            guard let data = json.data(using: .utf8),
                  let value = try? JSONDecoder().decode(JSONValue.self, from: data),
                  case .object = value else {
                throw CLIError.usage("--params 需要 JSON 对象，例如 '{\"kinds\":[\"display\"]}'")
            }
            return CLIRequestPlan(method: method, params: value, view: nil)
        }
        var out: [String: JSONValue] = [:]
        for token in args.positional {
            guard let equals = token.firstIndex(of: "=") else {
                throw CLIError.usage("位置参数要写成 key=value，收到「\(token)」")
            }
            let key = String(token[..<equals])
            let value = String(token[token.index(after: equals)...])
            out[key] = CLIValueParser.loose(value)
        }
        for (name, values) in args.values {
            if values.count > 1 {
                out[name] = .array(values.map { CLIValueParser.loose($0) })
            } else {
                out[name] = CLIValueParser.loose(values.last ?? "")
            }
        }
        for name in args.bare { out[name] = .bool(true) }
        return CLIRequestPlan(method: method, params: .object(out), view: nil)
    }

    // MARK: 人工命令

    /// 解析 on/off 这类开关词。
    private static func onOff(_ raw: String, command: String) throws -> Bool {
        if let value = CLIValueParser.bool(raw) { return value }
        throw CLIError.usage("\(command) 需要 on 或 off，收到「\(raw)」")
    }

    /// 把 key=value 或 --key value 收集成对象（值按 JSON 推断）。
    private static func looseParams(_ args: CLIArgs, usage: String) throws -> JSONValue {
        var out: [String: JSONValue] = [:]
        for token in args.positional {
            guard let equals = token.firstIndex(of: "=") else {
                throw CLIError.usage("参数要写成 key=value，收到「\(token)」。用法：\(usage)")
            }
            let key = String(token[..<equals])
            let value = String(token[token.index(after: equals)...])
            out[key] = CLIValueParser.loose(value)
        }
        for (key, values) in args.values {
            out[key] = values.count > 1
                ? .array(values.map { CLIValueParser.loose($0) })
                : CLIValueParser.loose(values.last ?? "")
        }
        for key in args.bare { out[key] = .bool(true) }
        return .object(out)
    }

    static func curatedPlan(_ command: String, _ args: CLIArgs) throws -> CLIRequestPlan {
        guard let spec = CLICommandTable.byName[command] else {
            throw CLIError.usage("未知命令：\(command)")
        }
        let usage = spec.usage

        switch command {
        // MARK: 唤醒与状态

        case "status":
            return cliPlan("status")

        case "hold":
            var kinds: [String] = []
            for raw in args.positional {
                kinds.append(contentsOf: raw.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces).lowercased()
                }.filter { !$0.isEmpty })
            }
            if kinds.isEmpty { kinds = ["idle-system"] }
            var pairs: [(String, JSONValue?)] = [
                ("kinds", .array(kinds.map { .string($0) }))
            ]
            if let minutes = try args.int("minutes") {
                pairs.append(("minutes", .number(Double(minutes))))
            }
            return cliPlan("hold", pairs)

        case "release":
            return cliPlan("release")

        case "sleep":
            return cliPlan("sleep_now")

        case "assertion":
            let kind = try args.require(0, usage)
            let state = try args.require(1, usage)
            return cliPlan("set_assertion", [
                ("kind", .string(kind)),
                ("enabled", .bool(try onOff(state, command: "assertion")))
            ])

        case "sleep-disabled":
            let state = try args.require(0, usage)
            return cliPlan("set_sleep_disabled", [
                ("enabled", .bool(try onOff(state, command: "sleep-disabled")))
            ])

        case "countdown":
            let first = try args.require(0, usage)
            if first == "cancel" { return cliPlan("countdown_cancel") }
            guard let minutes = Int(first) else {
                throw CLIError.usage("countdown 需要分钟数或 cancel，收到「\(first)」。用法：\(usage)")
            }
            return cliPlan("countdown_start", [("minutes", .number(Double(minutes)))])

        case "wake":
            let sub = try args.require(0, usage)
            switch sub {
            case "in":
                let raw = try args.require(1, usage)
                guard let minutes = Int(raw) else {
                    throw CLIError.usage("wake in 需要分钟数，收到「\(raw)」")
                }
                var pairs: [(String, JSONValue?)] = [("in_minutes", .number(Double(minutes)))]
                if let note = args.str("note") { pairs.append(("note", .string(note))) }
                return cliPlan("schedule_wake", pairs)
            case "at":
                let time = try args.require(1, usage)
                var pairs: [(String, JSONValue?)] = [("at", .string(time))]
                if let note = args.str("note") { pairs.append(("note", .string(note))) }
                return cliPlan("schedule_wake", pairs)
            case "repeat":
                let time = try args.require(1, usage)
                guard let rawDays = args.str("weekdays"), !rawDays.isEmpty else {
                    throw CLIError.usage("wake repeat 需要 --weekdays，例如 --weekdays mon,wed,fri（也可写数字，1=周日…7=周六）")
                }
                let digits = try rawDays.split(separator: ",").map { part -> JSONValue in
                    let token = part.trimmingCharacters(in: .whitespaces).lowercased()
                    if let day = weekdayNumber(token) { return .number(Double(day)) }
                    throw CLIError.usage("无法识别的星期：\(token)（可用 sun,mon,tue,wed,thu,fri,sat 或 1-7）")
                }
                var pairs: [(String, JSONValue?)] = [
                    ("time", .string(time)),
                    ("weekdays", .array(digits))
                ]
                if let note = args.str("note") { pairs.append(("note", .string(note))) }
                return cliPlan("schedule_wake_repeating", pairs)
            case "list":
                return cliPlan("wake_schedules_list")
            case "cancel":
                let id = try args.require(1, usage)
                return cliPlan("cancel_wake", [("id", .string(id))])
            default:
                throw CLIError.usage("wake 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "server-mode":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "on", "off":
                return cliPlan("server_mode", [
                    ("enabled", .bool(sub == "on"))
                ])
            case "status":
                return cliPlan("server_mode_config", [])
            case "config":
                var pairs: [(String, JSONValue?)] = []
                if let minutes = try args.int("idle-minutes") {
                    pairs.append(("idle_threshold_minutes", .number(Double(minutes))))
                }
                if let detect = args.str("detect") {
                    pairs.append(("idle_detection_mode", .string(detect)))
                }
                return cliPlan("server_mode_config", pairs)
            default:
                throw CLIError.usage("server-mode 不认识的子命令：\(sub)。用法：\(usage)")
            }

        // MARK: 设置

        case "power":
            let sub = args.optional(0) ?? "get"
            switch sub {
            case "get":
                return cliPlan("power_settings_get")
            case "set":
                let key = try args.require(1, usage)
                let value = try args.require(2, usage)
                return cliPlan("power_settings_set", [
                    ("key", .string(key)), ("value", .string(value))
                ])
            default:
                throw CLIError.usage("power 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "helper":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status", "refresh": return cliPlan("helper_refresh")
            case "install": return cliPlan("helper_install")
            case "uninstall": return cliPlan("helper_uninstall")
            case "update-check": return cliPlan("helper_update_check")
            case "update": return cliPlan("helper_update_now")
            default:
                throw CLIError.usage("helper 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "preferences":
            let sub = args.optional(0) ?? "get"
            switch sub {
            case "get": return cliPlan("preferences_get")
            case "set":
                let rest = CLIArgs(Array(args.positional.dropFirst()))
                var merged = rest
                merged.values.merge(args.values) { _, new in new }
                merged.bare.formUnion(args.bare)
                return CLIRequestPlan(method: "preferences_set",
                                      params: try looseParams(merged, usage: usage), view: nil)
            default:
                throw CLIError.usage("preferences 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "update":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("update_status")
            case "check": return cliPlan("update_check")
            case "install": return cliPlan("update_install")
            case "discard": return cliPlan("update_discard_prepared")
            case "settings":
                let rest = CLIArgs(Array(args.positional.dropFirst()))
                var merged = rest
                merged.values.merge(args.values) { _, new in new }
                merged.bare.formUnion(args.bare)
                return CLIRequestPlan(method: "update_settings_set",
                                      params: try looseParams(merged, usage: usage), view: nil)
            default:
                throw CLIError.usage("update 不认识的子命令：\(sub)。用法：\(usage)")
            }

        // MARK: 活动与日志

        case "external":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("external_activity_status")
            case "scan": return cliPlan("external_activity_scan")
            case "clear": return cliPlan("external_activity_clear_changes")
            default:
                throw CLIError.usage("external 不认识的子命令：\(sub)。用法：\(usage)")
            }
        case "blockers":
            return cliPlan("external_activity_status", view: "blockers")
        case "rivals":
            return cliPlan("external_activity_status", view: "rivals")
        case "changes":
            return cliPlan("external_activity_status", view: "changes")

        case "logs":
            if args.optional(0) == "clear" { return cliPlan("log_clear") }
            var pairs: [(String, JSONValue?)] = []
            if let count = try args.int("count") { pairs.append(("count", .number(Double(count)))) }
            if args.isOn("errors") { pairs.append(("errors_only", .bool(true))) }
            return cliPlan("log_read", pairs)

        // MARK: 监控与散热

        case "monitor":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("monitor_status")
            case "config": return cliPlan("monitor_config_get")
            case "set":
                let rest = CLIArgs(Array(args.positional.dropFirst()))
                var merged = rest
                merged.values.merge(args.values) { _, new in new }
                merged.bare.formUnion(args.bare)
                return CLIRequestPlan(method: "monitor_config_set",
                                      params: try looseParams(merged, usage: usage), view: nil)
            default:
                throw CLIError.usage("monitor 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "thermal":
            return cliPlan("thermal_status")

        case "fan":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("fan_status")
            case "refresh": return cliPlan("fan_refresh")
            case "accept-disclaimer": return cliPlan("fan_accept_disclaimer")
            case "enable":
                let state = try args.require(1, usage)
                return cliPlan("fan_set_enabled", [
                    ("enabled", .bool(try onOff(state, command: "fan enable")))
                ])
            case "mode":
                let mode = try args.require(1, usage)
                guard let fanIndex = try args.int("fan") else {
                    throw CLIError.usage("fan mode 需要 --fan <编号>。用法：\(usage)")
                }
                var pairs: [(String, JSONValue?)] = [
                    ("fan_index", .number(Double(fanIndex))),
                    ("mode", .string(mode))
                ]
                if let rpm = try args.int("rpm") { pairs.append(("rpm", .number(Double(rpm)))) }
                if let minTemp = try args.double("min-temp") { pairs.append(("min_temp_c", .number(minTemp))) }
                if let maxTemp = try args.double("max-temp") { pairs.append(("max_temp_c", .number(maxTemp))) }
                if let target = try args.int("target-fan") { pairs.append(("target_fan", .number(Double(target)))) }
                return cliPlan("fan_set_mode", pairs)
            default:
                throw CLIError.usage("fan 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "alerts":
            let sub = args.optional(0) ?? "list"
            switch sub {
            case "list": return cliPlan("alert_rules_list")
            case "toggle":
                let id = try args.require(1, usage)
                let state = try args.require(2, usage)
                return cliPlan("alert_rule_toggle", [
                    ("id", .string(id)),
                    ("enabled", .bool(try onOff(state, command: "alerts toggle")))
                ])
            case "remove":
                return cliPlan("alert_rule_remove", [("id", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("alerts 不认识的子命令：\(sub)。用法：\(usage)。新增与修改用 `deepsleep alert_rule_add ...` 或 `deepsleep alert_rule_update ...`。")
            }

        case "automation":
            let sub = args.optional(0) ?? "list"
            switch sub {
            case "list": return cliPlan("automation_rules_list")
            case "evaluate": return cliPlan("automation_evaluate")
            case "toggle":
                let id = try args.require(1, usage)
                let state = try args.require(2, usage)
                return cliPlan("automation_rule_toggle", [
                    ("id", .string(id)),
                    ("enabled", .bool(try onOff(state, command: "automation toggle")))
                ])
            case "remove":
                return cliPlan("automation_rule_remove", [("id", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("automation 不认识的子命令：\(sub)。用法：\(usage)。新增与修改用 `deepsleep automation_rule_add ...` 或 `deepsleep automation_rule_update ...`。")
            }

        // MARK: 系统工具

        case "quick-quit":
            let sub = args.optional(0)
            switch sub {
            case .none:
                return cliPlan("quick_quit_run", [("dry_run", .bool(args.isOn("dry-run")))])
            case "status": return cliPlan("quick_quit_status")
            case "add":
                let bundle = try args.require(1, usage)
                var pairs: [(String, JSONValue?)] = [("bundle_id", .string(bundle))]
                if let name = args.optional(2) { pairs.append(("name", .string(name))) }
                return cliPlan("quick_quit_target_add", pairs)
            case "remove":
                return cliPlan("quick_quit_target_remove", [("bundle_id", .string(try args.require(1, usage)))])
            case "clear": return cliPlan("quick_quit_targets_clear")
            case "candidates": return cliPlan("quick_quit_candidates")
            case "settings":
                let rest = CLIArgs(Array(args.positional.dropFirst()))
                var merged = rest
                merged.values.merge(args.values) { _, new in new }
                merged.bare.formUnion(args.bare)
                return CLIRequestPlan(method: "quick_quit_settings",
                                      params: try looseParams(merged, usage: usage), view: nil)
            case .some(let other):
                throw CLIError.usage("quick-quit 不认识的子命令：\(other)。用法：\(usage)")
            }

        case "hang":
            let sub = args.optional(0) ?? "get"
            switch sub {
            case "get": return cliPlan("hang_detection_get")
            case "set":
                let rest = CLIArgs(Array(args.positional.dropFirst()))
                var merged = rest
                merged.values.merge(args.values) { _, new in new }
                merged.bare.formUnion(args.bare)
                return CLIRequestPlan(method: "hang_detection_set",
                                      params: try looseParams(merged, usage: usage), view: nil)
            case "check": return cliPlan("hang_detection_check")
            case "ignore", "force-quit", "restart":
                let rawPid = try args.require(1, usage)
                guard let pid = Int(rawPid) else {
                    throw CLIError.usage("hang \(sub) 需要 pid，收到「\(rawPid)」")
                }
                var pairs: [(String, JSONValue?)] = [("pid", .number(Double(pid)))]
                if let bundle = args.str("bundle-id") { pairs.append(("bundle_id", .string(bundle))) }
                if let name = args.str("app-name") { pairs.append(("app_name", .string(name))) }
                let method: String
                switch sub {
                case "ignore": method = "hang_ignore"
                case "force-quit": method = "hang_force_quit"
                default: method = "hang_restart"
                }
                return cliPlan(method, pairs)
            default:
                throw CLIError.usage("hang 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "audio":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("audio_status")
            case "on", "off":
                return cliPlan("audio_set_enabled", [("enabled", .bool(sub == "on"))])
            case "menu-bar":
                let state = try args.require(1, usage)
                return cliPlan("audio_set_menu_bar", [
                    ("enabled", .bool(try onOff(state, command: "audio menu-bar")))
                ])
            case "volume":
                let key = try args.require(1, usage)
                let raw = try args.require(2, usage)
                guard let number = Double(raw) else {
                    throw CLIError.usage("audio volume 需要数字（0-1 或 0-100），收到「\(raw)」")
                }
                let normalized = number > 1 ? number / 100 : number
                return cliPlan("audio_set_volume", [
                    ("key", .string(key)), ("volume", .number(min(max(normalized, 0), 1)))
                ])
            case "mute", "toggle":
                let key = try args.require(1, usage)
                return cliPlan("audio_toggle_mute", [("key", .string(key))])
            default:
                throw CLIError.usage("audio 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "nice":
            let sub = args.optional(0) ?? "list"
            if sub == "set" {
                let rawPid = try args.require(1, usage)
                let rawValue = try args.require(2, usage)
                guard let pid = Int(rawPid), let value = Int(rawValue) else {
                    throw CLIError.usage("nice set 需要 <pid> <value>（[-20, 19]），例如 nice set 1234 5")
                }
                return cliPlan("nice_set", [
                    ("pid", .number(Double(pid))), ("value", .number(Double(value)))
                ])
            }
            // `nice` 或 `nice list [关键词]` 或 `nice 关键词`
            var pairs: [(String, JSONValue?)] = []
            var queryTokens: [String] = []
            if sub == "list" {
                queryTokens = Array(args.positional.dropFirst())
            } else {
                queryTokens = args.positional
            }
            if !queryTokens.isEmpty {
                pairs.append(("query", .string(queryTokens.joined(separator: " "))))
            }
            if let limit = try args.int("limit") { pairs.append(("limit", .number(Double(limit)))) }
            return cliPlan("nice_list", pairs)

        case "hosts":
            let sub = args.optional(0) ?? "read"
            switch sub {
            case "read": return cliPlan("hosts_read")
            case "editors": return cliPlan("hosts_editors_get")
            case "editors-set":
                var pairs: [(String, JSONValue?)] = []
                if let raw = args.str("uids") {
                    let uids = raw.split(separator: ",").compactMap { part -> JSONValue? in
                        guard let value = Int(part.trimmingCharacters(in: .whitespaces)) else { return nil }
                        return .number(Double(value))
                    }
                    pairs.append(("uids", .array(uids)))
                }
                if let raw = args.str("names") {
                    let names = raw.split(separator: ",").map {
                        JSONValue.string($0.trimmingCharacters(in: .whitespaces))
                    }
                    pairs.append(("usernames", .array(names)))
                }
                return cliPlan("hosts_editors_set", pairs)
            case "write":
                let path = try args.require(1, usage)
                guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
                    throw CLIError.usage("无法读取文件：\(path)")
                }
                return cliPlan("hosts_write", [("content", .string(content))])
            case "write-content":
                let content = try args.require(1, usage)
                return cliPlan("hosts_write", [("content", .string(content))])
            default:
                throw CLIError.usage("hosts 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "quarantine":
            let sub = args.optional(0) ?? "scan"
            let recursive = !args.isOn("no-recursive")
            let includeHidden = !args.isOn("no-hidden")
            switch sub {
            case "scan":
                let path = try args.require(1, usage)
                return cliPlan("quarantine_scan", [
                    ("path", .string(path)),
                    ("recursive", .bool(recursive)),
                    ("include_hidden", .bool(includeHidden))
                ])
            case "clear":
                let path = try args.require(1, usage)
                return cliPlan("quarantine_clear_all", [
                    ("path", .string(path)),
                    ("recursive", .bool(recursive)),
                    ("include_hidden", .bool(includeHidden))
                ])
            case "clear-paths":
                let paths = Array(args.positional.dropFirst())
                guard !paths.isEmpty else { throw CLIError.usage("quarantine clear-paths 需要至少一个路径") }
                return cliPlan("quarantine_clear_paths", [
                    ("paths", .array(paths.map { .string($0) }))
                ])
            case "repair-app":
                var pairs: [(String, JSONValue?)] = []
                if let path = args.optional(1) { pairs.append(("path", .string(path))) }
                return cliPlan("quarantine_repair_app", pairs)
            default:
                throw CLIError.usage("quarantine 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "lsof":
            let sub = args.optional(0) ?? "listening"
            switch sub {
            case "listening": return cliPlan("lsof_listening")
            case "port":
                let raw = try args.require(1, usage)
                guard let port = Int(raw) else { throw CLIError.usage("lsof port 需要端口号，收到「\(raw)」") }
                return cliPlan("lsof_port", [("port", .number(Double(port)))])
            case "pid":
                let raw = try args.require(1, usage)
                guard let pid = Int(raw) else { throw CLIError.usage("lsof pid 需要整数，收到「\(raw)」") }
                return cliPlan("lsof_pid", [("pid", .number(Double(pid)))])
            case "path":
                return cliPlan("lsof_path", [("path", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("lsof 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "chmod":
            let sub = args.optional(0) ?? "read"
            switch sub {
            case "read":
                return cliPlan("chmod_read", [("path", .string(try args.require(1, usage)))])
            case "apply":
                let path = try args.require(1, usage)
                let raw = try args.require(2, usage)
                // chmod 习惯写八进制（755 / 0644）；三位以上且每一位都是 0-7 时按八进制，
                // 其余（例如 493 = 0755 的十进制）按十进制。
                var resolved: Int?
                if raw.count >= 3, let octal = Int(raw, radix: 8) {
                    resolved = octal
                } else if let decimal = Int(raw) {
                    resolved = decimal
                }
                guard let mode = resolved, (0...0o7777).contains(mode) else {
                    throw CLIError.usage("chmod apply 的 mode 不合法：\(raw)（例如 755 或 0644）")
                }
                return cliPlan("chmod_apply", [
                    ("path", .string(path)), ("mode", .number(Double(mode)))
                ])
            default:
                throw CLIError.usage("chmod 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "codesign":
            let sub = args.optional(0) ?? "identities"
            switch sub {
            case "identities": return cliPlan("codesign_identities")
            case "inspect":
                return cliPlan("codesign_inspect", [("path", .string(try args.require(1, usage)))])
            case "sign":
                let path = try args.require(1, usage)
                var pairs: [(String, JSONValue?)] = [("path", .string(path))]
                if let identity = args.str("identity") { pairs.append(("identity", .string(identity))) }
                if let ts = args.str("timestamp") { pairs.append(("timestamp", .string(ts))) }
                if let e = args.str("entitlements-path") { pairs.append(("entitlements_path", .string(e))) }
                if let r = args.str("requirements-path") { pairs.append(("requirements_path", .string(r))) }
                if args.isOn("bundle") { pairs.append(("bundle", .bool(true))) }
                return cliPlan("codesign_sign", pairs)
            default:
                throw CLIError.usage("codesign 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "shellconfig":
            let sub = args.optional(0) ?? "files"
            switch sub {
            case "files": return cliPlan("shellconfig_files")
            case "read":
                return cliPlan("shellconfig_read", [("name", .string(try args.require(1, usage)))])
            case "write":
                return cliPlan("shellconfig_write", [
                    ("name", .string(try args.require(1, usage))),
                    ("content", .string(try args.require(2, usage)))
                ])
            case "restore":
                return cliPlan("shellconfig_restore_backup", [("name", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("shellconfig 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "diagnostics":
            let sub = args.optional(0) ?? "report"
            if sub == "focus" {
                return cliPlan("diagnostics_focus", [("symptom", .string(try args.require(1, usage)))])
            }
            return cliPlan("diagnostics_report", [("include_text", .bool(args.isOn("text")))])

        case "wol":
            let sub = args.optional(0) ?? "scan"
            switch sub {
            case "scan": return cliPlan("wol_scan")
            case "send":
                var pairs: [(String, JSONValue?)] = [
                    ("mac", .string(try args.require(1, usage)))
                ]
                if let broadcast = args.str("broadcast") { pairs.append(("broadcast", .string(broadcast))) }
                if let port = try args.int("port") { pairs.append(("port", .number(Double(port)))) }
                return cliPlan("wol_send", pairs)
            default:
                throw CLIError.usage("wol 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "scheduling":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("scheduling_status")
            case "enable": return cliPlan("scheduling_set_enabled", [("enabled", .bool(true))])
            case "disable": return cliPlan("scheduling_set_enabled", [("enabled", .bool(false))])
            case "run": return cliPlan("scheduling_run")
            case "restore-baselines": return cliPlan("scheduling_restore_baselines")
            case "interval":
                let raw = try args.require(1, usage)
                guard let seconds = Int(raw) else { throw CLIError.usage("scheduling interval 需要秒数，收到「\(raw)」") }
                return cliPlan("scheduling_set_interval", [("seconds", .number(Double(seconds)))])
            default:
                throw CLIError.usage("scheduling 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "plist":
            let sub = args.optional(0) ?? "open"
            switch sub {
            case "open":
                return cliPlan("plist_open", [("path", .string(try args.require(1, usage)))])
            case "close": return cliPlan("plist_close")
            case "restore": return cliPlan("plist_restore_backup")
            case "set-top":
                let key = try args.require(1, usage)
                let value = try args.require(2, usage)
                return cliPlan("plist_set_top_level_key", [
                    ("key", .string(key)), ("value", CLIValueParser.loose(value))
                ])
            case "update":
                let path = try args.require(1, usage)
                let value = try args.require(2, usage)
                return cliPlan("plist_update_value", [
                    ("path", .string(path)), ("value", CLIValueParser.loose(value))
                ])
            default:
                throw CLIError.usage("plist 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "upscale":
            let sub = args.optional(0) ?? "jobs"
            switch sub {
            case "jobs": return cliPlan("upscale_jobs")
            case "add":
                let paths = Array(args.positional.dropFirst())
                guard !paths.isEmpty else { throw CLIError.usage("upscale add 需要至少一个文件路径") }
                var pairs: [(String, JSONValue?)] = [("paths", .array(paths.map { .string($0) }))]
                if let method = args.str("method") { pairs.append(("method", .string(method))) }
                if let factor = try args.int("factor") { pairs.append(("factor", .number(Double(factor)))) }
                if let output = args.str("output-directory") { pairs.append(("output_directory", .string(output))) }
                return cliPlan("upscale_add", pairs)
            case "set-method":
                return cliPlan("upscale_set_method", [("method", .string(try args.require(1, usage)))])
            case "cancel":
                var pairs: [(String, JSONValue?)] = []
                if let id = args.optional(1) { pairs.append(("id", .string(id))) }
                return cliPlan("upscale_cancel", pairs)
            case "clear-finished": return cliPlan("upscale_clear_finished")
            case "remove":
                return cliPlan("upscale_remove", [("id", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("upscale 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "keepalive":
            let sub = args.optional(0) ?? "list"
            switch sub {
            case "list": return cliPlan("keepalive_tasks_list")
            case "trigger":
                return cliPlan("keepalive_task_trigger", [("id", .string(try args.require(1, usage)))])
            case "toggle":
                let id = try args.require(1, usage)
                let state = try args.require(2, usage)
                return cliPlan("keepalive_task_toggle", [
                    ("id", .string(id)), ("enabled", .bool(try onOff(state, command: "keepalive toggle")))
                ])
            case "remove":
                return cliPlan("keepalive_task_remove", [("id", .string(try args.require(1, usage)))])
            case "restore-template":
                return cliPlan("keepalive_task_restore_template", [("id", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("keepalive 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "hermes-web":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("hermes_web_status")
            case "open": return cliPlan("hermes_web_open")
            case "create-shortcut": return cliPlan("hermes_web_create_shortcut")
            case "remove-shortcut": return cliPlan("hermes_web_remove_shortcut")
            default:
                throw CLIError.usage("hermes-web 不认识的子命令：\(sub)。用法：\(usage)")
            }

        // MARK: 开发者工具

        case "devtools":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("devtools_status")
            case "installations": return cliPlan("devtools_installations")
            case "catalog": return cliPlan("devtools_catalog")
            case "refresh-catalog": return cliPlan("devtools_refresh_catalog")
            case "diagnostics": return cliPlan("devtools_run_diagnostics")
            case "sites": return cliPlan("devtools_sites")
            case "databases": return cliPlan("devtools_databases")
            case "refresh-shims": return cliPlan("devtools_refresh_shims")
            case "php-modules":
                return cliPlan("devtools_php_modules", [("id", .string(try args.require(1, usage)))])
            case "install":
                let kind = try args.require(1, usage)
                let version = try args.require(2, usage)
                var pairs: [(String, JSONValue?)] = [
                    ("kind", .string(kind)), ("version", .string(version))
                ]
                if let method = args.str("method") { pairs.append(("method", .string(method))) }
                if let route = args.str("route") { pairs.append(("preferred_route_url", .string(route))) }
                return cliPlan("devtools_install", pairs)
            case "progress":
                let kind = try args.require(1, usage)
                let version = try args.require(2, usage)
                return cliPlan("devtools_install_progress", [
                    ("kind", .string(kind)), ("version", .string(version))
                ])
            case "cancel":
                let kind = try args.require(1, usage)
                let version = try args.require(2, usage)
                return cliPlan("devtools_cancel_install", [
                    ("kind", .string(kind)), ("version", .string(version))
                ])
            case "start", "stop", "restart", "uninstall":
                let id = try args.require(1, usage)
                let method: String
                switch sub {
                case "start": method = "devtools_start"
                case "stop": method = "devtools_stop"
                case "restart": method = "devtools_restart"
                default: method = "devtools_uninstall"
                }
                return cliPlan(method, [("id", .string(id))])
            case "state":
                return cliPlan("devtools_service_state", [("id", .string(try args.require(1, usage)))])
            case "log":
                let id = try args.require(1, usage)
                var pairs: [(String, JSONValue?)] = [("id", .string(id))]
                if let maxBytes = try args.int("max-bytes") { pairs.append(("max_bytes", .number(Double(maxBytes)))) }
                return cliPlan("devtools_read_log", pairs)
            case "build-log":
                let kind = try args.require(1, usage)
                let version = try args.require(2, usage)
                var pairs: [(String, JSONValue?)] = [
                    ("kind", .string(kind)), ("version", .string(version))
                ]
                if let maxBytes = try args.int("max-bytes") { pairs.append(("max_bytes", .number(Double(maxBytes)))) }
                return cliPlan("devtools_build_log", pairs)
            case "ports":
                let raw = try args.require(1, usage)
                guard let port = Int(raw) else { throw CLIError.usage("devtools ports 需要端口号，收到「\(raw)」") }
                return cliPlan("devtools_port_occupants", [("port", .number(Double(port)))])
            case "terminate-port":
                let raw = try args.require(1, usage)
                guard let port = Int(raw) else { throw CLIError.usage("devtools terminate-port 需要端口号，收到「\(raw)」") }
                var pairs: [(String, JSONValue?)] = [("port", .number(Double(port)))]
                if args.isOn("confirm") { pairs.append(("confirm", .bool(true))) }
                return cliPlan("devtools_terminate_port_occupants", pairs)
            case "settings":
                let action = args.optional(1) ?? "get"
                if action == "get" { return cliPlan("devtools_settings_get") }
                if action == "set" {
                    let rest = CLIArgs(Array(args.positional.dropFirst(2)))
                    var merged = rest
                    merged.values.merge(args.values) { _, new in new }
                    merged.bare.formUnion(args.bare)
                    return CLIRequestPlan(method: "devtools_settings_set",
                                          params: try looseParams(merged, usage: usage), view: nil)
                }
                throw CLIError.usage("devtools settings 需要 get 或 set")
            case "adminer":
                let action = try args.require(1, usage)
                switch action {
                case "install": return cliPlan("devtools_adminer_install")
                case "start": return cliPlan("devtools_adminer_start")
                case "stop": return cliPlan("devtools_adminer_stop")
                default: throw CLIError.usage("devtools adminer 需要 install / start / stop")
                }
            case "site-delete":
                return cliPlan("devtools_site_delete", [("id", .string(try args.require(1, usage)))])
            case "site-tls":
                var pairs: [(String, JSONValue?)] = [("domain", .string(try args.require(1, usage)))]
                if let ca = args.str("ca") { pairs.append(("ca_id", .string(ca))) }
                return cliPlan("devtools_site_ensure_tls", pairs)
            default:
                throw CLIError.usage("devtools 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "deploy":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("deploy_status")
            case "apps": return cliPlan("deploy_apps")
            case "records": return cliPlan("deploy_records")
            default:
                throw CLIError.usage("deploy 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "tunnel":
            let sub = args.optional(0) ?? "status"
            if sub == "status" { return cliPlan("tunnel_status") }
            throw CLIError.usage("tunnel 目前只支持 status（其余操作请用 `deepsleep tunnel_…` 方法直通）")

        case "certs":
            let sub = args.optional(0) ?? "list"
            if sub == "list" { return cliPlan("certificates_list") }
            throw CLIError.usage("certs 目前只支持 list（其余操作请用 `deepsleep certificate_…` 方法直通）")

        case "trustme":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("trustme_status")
            case "refresh": return cliPlan("trustme_refresh")
            case "authorize-all": return cliPlan("trustme_authorize_all")
            case "check-folders": return cliPlan("trustme_check_folder_permissions")
            case "refresh-permissions": return cliPlan("trustme_refresh_permissions")
            default:
                throw CLIError.usage("trustme 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "ddns":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("ddns_status")
            case "sync-all": return cliPlan("ddns_sync_all")
            case "refresh-records": return cliPlan("ddns_refresh_records")
            default:
                throw CLIError.usage("ddns 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "uptime":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("uptime_status")
            case "pause": return cliPlan("uptime_pause")
            case "resume": return cliPlan("uptime_resume")
            case "probe":
                return cliPlan("uptime_probe_now", [("id", .string(try args.require(1, usage)))])
            default:
                throw CLIError.usage("uptime 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "network":
            let sub = try args.require(0, usage)
            switch sub {
            case "whois":
                return cliPlan("network_whois", [("target", .string(try args.require(1, usage)))])
            case "dns":
                var pairs: [(String, JSONValue?)] = [("host", .string(try args.require(1, usage)))]
                if let type = args.str("type") { pairs.append(("type", .string(type))) }
                if let server = args.str("server") { pairs.append(("server", .string(server))) }
                return cliPlan("network_dns", pairs)
            case "ping":
                var pairs: [(String, JSONValue?)] = [("host", .string(try args.require(1, usage)))]
                if let count = try args.int("count") { pairs.append(("count", .number(Double(count)))) }
                return cliPlan("network_ping", pairs)
            default:
                throw CLIError.usage("network 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "photo":
            let sub = args.optional(0) ?? "status"
            switch sub {
            case "status": return cliPlan("photo_status")
            case "scan": return cliPlan("photo_scan")
            case "stop": return cliPlan("photo_stop")
            case "resume": return cliPlan("photo_resume")
            default:
                throw CLIError.usage("photo 不认识的子命令：\(sub)。用法：\(usage)")
            }

        // MARK: 备份与维护

        case "backup":
            let sub = args.optional(0) ?? "list"
            switch sub {
            case "list": return cliPlan("backup_list")
            case "create":
                var pairs: [(String, JSONValue?)] = []
                if let raw = args.str("categories") {
                    pairs.append(("categories", .array(raw.split(separator: ",").map { .string(String($0)) })))
                }
                return cliPlan("backup_create", pairs)
            case "restore":
                return cliPlan("backup_restore", [("file_name", .string(try args.require(1, usage)))])
            case "delete":
                return cliPlan("backup_delete", [("file_name", .string(try args.require(1, usage)))])
            case "import":
                return cliPlan("backup_import", [("path", .string(try args.require(1, usage)))])
            case "export":
                return cliPlan("backup_export", [
                    ("file_name", .string(try args.require(1, usage))),
                    ("to", .string(try args.require(2, usage)))
                ])
            default:
                throw CLIError.usage("backup 不认识的子命令：\(sub)。用法：\(usage)")
            }

        case "uninstall":
            guard args.str("confirm") == "UNINSTALL" else {
                throw CLIError.usage("卸载会删除应用、配置与助手。确认执行请加 --confirm UNINSTALL")
            }
            return cliPlan("uninstall", [("confirm", .string("UNINSTALL"))])

        default:
            throw CLIError.usage("未知命令：\(command)")
        }
    }

    private static func weekdayNumber(_ token: String) -> Int? {
        switch token {
        case "sun", "sunday": return 1
        case "mon", "monday": return 2
        case "tue", "tues", "tuesday": return 3
        case "wed", "wednesday": return 4
        case "thu", "thur", "thursday": return 5
        case "fri", "friday": return 6
        case "sat", "saturday": return 7
        default:
            if let number = Int(token), (1...7).contains(number) { return number }
            return nil
        }
    }

    // MARK: 用法文本

    static func describeUsage(_ tool: ControlTool) -> String {
        var parts = ["deepsleep \(tool.name)"]
        for param in tool.params {
            let flag = "--\(param.name)"
            let type = param.type == "array" ? "[\(param.itemsType ?? "string")]" : param.type
            parts.append(param.required ? "\(flag) <\(type)…>" : "[\(flag) <\(type)>]")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: - JSON 输出

enum CLIJSON {

    static func escape(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    static func number(_ value: Double) -> String {
        if value.isFinite, value == value.rounded(), abs(value) < 1e15 {
            return String(Int(value))
        }
        return String(value)
    }

    static func compact(_ value: JSONValue) -> String {
        switch value {
        case .null: return "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let number): return self.number(number)
        case .string(let text): return escape(text)
        case .array(let items): return "[" + items.map(compact).joined(separator: ",") + "]"
        case .object(let object):
            let pairs = object.keys.sorted().map { "\"\($0)\":" + compact(object[$0] ?? .null) }
            return "{" + pairs.joined(separator: ",") + "}"
        }
    }

    static func pretty(_ value: JSONValue, indent: Int = 0) -> String {
        let pad = String(repeating: "  ", count: indent)
        let innerPad = String(repeating: "  ", count: indent + 1)
        switch value {
        case .null, .bool, .number, .string:
            return compact(value)
        case .array(let items):
            if items.isEmpty { return "[]" }
            let lines = items.map { innerPad + pretty($0, indent: indent + 1) }
            return "[\n" + lines.joined(separator: ",\n") + "\n" + pad + "]"
        case .object(let object):
            if object.isEmpty { return "{}" }
            let lines = object.keys.sorted().map { key in
                innerPad + "\"\(key)\": " + pretty(object[key] ?? .null, indent: indent + 1)
            }
            return "{\n" + lines.joined(separator: ",\n") + "\n" + pad + "}"
        }
    }
}

// MARK: - 输出渲染

enum CLIRenderer {

    static func render(plan: CLIRequestPlan, result: JSONValue, json: Bool) -> String {
        if json { return CLIJSON.compact(result) }
        let view = plan.view ?? plan.method
        if let custom = human(view: view, result: result) { return custom }
        return CLIJSON.pretty(result)
    }

    private static func text(_ value: JSONValue?, _ key: String) -> String? {
        value?[key]?.stringValue
    }

    private static func strings(_ value: JSONValue?, _ key: String) -> [String] {
        value?[key]?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    private static func int(_ value: JSONValue?, _ key: String) -> Int? {
        value?[key]?.intValue
    }

    private static func human(view: String, result: JSONValue) -> String? {
        switch view {
        case "status":
            return renderStatus(result)
        case "hold":
            return renderHold(result)
        case "release":
            return "已释放全部保持"
        case "sleep_now":
            return "已请求立即睡眠"
        case "set_assertion":
            let kind = text(result, "kind") ?? "?"
            return "保持项 \(kind)：" + (result["enabled"]?.boolValue == true ? "已开启" : "已关闭")
        case "set_sleep_disabled":
            return result["sleep_disabled"]?.boolValue == true ? "已完全禁止系统睡眠" : "已恢复系统睡眠"
        case "countdown_start":
            let minutes = int(result, "minutes") ?? 0
            let deadline = text(result, "countdown_deadline") ?? ""
            return "已开始倒计时：\(minutes) 分钟后睡眠（截止 \(deadline)）"
        case "countdown_cancel":
            return "已取消倒计时"
        case "server_mode":
            let on = result["enabled"]?.boolValue == true
            let phase = text(result, "phase") ?? ""
            return "服务器模式：" + (on ? "已开启" : "已关闭") + (phase.isEmpty ? "" : "（\(phase)）")
        case "log_read":
            return renderLogEntries(result)
        case "log_clear":
            return "已清空运行日志"
        case "hosts_read":
            if let content = text(result, "content") { return content }
            return nil
        case "shellconfig_read":
            if let content = text(result, "content") { return content }
            return nil
        case "blockers":
            return renderBlockers(result)
        case "rivals":
            return renderRivals(result)
        case "changes":
            return renderChanges(result)
        case "external_activity_status", "external_activity_scan", "external_activity_clear_changes":
            return renderExternal(result)
        case "quick_quit_run":
            var lines = [text(result, "summary") ?? ""]
            lines.append(contentsOf: strings(result, "details").map { "    " + $0 })
            return lines.joined(separator: "\n")
        default:
            return nil
        }
    }

    private static func renderStatus(_ result: JSONValue) -> String {
        var lines: [String] = []
        if let summary = text(result, "summary") { lines.append(summary) }
        let active = strings(result, "active_assertions")
        let manual = strings(result, "manual_assertions")
        let rule = strings(result, "rule_assertions")
        lines.append("生效保持项：" + (active.isEmpty ? "无" : active.joined(separator: ", ")))
        if !manual.isEmpty { lines.append("手动保持项：" + manual.joined(separator: ", ")) }
        if !rule.isEmpty { lines.append("规则维持：" + rule.joined(separator: ", ")) }
        if let phase = text(result, "server_mode_phase") { lines.append("服务器模式：" + phase) }
        if let deadline = text(result, "countdown_deadline") { lines.append("倒计时睡眠截止：" + deadline) }
        if let wake = text(result, "scheduled_wake") { lines.append("计划唤醒：" + wake) }
        if let helper = text(result, "helper") {
            lines.append("助手：" + helper)
        } else if let ready = result["helper_ready"]?.boolValue {
            lines.append("助手：" + (ready ? "就绪" : "未就绪"))
        }
        if let autoStart = result["auto_start"]?.boolValue {
            lines.append("开机自启：" + (autoStart ? "开" : "关"))
        }
        return lines.joined(separator: "\n")
    }

    private static func renderHold(_ result: JSONValue) -> String {
        var lines: [String] = []
        if result["sleep_disabled"]?.boolValue == true {
            lines.append("已完全禁止系统睡眠")
        }
        let applied = strings(result, "applied")
        let rejected = strings(result, "rejected")
        if !applied.isEmpty { lines.append("已生效：" + applied.joined(separator: ", ")) }
        if !rejected.isEmpty { lines.append("未生效：" + rejected.joined(separator: ", ") + "（需要完全控制或授权被拒绝）") }
        if lines.isEmpty { lines.append("完成") }
        return lines.joined(separator: "\n")
    }

    private static func renderLogEntries(_ result: JSONValue) -> String {
        let total = int(result, "total") ?? 0
        let entries = result["entries"]?.arrayValue ?? []
        if entries.isEmpty { return "暂无日志" }
        var lines: [String] = ["共 \(total) 条，显示 \(entries.count) 条"]
        if let path = text(result, "file_path") { lines.append("文件：\(path)") }
        for entry in entries.reversed() {
            let date = text(entry, "date") ?? ""
            let stamp = date.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
            let flag = entry["is_error"]?.boolValue == true ? "[错误] " : ""
            lines.append("\(stamp)  \(flag)\(text(entry, "text") ?? "")")
        }
        return lines.joined(separator: "\n")
    }

    private static func renderBlockers(_ result: JSONValue) -> String {
        let blockers = result["blockers"]?.arrayValue ?? []
        if blockers.isEmpty { return "当前没有任何进程在阻止休眠" }
        var lines: [String] = []
        for blocker in blockers {
            let name = text(blocker, "name") ?? "?"
            let pid = int(blocker, "pid") ?? 0
            let selfMark = blocker["is_self"]?.boolValue == true ? "（本应用）" : ""
            let scope = blocker["is_preventing_system_sleep"]?.boolValue == true ? "阻止系统睡眠" : "仅阻止屏幕睡眠"
            lines.append("\(name)\(selfMark)  pid=\(pid)  [\(scope)]")
            for assertion in blocker["assertions"]?.arrayValue ?? [] {
                let type = text(assertion, "type") ?? ""
                let reason = text(assertion, "reason") ?? ""
                lines.append("    \(type)" + (reason.isEmpty ? "" : " — \(reason)"))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func renderRivals(_ result: JSONValue) -> String {
        let rivals = result["rivals"]?.arrayValue ?? []
        if rivals.isEmpty { return "没有发现其他会修改电源设置的程序" }
        return rivals.map { rival in
            let name = text(rival, "name") ?? "?"
            let bundle = text(rival, "bundle_id") ?? ""
            let note = text(rival, "note") ?? ""
            return "\(name)（\(bundle)）—— \(note)"
        }.joined(separator: "\n")
    }

    private static func renderChanges(_ result: JSONValue) -> String {
        let changes = result["changes"]?.arrayValue ?? []
        if changes.isEmpty { return "尚未检测到电源设置被改动" }
        return changes.map { change in
            let date = text(change, "date") ?? ""
            let stamp = date.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
            let source = change["by_self"]?.boolValue == true ? "Deep Sleep" : "外部改动"
            let key = text(change, "key") ?? "?"
            let old = text(change, "old_value") ?? "（无）"
            let new = text(change, "new_value") ?? ""
            return "[\(stamp)] [\(source)] \(key)：\(old) → \(new)"
        }.joined(separator: "\n")
    }

    private static func renderExternal(_ result: JSONValue) -> String {
        var lines: [String] = []
        lines.append("== 谁在阻止休眠 ==")
        lines.append(renderBlockers(result))
        lines.append("")
        lines.append("== 可能争夺电源控制的程序 ==")
        lines.append(renderRivals(result))
        lines.append("")
        lines.append("== 电源设置的改动记录 ==")
        lines.append(renderChanges(result))
        return lines.joined(separator: "\n")
    }
}

// MARK: - 帮助文本

enum CLIUsage {

    static let version = "deepsleep 1.0.0"

    static func help(topic: String? = nil) -> String {
        if let topic {
            return helpFor(topic)
        }
        var lines: [String] = [
            "Deep Sleep 命令行工具",
            "",
            "用法：",
            "  deepsleep [全局选项] <命令> [参数...]",
            "  deepsleep [全局选项] <控制方法> [--参数 值 ...]",
            "  deepsleep [全局选项] call <控制方法> [key=value ...]",
            "",
            "全局选项：",
            "  --json         输出原始 JSON（单行、键按字典序）",
            "  --app <路径>   指定 Deep Sleep.app 的路径（默认从可执行文件位置推断）",
            "  --timeout <秒> 等待应用响应的超时时间（默认 240）",
            "  --no-launch    应用没运行时不要自动拉起",
            "  --help, -h     显示帮助",
            "  --version      显示版本",
            "",
            "内建命令："
        ]
        for item in CLICommandTable.builtins {
            lines.append("  " + pad(item.usage, 44) + item.summary)
        }
        lines.append("")
        lines.append("命令：")
        for group in orderedGroups() {
            lines.append("  \(group)")
            for spec in CLICommandTable.curated where spec.group == group {
                lines.append("    " + pad(spec.usage, 62) + spec.summary)
            }
        }
        lines.append("")
        lines.append("任意控制方法都可以直接调用（共 \(ControlCatalog.tools.count) 个）：")
        lines.append("  deepsleep methods [关键词]      列出方法")
        lines.append("  deepsleep describe <方法>       查看某个方法的参数")
        lines.append("  deepsleep <方法> --参数 值 ...  按 MCP 工具清单的类型转换参数")
        lines.append("  deepsleep call <方法> key=value 通用兜底，值按 JSON 推断类型")
        lines.append("")
        lines.append("示例：")
        lines.append("  deepsleep status")
        lines.append("  deepsleep hold display idle-system --minutes 90")
        lines.append("  deepsleep logs --count 30 --errors")
        lines.append("  deepsleep devtools start <id>")
        lines.append("  deepsleep call hold kinds=display minutes=30")
        lines.append("  deepsleep --json status | jq .active_assertions")
        return lines.joined(separator: "\n")
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        let display = text.unicodeScalars.reduce(0) { total, scalar in
            total + (scalar.value >= 0x1100 ? 2 : 1)
        }
        if display >= width { return text + "\n      " }
        return text + String(repeating: " ", count: width - display)
    }

    private static func orderedGroups() -> [String] {
        var order: [String] = []
        for spec in CLICommandTable.curated where !order.contains(spec.group) {
            order.append(spec.group)
        }
        return order
    }

    static func helpFor(_ topic: String) -> String {
        if let spec = CLICommandTable.byName[topic] {
            return "\(spec.usage)\n\n\(spec.summary)\n\n分组：\(spec.group)"
        }
        if let builtin = CLICommandTable.builtins.first(where: { $0.name == topic }) {
            return "\(builtin.usage)\n\n\(builtin.summary)"
        }
        if let tool = ControlCatalog.tool(named: topic) {
            return describe(tool)
        }
        return "没有找到命令或方法：\(topic)。运行 `deepsleep help` 查看全部命令。"
    }

    static func describe(_ tool: ControlTool) -> String {
        var lines: [String] = []
        lines.append("\(tool.name) —— \(tool.title)")
        lines.append(tool.description)
        lines.append("")
        lines.append("用法：\(CLIPlanBuilder.describeUsage(tool))")
        if tool.params.isEmpty {
            lines.append("参数：无")
        } else {
            lines.append("参数：")
            for param in tool.params {
                let type = param.type == "array" ? "[\(param.itemsType ?? "string")]" : param.type
                let required = param.required ? "必填" : "可选"
                lines.append("  --\(param.name) <\(type)>  \(required)  \(param.description)")
            }
        }
        lines.append("")
        lines.append("示例：deepsleep \(tool.name)"
                     + tool.params.filter(\.required).map { " --\($0.name) <\($0.type)>" }.joined())
        return lines.joined(separator: "\n")
    }

    static func methods(filter: String?, json: Bool) -> String {
        let keyword = (filter ?? "").lowercased()
        let matched = ControlCatalog.tools.filter { tool in
            keyword.isEmpty
                || tool.name.lowercased().contains(keyword)
                || tool.title.lowercased().contains(keyword)
        }
        if json {
            let array: [JSONValue] = matched.map { tool in
                .object([
                    "name": .string(tool.name),
                    "title": .string(tool.title),
                    "params": .array(tool.params.map { param in
                        .object([
                            "name": .string(param.name),
                            "type": .string(param.type),
                            "required": .bool(param.required)
                        ])
                    })
                ])
            }
            return CLIJSON.compact(.array(array))
        }
        if matched.isEmpty { return "没有匹配的控制方法：\(filter ?? "")" }
        return matched.map { tool in
            let params = tool.params.map { param in
                "--\(param.name)\(param.required ? "" : "?")"
            }.joined(separator: " ")
            return "\(tool.name)\t\(tool.title)" + (params.isEmpty ? "" : "\t\(params)")
        }.joined(separator: "\n")
    }
}
