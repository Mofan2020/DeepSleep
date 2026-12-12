//
//  NetworkToolCommand.swift
//  Deep Sleep
//
//  网络工具的命令构造与输出解析：Whois / DNS Lookup / Ping。
//
//  ## 为什么单独一层
//
//  这一层是**纯逻辑**，不启动任何进程：
//
//    - 输入先过校验，再生成 executable + arguments；
//    - executable 从 PATH 解析成绝对路径，找不到时返回明确的「不可用」；
//    - 解析器只吃字符串，保留原始输出、提取摘要。
//
//  执行（超时、取消、临时文件）在 `ExternalCommand` / `NetworkToolService` 里，
//  所以这一层能用固定样本做全量断言，不依赖公网、也不依赖本机装了什么工具。
//
//  ## 不经过 shell
//
//  用户输入永远只作为 `arguments` 数组里的一个元素，绝不拼进命令字符串。
//  校验里额外拒绝以 `-` 开头的目标：`ping -c 4 -n.example.com` 这种输入
//  就算不经过 shell，也会被工具自己当成选项 —— 那等于换了参数，不是查询。
//
//  ## 命令选择
//
//    - Whois：`whois <目标>`（macOS 自带，没有 -H 这类选项）；
//    - DNS：`dig +timeout=3 +tries=1 [@服务器] <类型> <域名>`；
//    - Ping：IPv4/域名用 `ping`，IPv6 字面量用 `ping6`，参数 `-n -c 4 <目标>`。
//
//  `-n` 是「数字输出」：不做反向解析，避免每个回应多一次 DNS 等待。
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - 种类

/// 网络工具的种类。
enum NetworkToolKind: String, Sendable, CaseIterable {
    case whois
    case dns
    case ping
}

/// DNS 查询记录类型。
enum DNSRecordType: String, Sendable, CaseIterable, Identifiable {
    case a = "A"
    case aaaa = "AAAA"
    case mx = "MX"
    case txt = "TXT"
    case ns = "NS"

    var id: String { rawValue }
}

// MARK: - 错误

/// 构造或解析网络工具命令时的错误。全部是「进程还没启动」阶段的问题。
enum NetworkToolError: Error, LocalizedError, CustomStringConvertible, Equatable {
    /// 输入为空。
    case emptyTarget
    /// 既不是域名也不是 IP。
    case invalidTarget(String)
    /// DNS 查询要求域名（不接受 IP 字面量）。
    case invalidHostname(String)
    /// DNS 服务器只接受 IP 字面量。
    case invalidDNSServer(String)
    /// 这台机器上找不到该命令。
    case commandNotFound(String)

    var description: String {
        switch self {
        case .emptyTarget:
            return L10n.t("请先填写要查询的目标。")
        case .invalidTarget(let value):
            return L10n.f("「{0}」不是合法的域名或 IP 地址。", value)
        case .invalidHostname(let value):
            return L10n.f("「{0}」不是合法的域名。", value)
        case .invalidDNSServer(let value):
            return L10n.f("「{0}」不是合法的 DNS 服务器地址，请填写 IP 地址。", value)
        case .commandNotFound(let tool):
            return L10n.f("这台机器上没有找到 {0} 命令，无法执行这项查询。", tool)
        }
    }

    /// 界面上显示的文案。
    ///
    /// 必须实现这个 —— 只实现 `CustomStringConvertible` 的话，
    /// `localizedDescription` 给的是系统那句没用的
    /// "The operation couldn't complete."。
    var errorDescription: String? { description }
}

// MARK: - 命令

/// 一条可执行的网络工具命令。
///
/// `executable` 一定是绝对路径；`arguments` 是纯数组，任何用户输入都是
/// 其中一个元素，不拼字符串。
struct NetworkToolCommand: Equatable, Sendable {
    let kind: NetworkToolKind
    let executable: String
    let arguments: [String]
    /// 硬超时（秒）。到点由 `ExternalCommand` 终止进程。
    let timeout: TimeInterval

    /// 界面上展示的命令预览。只用于显示，不用于执行。
    var preview: String {
        ([executable] + arguments).joined(separator: " ")
    }
}

// MARK: - 命令构造

enum NetworkToolCommandBuilder {

