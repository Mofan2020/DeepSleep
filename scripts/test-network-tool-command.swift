//
//  test-network-tool-command.swift
//  DeepSleep
//
//  网络工具的命令构造与输出解析自测。测的是真实源码
//  `DeepSleep/Core/NetworkToolCommand.swift`，不启动任何进程、不连公网。
//
//  为什么这层要单独测：
//
//    - 参数数组构造错了，执行层只会忠实地跑错命令。比如把用户输入拼进
//      一个参数、或者漏了 `-n`，界面上看起来都是「查询失败」，看不出是
//      构造的问题；
//    - 解析器写错是**静默错误**：摘要少一行、状态读错，原始输出还在，
//      用户不会发现摘要漏了东西；
//    - 命令缺失必须走「明确的不可用」，不能等执行时抛系统错误。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation

@main
struct NetworkToolCommandTests {

    static func main() {
        var failures = 0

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

        // MARK: - PATH 解析

        print("\n== PATH 解析 ==")

        let merged = NetworkToolCommandBuilder.searchPaths(environment: ["PATH": "/opt/homebrew/bin:/usr/bin"])
        checkEqual("环境 PATH 排在最前", Array(merged.prefix(2)), ["/opt/homebrew/bin", "/usr/bin"])
        check("系统标准目录被补齐", merged.contains("/sbin") && merged.contains("/usr/sbin"))
        check("目录不重复", Set(merged).count == merged.count, "\(merged.count) 项")

        let emptyPATH = NetworkToolCommandBuilder.searchPaths(environment: [:])
        checkEqual("没有环境 PATH 时用标准目录", emptyPATH, NetworkToolCommandBuilder.standardSearchPaths)

        // 临时目录里造一个可执行文件和一个不可执行文件。
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepsleep-networktool-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }

        let executableFile = sandbox.appendingPathComponent("whois")
        FileManager.default.createFile(atPath: executableFile.path, contents: Data("#!/bin/sh\n".utf8))
        try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: executableFile.path)
        checkEqual("从给定目录解析出绝对路径",
                   NetworkToolCommandBuilder.resolveExecutable("whois", searchPaths: [sandbox.path]),
                   executableFile.path)

        let plainFile = sandbox.appendingPathComponent("dig")
        FileManager.default.createFile(atPath: plainFile.path, contents: Data("not executable".utf8))
        try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                               ofItemAtPath: plainFile.path)
        check("不可执行的文件不会被选中",
              NetworkToolCommandBuilder.resolveExecutable("dig", searchPaths: [sandbox.path]) == nil)

        check("不存在的命令返回 nil",
              NetworkToolCommandBuilder.resolveExecutable("no-such-tool-xyz", searchPaths: [sandbox.path]) == nil)

        // 相对目录一律忽略：PATH 里的「.」会把当前目录下的同名文件变成可执行对象。
        check("相对搜索目录被忽略",
              NetworkToolCommandBuilder.resolveExecutable("whois", searchPaths: ["."]) == nil)

        // 本机真实工具（macOS 自带 whois / dig / ping / ping6）。
        for tool in ["whois", "dig", "ping", "ping6"] {
            let resolved = NetworkToolCommandBuilder.resolveExecutable(
                tool, searchPaths: NetworkToolCommandBuilder.searchPaths())
            check("本机存在 \(tool)", resolved != nil && resolved!.hasPrefix("/"),
                  resolved ?? "未找到")
        }

        // MARK: - Whois 构造

        print("\n== Whois 构造 ==")

        let whoisResult = NetworkToolCommandBuilder.whois(target: "  example.com ")
        switch whoisResult {
        case .failure(let error):
            check("whois 构造成功", false, error.description)
        case .success(let command):
            checkEqual("whois 的种类", command.kind, .whois)
            checkEqual("whois 的参数只有目标一个元素（首尾空白已去掉）",
                       command.arguments, ["example.com"])
            check("whois 的 executable 是绝对路径", command.executable.hasPrefix("/"), command.executable)
            check("whois 的超时大于 0", command.timeout > 0, "\(command.timeout)")
            check("命令预览包含可执行路径与目标",
                  command.preview.contains(command.executable) && command.preview.contains("example.com"),
                  command.preview)
        }

        // MARK: - 目标校验

        print("\n== 目标校验 ==")

        let invalidTargets = [
            "",
            "   ",
            "-n",
            "-example.com",
            "example .com",
            "exa;mple.com",
            "example.com && echo hacked",
            "example.com\nrm -rf /",
            "http://example.com",
            "a/b.com",
            "..",
            "example..com",
            ".example.com",
            "-",
            String(repeating: "a", count: 254)
        ]
        for target in invalidTargets {
            check("拒绝目标「\(target.prefix(30))」",
                  !NetworkToolCommandBuilder.isValidTarget(target),
                  target)
        }

        let validTargets = [
            "example.com",
            "sub.example.co.uk",
            "localhost",
            "example.com.",
            "_dmarc.example.com",
            "192.168.1.1",
            "0.0.0.0",
            "255.255.255.255",
            "::1",
            "fe80::1%en0",
            "2001:db8::1"
        ]
        for target in validTargets {
            check("接受目标「\(target)」",
                  NetworkToolCommandBuilder.isValidTarget(target),
                  target)
        }

        check("单标签超长被拒", !NetworkToolCommandBuilder.isValidHostname(String(repeating: "a", count: 64)))
        check("非 ASCII 域名被拒", !NetworkToolCommandBuilder.isValidHostname("例子.中国"))
        check("IPv4 识别", NetworkToolCommandBuilder.isIPv4Address("10.0.0.1"))
        check("IPv4 越界被识别为假", !NetworkToolCommandBuilder.isIPv4Address("10.0.0.256"))
        check("IPv6 识别", NetworkToolCommandBuilder.isIPv6Address("2001:db8::1"))
        check("IPv6 zone 识别", NetworkToolCommandBuilder.isIPv6Address("fe80::1%en0"))
        check("空 zone 被拒", !NetworkToolCommandBuilder.isIPv6Address("fe80::1%"))

        // 空输入与非法输入给不同的错误。
        if case .failure(let error) = NetworkToolCommandBuilder.whois(target: "  ") {
            checkEqual("空目标错误", error, .emptyTarget)
        } else {
            check("空目标应当失败", false)
        }
        if case .failure(let error) = NetworkToolCommandBuilder.whois(target: "-n") {
            if case .invalidTarget = error {
                check("非法目标错误带原文", error.description.contains("-n"), error.description)
            } else {
                check("非法目标错误类型", false, error.description)
            }
        } else {
            check("非法目标应当失败", false)
        }

        // MARK: - DNS 构造

        print("\n== DNS 构造 ==")

        for type in DNSRecordType.allCases {
            switch NetworkToolCommandBuilder.dns(host: "example.com", type: type) {
            case .failure(let error):
                check("dns \(type.rawValue) 构造成功", false, error.description)
            case .success(let command):
                checkEqual("dns \(type.rawValue) 的种类", command.kind, .dns)
                check("dns \(type.rawValue) 参数含记录类型",
                      command.arguments.contains(type.rawValue), "\(command.arguments)")
                checkEqual("dns \(type.rawValue) 目标排在最后", command.arguments.last, "example.com")
                check("dns \(type.rawValue) 带 +timeout 与 +tries",
                      command.arguments.contains("+timeout=\(NetworkToolCommandBuilder.digQueryTimeoutSeconds)")
                        && command.arguments.contains("+tries=1"),
                      "\(command.arguments)")
            }
        }

        switch NetworkToolCommandBuilder.dns(host: "example.com", type: .a, server: " 1.1.1.1 ") {
        case .failure(let error):
            check("指定 DNS 服务器构造成功", false, error.description)
        case .success(let command):
            check("指定 DNS 服务器写成 @1.1.1.1",
                  command.arguments.contains("@1.1.1.1"), "\(command.arguments)")
        }

        switch NetworkToolCommandBuilder.dns(host: "example.com", type: .aaaa, server: "::1") {
        case .failure(let error):
            check("IPv6 DNS 服务器构造成功", false, error.description)
        case .success(let command):
            check("IPv6 DNS 服务器写成 @::1",
                  command.arguments.contains("@::1"), "\(command.arguments)")
        }

        for server in ["dns.example.com", "1.1.1.1; rm -rf /", "  ", "localhost"] {
            switch NetworkToolCommandBuilder.dns(host: "example.com", type: .a, server: server) {
            case .failure(let error):
                if case .invalidDNSServer = error {
                    check("拒绝 DNS 服务器「\(server)」", true)
                } else {
                    check("DNS 服务器错误类型「\(server)」", false, error.description)
                }
            case .success:
                check("应当拒绝 DNS 服务器「\(server)」", false)
            }
        }

        switch NetworkToolCommandBuilder.dns(host: "1.2.3.4", type: .a) {
        case .failure(let error):
            if case .invalidHostname = error {
                check("DNS 查询拒绝 IP 字面量", true)
            } else {
                check("DNS 查询 IP 的错误类型", false, error.description)
            }
        case .success:
            check("DNS 查询应当拒绝 IP 字面量", false)
        }

        switch NetworkToolCommandBuilder.dns(host: "", type: .a) {
        case .failure(let error):
            checkEqual("DNS 空目标", error, .emptyTarget)
        case .success:
            check("DNS 空目标应当失败", false)
        }

        // MARK: - Ping 构造

        print("\n== Ping 构造 ==")

        switch NetworkToolCommandBuilder.ping(host: "example.com") {
        case .failure(let error):
            check("ping 构造成功", false, error.description)
        case .success(let command):
            checkEqual("ping 的种类", command.kind, .ping)
            checkEqual("ping 默认 4 包", command.arguments, ["-n", "-c", "4", "example.com"])
            check("ping 的 executable 是 ping", command.executable.hasSuffix("/ping"), command.executable)
            check("ping 的超时覆盖 4 个包", command.timeout > 4, "\(command.timeout)")
        }

        switch NetworkToolCommandBuilder.ping(host: "::1") {
        case .failure(let error):
            check("IPv6 ping 构造成功", false, error.description)
        case .success(let command):
            check("IPv6 用 ping6", command.executable.hasSuffix("/ping6"), command.executable)
            checkEqual("IPv6 参数", command.arguments, ["-n", "-c", "4", "::1"])
        }

        switch NetworkToolCommandBuilder.ping(host: "127.0.0.1", count: 0) {
        case .failure(let error):
            check("包数下限构造成功", false, error.description)
        case .success(let command):
            check("包数 0 被夹到 1", command.arguments.contains("1"), "\(command.arguments)")
        }

        switch NetworkToolCommandBuilder.ping(host: "127.0.0.1", count: 99) {
        case .failure(let error):
            check("包数上限构造成功", false, error.description)
        case .success(let command):
            check("包数 99 被夹到 20", command.arguments.contains("20"), "\(command.arguments)")
        }

        // MARK: - 命令缺失

        print("\n== 命令缺失 ==")

        let bogusPaths = ["/definitely/not/a/real/directory"]

        switch NetworkToolCommandBuilder.whois(target: "example.com", searchPaths: bogusPaths) {
        case .failure(let error):
            checkEqual("whois 缺失返回 commandNotFound", error, .commandNotFound("whois"))
            check("whois 缺失文案说明找不到命令",
                  error.description.contains("whois") && !error.description.isEmpty,
                  error.description)
        case .success:
            check("whois 缺失应当失败", false)
        }

        switch NetworkToolCommandBuilder.dns(host: "example.com", type: .a, searchPaths: bogusPaths) {
        case .failure(let error):
            checkEqual("dig 缺失返回 commandNotFound", error, .commandNotFound("dig"))
        case .success:
            check("dig 缺失应当失败", false)
        }

        switch NetworkToolCommandBuilder.ping(host: "example.com", searchPaths: bogusPaths) {
        case .failure(let error):
            checkEqual("ping 缺失返回 commandNotFound", error, .commandNotFound("ping"))
        case .success:
            check("ping 缺失应当失败", false)
        }

        switch NetworkToolCommandBuilder.ping(host: "::1", searchPaths: bogusPaths) {
        case .failure(let error):
            checkEqual("ping6 缺失返回 commandNotFound", error, .commandNotFound("ping6"))
        case .success:
            check("ping6 缺失应当失败", false)
        }

        // MARK: - 不经 shell

        print("\n== 不经 shell ==")

        // 「不拼字符串」的判据：可执行文件是绝对路径、用户输入原样成为一个参数、
        // 参数里没有任何空白拼接。三项都对，说明输入没有机会变成第二个命令。
        let shellProbe = "example.com;rm -rf /"
        switch NetworkToolCommandBuilder.whois(target: shellProbe) {
        case .success:
            check("注入型输入应当被校验拦下", false)
        case .failure(let error):
            if case .invalidTarget = error {
                check("注入型输入被目标校验拒绝", true)
            } else {
                check("注入型输入的错误类型", false, error.description)
            }
        }

        if case .success(let command) = NetworkToolCommandBuilder.whois(target: "example.com") {
            checkEqual("目标在参数里只出现一次",
                       command.arguments.filter { $0 == "example.com" }.count, 1)
            check("参数里没有空白拼接",
                  command.arguments.allSatisfy { !$0.contains(" ") },
                  "\(command.arguments)")
        } else {
            check("whois 构造应当成功", false)
        }

        // MARK: - Whois 解析

        print("\n== Whois 解析 ==")

        let ianaSample = """
        % IANA WHOIS server
        % for more information on IANA, visit http://www.iana.org
        % This query returned 1 object

        domain:       EXAMPLE.COM

        organisation: Internet Assigned Numbers Authority

        created:      1992-01-01
        source:       IANA
        """

        let iana = NetworkToolParser.parseWhois(ianaSample)
        checkEqual("IANA 样本摘要条数", iana.fields.count, 4)
        check("IANA 样本取到 domain",
              iana.fields.contains(NetworkToolSummaryField(label: "domain", value: "EXAMPLE.COM")),
              "\(iana.fields)")
        check("IANA 样本取到 organisation",
              iana.fields.contains { $0.label == "organisation" && $0.value.contains("Internet Assigned") })
        check("IANA 样本没有 note", iana.note == nil, iana.note ?? "")

        let verisignSample = """
        Domain Name: EXAMPLE.COM
        Registry Domain ID: 2336799_DOMAIN_COM-VRSN
        Registrar WHOIS Server: whois.iana.org
        Registrar URL: http://res-dom.iana.org
        Updated Date: 2025-08-14T07:02:01Z
        Creation Date: 1995-08-14T04:00:00Z
        Registry Expiry Date: 2026-08-13T04:00:00Z
        Registrar: RESERVED-Internet Assigned Numbers Authority
        Name Server: A.IANA-SERVERS.NET
        Name Server: B.IANA-SERVERS.NET
        DNSSEC: signedDelegation
        """
        let verisign = NetworkToolParser.parseWhois(verisignSample)
        check("Verisign 样本取到 Registrar",
              verisign.fields.contains { $0.label == "Registrar" && $0.value.contains("Internet Assigned") })
        checkEqual("Verisign 样本保留两条 Name Server",
                   verisign.fields.filter { $0.label == "Name Server" }.count, 2)
        check("Verisign 样本保留 Expiry 字段",
              verisign.fields.contains { $0.label == "Registry Expiry Date" })

        let noMatch = NetworkToolParser.parseWhois("No match for \"NOTEXIST.COM\".\n>>> Last update of whois database: 2026-01-01T00:00:00Z <<<")
        check("查不到时给出 note", noMatch.note != nil, noMatch.note ?? "")
        checkEqual("查不到时不产生字段", noMatch.fields.count, 0)

        let emptyWhois = NetworkToolParser.parseWhois("")
        checkEqual("空输出没有字段", emptyWhois.fields.count, 0)
        check("空输出没有 note", emptyWhois.note == nil)

        // MARK: - DNS 解析

        print("\n== DNS 解析 ==")

        let digASample = """
        ; <<>> DiG 9.10.6 <<>> +timeout=2 +tries=1 A example.com
        ;; global options: +cmd
        ;; Got answer:
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 27613
        ;; flags: qr rd ra; QUERY: 1, ANSWER: 2, AUTHORITY: 0, ADDITIONAL: 1

        ;; OPT PSEUDOSECTION:
        ; EDNS: version: 0, flags:; udp: 1232
        ;; QUESTION SECTION:
        ;example.com.\t\t\tIN\tA

        ;; ANSWER SECTION:
        example.com.\t\t299\tIN\tA\t104.20.23.154
        example.com.\t\t299\tIN\tA\t172.66.147.243

        ;; Query time: 249 msec
        ;; SERVER: 8.8.8.8#53(8.8.8.8)
        ;; WHEN: Sat Dec 12 12:19:10 CST 2026
        ;; MSG SIZE  rcvd: 72
        """

        let dnsA = NetworkToolParser.parseDNS(digASample)
        check("A 记录样本取到状态",
              dnsA.fields.contains(NetworkToolSummaryField(label: "状态", value: "NOERROR")),
              "\(dnsA.fields)")
        check("A 记录样本取到服务器",
              dnsA.fields.contains { $0.label == "DNS 服务器" && $0.value.contains("8.8.8.8") })
        checkEqual("A 记录样本取到两条 A",
                   dnsA.fields.filter { $0.label == "A" }.map(\.value),
                   ["104.20.23.154", "172.66.147.243"])
        check("A 记录样本没有 note", dnsA.note == nil, dnsA.note ?? "")

        let digMXSample = """
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1
        ;; ANSWER SECTION:
        example.com.\t\t3600\tIN\tMX\t0 .
        example.com.\t\t3600\tIN\tMX\t10 mail.example.com.
        """
        let dnsMX = NetworkToolParser.parseDNS(digMXSample)
        checkEqual("MX 记录取到两条",
                   dnsMX.fields.filter { $0.label == "MX" }.map(\.value),
                   ["0 .", "10 mail.example.com."])

        let digTXTSample = """
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1
        ;; ANSWER SECTION:
        example.com.\t\t300\tIN\tTXT\t"v=spf1 -all"
        example.com.\t\t300\tIN\tTXT\t"some words with spaces"
        """
        let dnsTXT = NetworkToolParser.parseDNS(digTXTSample)
        checkEqual("TXT 记录带空格完整保留",
                   dnsTXT.fields.filter { $0.label == "TXT" }.map(\.value),
                   ["\"v=spf1 -all\"", "\"some words with spaces\""])

        let digNXDOMAINSample = """
        ; <<>> DiG 9.10.6 <<>> A nope.invalid
        ;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 2
        ;; QUESTION SECTION:
        ;nope.invalid.\t\t\tIN\tA
        ;; AUTHORITY SECTION:
        invalid.\t\t900\tIN\tSOA\ta.root-servers.net. nstld.verisign-grs.com. 1 1800 900 604800 86400
        """
        let dnsNX = NetworkToolParser.parseDNS(digNXDOMAINSample)
        check("NXDOMAIN 给出 note", dnsNX.note != nil, dnsNX.note ?? "")
        check("NXDOMAIN 的 note 提到 NXDOMAIN",
              dnsNX.note?.contains("NXDOMAIN") == true, dnsNX.note ?? "")
        checkEqual("AUTHORITY 段不算答案",
                   dnsNX.fields.filter { $0.label == "SOA" }.count, 0)
        check("NXDOMAIN 状态字段",
              dnsNX.fields.contains(NetworkToolSummaryField(label: "状态", value: "NXDOMAIN")))

        let digNoAnswerSample = """
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 3
        ;; QUESTION SECTION:
        ;example.com.\t\t\tIN\tMX
        ;; AUTHORITY SECTION:
        example.com.\t\t3600\tIN\tSOA\ta.iana-servers.net. nstld.verisign-grs.com. 1 1800 900 604800 86400
        """
        let dnsNoAnswer = NetworkToolParser.parseDNS(digNoAnswerSample)
        check("没有答案时给出 note", dnsNoAnswer.note != nil, dnsNoAnswer.note ?? "")
        checkEqual("没有答案时不产生记录字段",
                   dnsNoAnswer.fields.filter { ["A", "AAAA", "MX", "TXT", "NS"].contains($0.label) }.count, 0)

        let emptyDNS = NetworkToolParser.parseDNS("")
        checkEqual("空 DNS 输出没有字段", emptyDNS.fields.count, 0)
        check("空 DNS 输出没有 note", emptyDNS.note == nil)

        // MARK: - Ping 解析

        print("\n== Ping 解析 ==")

        let pingIPv4Sample = """
        PING 127.0.0.1 (127.0.0.1): 56 data bytes
        64 bytes from 127.0.0.1: icmp_seq=0 ttl=64 time=0.185 ms
        64 bytes from 127.0.0.1: icmp_seq=1 ttl=64 time=0.150 ms
        64 bytes from 127.0.0.1: icmp_seq=2 ttl=64 time=0.170 ms
        64 bytes from 127.0.0.1: icmp_seq=3 ttl=64 time=0.160 ms

        --- 127.0.0.1 ping statistics ---
        4 packets transmitted, 4 packets received, 0.0% packet loss
        round-trip min/avg/max/stddev = 0.150/0.166/0.185/0.014 ms
        """

        let ping4 = NetworkToolParser.parsePing(pingIPv4Sample)
        check("IPv4 样本取到已发送",
              ping4.fields.contains(NetworkToolSummaryField(label: "已发送", value: "4")),
              "\(ping4.fields)")
        check("IPv4 样本取到已接收",
              ping4.fields.contains(NetworkToolSummaryField(label: "已接收", value: "4")))
        check("IPv4 样本取到丢包率",
              ping4.fields.contains(NetworkToolSummaryField(label: "丢包率", value: "0.0%")))
        check("IPv4 样本取到往返时间",
              ping4.fields.contains { $0.label.contains("往返时间") && $0.value == "0.150 / 0.166 / 0.185 ms" },
              "\(ping4.fields)")
        check("IPv4 样本没有 note", ping4.note == nil, ping4.note ?? "")

        let pingIPv6Sample = """
        PING6(56=40+8+8 bytes) ::1 --> ::1
        16 bytes from ::1, icmp_seq=0 hlim=64 time=0.141 ms
        16 bytes from ::1, icmp_seq=1 hlim=64 time=0.132 ms

        --- ::1 ping6 statistics ---
        2 packets transmitted, 2 packets received, 0.0% packet loss
        round-trip min/avg/max/std-dev = 0.132/0.136/0.141/nan ms
        """

        let ping6 = NetworkToolParser.parsePing(pingIPv6Sample)
        check("IPv6 样本取到往返时间（std-dev 写法）",
              ping6.fields.contains { $0.label.contains("往返时间") && $0.value.hasPrefix("0.132 / 0.136") },
              "\(ping6.fields)")

        let pingLostSample = """
        PING 192.0.2.1 (192.0.2.1): 56 data bytes
        Request timeout for icmp_seq 0
        Request timeout for icmp_seq 1

        --- 192.0.2.1 ping statistics ---
        2 packets transmitted, 0 packets received, 100.0% packet loss
        """

        let pingLost = NetworkToolParser.parsePing(pingLostSample)
        check("全部丢包时给出 note", pingLost.note != nil, pingLost.note ?? "")
        check("全部丢包时已接收为 0",
              pingLost.fields.contains(NetworkToolSummaryField(label: "已接收", value: "0")))
        check("全部丢包时没有往返字段",
              !pingLost.fields.contains { $0.label.contains("往返时间") })

        // 统计行缺失（不依赖英文统计文案的兜底路径）。
        let pingFallbackSample = """
        PING 10.0.0.1 (10.0.0.1): 56 data bytes
        64 bytes from 10.0.0.1: icmp_seq=0 ttl=64 time=1.0 ms
        Request timeout for icmp_seq 1
        64 bytes from 10.0.0.1: icmp_seq=2 ttl=64 time=2.0 ms
        """
        let pingFallback = NetworkToolParser.parsePing(pingFallbackSample)
        check("没有统计行时按回应行计数",
              pingFallback.fields.contains(NetworkToolSummaryField(label: "已接收", value: "2")),
              "\(pingFallback.fields)")
        check("没有统计行时按超时行计数发送数",
              pingFallback.fields.contains(NetworkToolSummaryField(label: "已发送", value: "3")))

        let emptyPing = NetworkToolParser.parsePing("")
        checkEqual("空 ping 输出没有字段", emptyPing.fields.count, 0)
        check("空 ping 输出没有 note", emptyPing.note == nil)

        // MARK: - CRLF

        print("\n== CRLF 换行 ==")

        // Swift 里 "\r\n" 是一个 Character，直接按 "\n" 切行切不开 CRLF 文本。
        // 真实 whois 输出就是 CRLF，第一版解析器把整份输出当成了一个字段。
        let crlfWhois = "domain:       EXAMPLE.COM\r\norganisation: Internet Assigned Numbers Authority\r\ncreated:      1992-01-01\r\n\r\n"
        let crlfWhoisSummary = NetworkToolParser.parseWhois(crlfWhois)
        checkEqual("CRLF whois 按行解析出三条", crlfWhoisSummary.fields.count, 3)
        checkEqual("CRLF whois 的 domain 值", crlfWhoisSummary.fields.first?.value ?? "", "EXAMPLE.COM")
        check("CRLF whois 的值里没有回车",
              crlfWhoisSummary.fields.allSatisfy { !$0.value.contains("\r") },
              "\(crlfWhoisSummary.fields)")

        let crlfDig = ";; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\r\n;; ANSWER SECTION:\r\nexample.com.\t\t300\tIN\tA\t1.2.3.4\r\n"
        let crlfDigSummary = NetworkToolParser.parseDNS(crlfDig)
        check("CRLF dig 取到 A 记录",
              crlfDigSummary.fields.contains(NetworkToolSummaryField(label: "A", value: "1.2.3.4")),
              "\(crlfDigSummary.fields)")

        let crlfPing = "PING 127.0.0.1 (127.0.0.1): 56 data bytes\r\n64 bytes from 127.0.0.1: icmp_seq=0 ttl=64 time=0.1 ms\r\n\r\n--- 127.0.0.1 ping statistics ---\r\n1 packets transmitted, 1 packets received, 0.0% packet loss\r\n"
        let crlfPingSummary = NetworkToolParser.parsePing(crlfPing)
        check("CRLF ping 取到已接收",
              crlfPingSummary.fields.contains(NetworkToolSummaryField(label: "已接收", value: "1")),
              "\(crlfPingSummary.fields)")

        // MARK: - 分发

        print("\n== 按命令种类分发 ==")

        if case .success(let whoisCommand) = NetworkToolCommandBuilder.whois(target: "example.com") {
            let summary = NetworkToolParser.summary(for: whoisCommand, stdout: ianaSample)
            checkEqual("whois 命令走 whois 解析器", summary.fields.count, 4)
        }
        if case .success(let dnsCommand) = NetworkToolCommandBuilder.dns(host: "example.com", type: .a) {
            let summary = NetworkToolParser.summary(for: dnsCommand, stdout: digASample)
            check("dns 命令走 DNS 解析器",
                  summary.fields.contains(NetworkToolSummaryField(label: "状态", value: "NOERROR")))
        }
        if case .success(let pingCommand) = NetworkToolCommandBuilder.ping(host: "127.0.0.1") {
            let summary = NetworkToolParser.summary(for: pingCommand, stdout: pingIPv4Sample)
            check("ping 命令走 ping 解析器",
                  summary.fields.contains(NetworkToolSummaryField(label: "已发送", value: "4")))
        }

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