    /// 系统标准目录。GUI 应用从 Finder 启动时 PATH 往往只有
    /// `/usr/bin:/bin:/usr/sbin:/sbin`，这里作为兜底再补一遍。
    static let standardSearchPaths = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// Ping 默认发送的包数。
    static let defaultPingCount = 4

    /// dig 单次查询超时（秒）。配合 `+tries=1` 避免重试拖长等待。
    static let digQueryTimeoutSeconds = 3

    // MARK: PATH

    /// 解析搜索目录：先按环境变量 PATH 的顺序，再用系统标准目录补齐。
    static func searchPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        var paths: [String] = []
        if let raw = environment["PATH"] {
            for piece in raw.split(separator: ":") {
                let dir = String(piece)
                if !dir.isEmpty, !paths.contains(dir) { paths.append(dir) }
            }
        }
        for dir in standardSearchPaths where !paths.contains(dir) {
            paths.append(dir)
        }
        return paths
    }

    /// 在给定目录里找可执行文件，返回绝对路径。
    ///
    /// 只接受绝对目录：PATH 里的相对项（`.`、`bin`）会把「当前目录下的
    /// 同名文件」变成可执行对象，那是把执行路径交给别人。
    static func resolveExecutable(_ name: String, searchPaths: [String]) -> String? {
        let manager = FileManager.default
        for dir in searchPaths {
            guard dir.hasPrefix("/") else { continue }
            let candidate = (dir as NSString).appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: candidate, isDirectory: &isDirectory),
                  !isDirectory.boolValue,
                  manager.isExecutableFile(atPath: candidate) else { continue }
            return candidate
        }
        return nil
    }

    // MARK: 校验

    /// 去掉首尾空白。用户从浏览器复制域名时常带空格或换行。
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 域名或 IP 字面量。Whois 和 Ping 接受两种。
    static func isValidTarget(_ raw: String) -> Bool {
        let target = normalize(raw)
        guard !target.isEmpty else { return false }
        if isIPv4Address(target) || isIPv6Address(target) { return true }
        return isValidHostname(target)
    }

    /// 域名：标签用字母、数字、连字符、下划线，单标签 ≤ 63、总长 ≤ 253。
    ///
    /// 允许末尾点（FQDN 写法）；允许单标签（`localhost`、`com`）。
    /// 拒绝的内容里，最关键的是**首字符 `-`** —— 见文件头的说明。
    static func isValidHostname(_ raw: String) -> Bool {
        var host = normalize(raw)
        guard !host.isEmpty else { return false }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.count <= 253 else { return false }
        guard !host.hasPrefix("-") else { return false }

        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            for character in label {
                guard character.isASCII,
                      character.isLetter || character.isNumber
                        || character == "-" || character == "_" else { return false }
            }
        }
        return true
    }

    /// IPv4 字面量。
    static func isIPv4Address(_ raw: String) -> Bool {
        let text = normalize(raw)
        guard !text.isEmpty else { return false }
        var address = in_addr()
        return text.withCString { inet_pton(AF_INET, $0, &address) == 1 }
    }

    /// IPv6 字面量，允许带 zone（`fe80::1%en0`）。
    static func isIPv6Address(_ raw: String) -> Bool {
        var text = normalize(raw)
        guard text.contains(":") else { return false }
        if let percent = text.firstIndex(of: "%") {
            let zone = text[text.index(after: percent)...]
            guard !zone.isEmpty,
                  zone.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
                return false
            }
            text = String(text[..<percent])
        }
        var address = in6_addr()
        return text.withCString { inet_pton(AF_INET6, $0, &address) == 1 }
    }

    /// DNS 服务器：只接受 IP 字面量（`dig @1.1.1.1` / `dig @::1`）。
    ///
    /// 不接受主机名：那等于在解析 A 记录之前先解析一次服务器名，
    /// 两次解析用的是同一套 DNS，出错时用户根本分不清是哪一步坏的。
    static func isValidDNSServer(_ raw: String) -> Bool {
        let server = normalize(raw)
        return isIPv4Address(server) || isIPv6Address(server)
    }

    // MARK: 构造

    /// Whois 查询。
    static func whois(
        target rawTarget: String,
        searchPaths: [String] = NetworkToolCommandBuilder.searchPaths()
    ) -> Result<NetworkToolCommand, NetworkToolError> {
        let target = normalize(rawTarget)
        guard !target.isEmpty else { return .failure(.emptyTarget) }
        guard isValidTarget(target) else { return .failure(.invalidTarget(rawTarget)) }
        guard let executable = resolveExecutable("whois", searchPaths: searchPaths) else {
            return .failure(.commandNotFound("whois"))
        }
        return .success(NetworkToolCommand(kind: .whois,
                                           executable: executable,
                                           arguments: [target],
                                           timeout: 15))
    }

    /// DNS 查询。`server` 为空时用系统默认 DNS。
    static func dns(
        host rawHost: String,
        type: DNSRecordType,
        server rawServer: String? = nil,
        searchPaths: [String] = NetworkToolCommandBuilder.searchPaths()
    ) -> Result<NetworkToolCommand, NetworkToolError> {
        let host = normalize(rawHost)
        guard !host.isEmpty else { return .failure(.emptyTarget) }
        guard !isIPv4Address(host), !isIPv6Address(host) else {
            // DNS 查询要的是域名；对 IP 字面量查 A 记录没有意义。
            return .failure(.invalidHostname(rawHost))
        }
        guard isValidHostname(host) else { return .failure(.invalidHostname(rawHost)) }

        var arguments = ["+timeout=\(digQueryTimeoutSeconds)", "+tries=1"]
        if let rawServer {
            let server = normalize(rawServer)
            guard !server.isEmpty else { return .failure(.invalidDNSServer(rawServer)) }
            guard isValidDNSServer(server) else { return .failure(.invalidDNSServer(rawServer)) }
            arguments.append("@\(server)")
        }
        arguments.append(type.rawValue)
        arguments.append(host)

        guard let executable = resolveExecutable("dig", searchPaths: searchPaths) else {
            return .failure(.commandNotFound("dig"))
        }
        return .success(NetworkToolCommand(kind: .dns,
                                           executable: executable,
                                           arguments: arguments,
                                           timeout: 10))
    }

    /// Ping。IPv6 字面量自动改用 `ping6`。
    ///
    /// - Parameter count: 包数，夹在 1...20 之间。默认 4。
    static func ping(
        host rawHost: String,
        count: Int = NetworkToolCommandBuilder.defaultPingCount,
        searchPaths: [String] = NetworkToolCommandBuilder.searchPaths()
    ) -> Result<NetworkToolCommand, NetworkToolError> {
        let host = normalize(rawHost)
        guard !host.isEmpty else { return .failure(.emptyTarget) }
        guard isValidTarget(host) else { return .failure(.invalidTarget(rawHost)) }

        let packets = min(max(count, 1), 20)
        let tool = isIPv6Address(host) ? "ping6" : "ping"
        guard let executable = resolveExecutable(tool, searchPaths: searchPaths) else {
            return .failure(.commandNotFound(tool))
        }

        // 每个包间隔 1 秒，再留出建立连接与统计的余量。
        let timeout = Double(packets) * 1.2 + 3
        return .success(NetworkToolCommand(kind: .ping,
                                           executable: executable,
                                           arguments: ["-n", "-c", String(packets), host],
                                           timeout: timeout))
    }
}

// MARK: - 摘要

/// 摘要里的一行：标签 + 值。
struct NetworkToolSummaryField: Equatable, Sendable, Identifiable {
    let label: String
    let value: String

    var id: String { "\(label)\u{1F}\(value)" }
}

/// 从原始输出里提取出来的摘要。
///
/// `fields` 只放结构化的关键信息，原始输出由调用方完整保留、原样展示。
/// `note` 是一句话结论（NXDOMAIN、没有回应之类），没有就是 nil。
struct NetworkToolSummary: Equatable, Sendable {
    let fields: [NetworkToolSummaryField]
    let note: String?

    static let empty = NetworkToolSummary(fields: [], note: nil)
}

// MARK: - 输出解析

enum NetworkToolParser {

    /// 按命令种类选择解析器。原始输出不做任何改写。
    static func summary(for command: NetworkToolCommand, stdout: String) -> NetworkToolSummary {
        switch command.kind {
        case .whois: return parseWhois(stdout)
        case .dns:   return parseDNS(stdout)
        case .ping:  return parsePing(stdout)
        }
    }

    // MARK: Whois

    /// Whois 输出的字段名允许的字符集合。
    private static let whoisKeyScalars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789 -_"
    )

    /// 按行切分，先统一换行。
    ///
    /// **CRLF 在 Swift 里是一个 Character**（`"\r\n"` 是一个扩展字形簇），
    /// 直接 `split(separator: "\n")` 切不开 CRLF 文本 —— 整份输出会变成
    /// 一行。真实 whois 输出从 macOS 工具出来就是 CRLF，第一版解析器因此
    /// 把整份输出当成一个字段（value 里带着后面所有行），而界面上只表现为
    /// 「摘要少了一大半」。先归一化再切，测试里有 CRLF 样本。
    private static func lines(of text: String) -> [String] {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
    }

    /// 解析 Whois 输出。
    ///
    /// 不同注册局的格式差别很大（IANA 用小写 `domain:`，Verisign 用
    /// `Domain Name:`，RIPE 用 `%` 注释分隔），但共同点是**一行一个
    /// `键: 值`**。所以按「第一个冒号切分 + 键只允许字母数字空格下划线
    /// 连字符」来认字段，不写死任何具体键名，也不依赖哪家注册局的模板。
    static func parseWhois(_ output: String) -> NetworkToolSummary {
        var fields: [NetworkToolSummaryField] = []
        var seen = Set<String>()

        for rawLine in lines(of: output) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            // `%` / `#` 是各注册局的注释；`>>>` 是 ARIN 的提示行。
            guard !line.hasPrefix("%"), !line.hasPrefix("#"), !line.hasPrefix(">") else { continue }
            guard let colon = line.firstIndex(of: ":") else { continue }

            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty, key.count <= 40, !value.isEmpty else { continue }
            guard key.unicodeScalars.allSatisfy({ whoisKeyScalars.contains($0) }) else { continue }

            let pair = "\(key)\u{1F}\(value)"
            guard seen.insert(pair).inserted else { continue }
            fields.append(NetworkToolSummaryField(label: key, value: value))
            if fields.count >= 24 { break }
        }

        var note: String?
        let lowered = output.lowercased()
        if lowered.contains("no match for") || lowered.contains("not found")
            || lowered.contains("no entries found") {
            note = L10n.t("没有找到该域名或 IP 的记录。")
        }
        return NetworkToolSummary(fields: fields, note: note)
    }

    // MARK: DNS

    /// 解析 dig 输出。
    ///
    /// 结构是固定的：头部有 `status:`，答案在 `;; ANSWER SECTION:` 之后，
    /// 每条记录一行 `<名称> <TTL> <类> <类型> <数据>`。这里按**结构**解析
    /// （TTL 必须是数字、类必须是 IN/CH/HS、至少五个字段），不匹配任何
    /// 具体的英文句子。
    static func parseDNS(_ output: String) -> NetworkToolSummary {
        var fields: [NetworkToolSummaryField] = []
        var status: String?
        var server: String?
        var inAnswer = false
        var answers: [NetworkToolSummaryField] = []

        for rawLine in lines(of: output) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(";;") {
                if line.hasPrefix(";; ANSWER SECTION") {
                    inAnswer = true
                } else {
                    // 其他注释行（QUESTION / 下一个段落 / Query time）结束答案段。
                    inAnswer = false
                }
                if status == nil, let range = line.range(of: "status:") {
                    let rest = line[range.upperBound...]
                    let token = rest.split(separator: ",").first.map(String.init) ?? String(rest)
                    let trimmed = token.trimmingCharacters(in: .whitespaces)
                    if !trimmed.isEmpty { status = trimmed }
                }
                if server == nil, let range = line.range(of: "SERVER:") {
                    let rest = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                    if !rest.isEmpty { server = rest }
                }
                continue
            }
            guard inAnswer else { continue }
            guard let record = parseResourceRecord(line) else { continue }
            answers.append(record)
            if answers.count >= 32 { break }
        }

        if let status {
            fields.append(NetworkToolSummaryField(label: L10n.t("状态"), value: status))
        }
        if let server {
            fields.append(NetworkToolSummaryField(label: L10n.t("DNS 服务器"), value: server))
        }
        fields.append(contentsOf: answers)

        var note: String?
        if let status, status.uppercased() != "NOERROR" {
            if status.uppercased() == "NXDOMAIN" {
                note = L10n.t("域名不存在（NXDOMAIN）。")
            } else {
                note = L10n.f("DNS 查询返回 {0}。", status)
            }
        } else if answers.isEmpty, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            note = L10n.t("没有查询到记录。")
        }
        return NetworkToolSummary(fields: fields, note: note)
    }

    /// 一条资源记录：`<名称> <TTL> <类> <类型> <数据…>`。
    /// 数据部分可能带空格（TXT 的引号串、MX 的 `0 mail.example.com`），
    /// 所以只切前四段，剩下的原样拼回去。
    private static func parseResourceRecord(_ line: String) -> NetworkToolSummaryField? {
        let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard parts.count >= 5 else { return nil }
        guard Int(parts[1]) != nil else { return nil }
        let recordClass = parts[2].uppercased()
        guard ["IN", "CH", "HS"].contains(recordClass) else { return nil }
        let type = parts[3].uppercased()
        guard !type.isEmpty else { return nil }
        let rdata = parts.dropFirst(4).joined(separator: " ")
        guard !rdata.isEmpty else { return nil }
        return NetworkToolSummaryField(label: type, value: rdata)
    }

    // MARK: Ping

    /// 解析 ping / ping6 输出。
    ///
    /// 统计行与往返行都按**数字结构**解析（逗号分隔的位置、`=` 后面的
    /// `a/b/c/d` 四元组），不匹配整句英文。统计行缺失时退回数回应行，
    /// 这样即使系统把文案换了，摘要也还能给出收到几个回应。
    static func parsePing(_ output: String) -> NetworkToolSummary {
        var fields: [NetworkToolSummaryField] = []
        var note: String?

        var transmitted: Int?
        var received: Int?
        var lossPercent: String?

        if let stats = firstMatch(
            in: output,
            pattern: #"(\d+)\s+packets transmitted,\s*(\d+)\s+packets received,\s*([0-9.]+)%"#
        ) {
            transmitted = Int(stats[0])
            received = Int(stats[1])
            lossPercent = stats[2]
        } else {
            // 兜底：数回应行与超时行，不依赖统计行的文案。
            let lines = lines(of: output)
            let replies = lines.filter { $0.contains("icmp_seq") && $0.contains("time=") }.count
            let timeouts = lines.filter { $0.contains("icmp_seq") && $0.contains("timeout") }.count
            if replies + timeouts > 0 {
                transmitted = replies + timeouts
                received = replies
                lossPercent = String(format: "%.1f", Double(timeouts) / Double(replies + timeouts) * 100)
            }
        }

        if let transmitted {
            fields.append(NetworkToolSummaryField(label: L10n.t("已发送"), value: String(transmitted)))
        }
        if let received {
            fields.append(NetworkToolSummaryField(label: L10n.t("已接收"), value: String(received)))
        }
        if let lossPercent {
            fields.append(NetworkToolSummaryField(label: L10n.t("丢包率"), value: lossPercent + "%"))
        }

        // 往返行：`round-trip min/avg/max/stddev = 0.185/0.185/0.185/nan ms`，
        // ping6 写成 `std-dev`。只认 `=` 后面四个斜杠分隔的数值。
        if let rtt = firstMatch(
            in: output,
            pattern: #"round-trip min/avg/max/std-?dev\s*=\s*([0-9.]+)/([0-9.]+)/([0-9.]+)/([0-9a-zA-Z.]+)"#
        ) {
            let value = "\(rtt[0]) / \(rtt[1]) / \(rtt[2]) ms"
            fields.append(NetworkToolSummaryField(
                label: L10n.t("往返时间（最小 / 平均 / 最大）"),
                value: value))
        }

        if let received, received == 0, let transmitted, transmitted > 0 {
            note = L10n.t("没有收到任何回应。")
        }
        return NetworkToolSummary(fields: fields, note: note)
    }

    /// 返回正则第一个匹配里的捕获组（不含组 0）。
    private static func firstMatch(in text: String, pattern: String) -> [String]? {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = expression.firstMatch(in: text, range: range),
              match.numberOfRanges > 1 else { return nil }
        var groups: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let groupRange = Range(match.range(at: index), in: text) else { return nil }
            groups.append(String(text[groupRange]))
        }
        return groups
    }
}
