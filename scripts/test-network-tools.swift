//
//  test-network-tools.swift
//  DeepSleep
//
//  网络工具执行服务的自测：参数转交、失败映射、取消、命令缺失。
//  测的是真实源码 `DeepSleep/Core/NetworkToolService.swift`。
//
//  ## 测什么
//
//    - 假执行器：命令参数有没有原样转交（executable / arguments / timeout）；
//    - 校验在启动前：不合格输入不能调用执行器一次；
//    - 命令缺失：走 unavailable，不启动进程；
//    - 失败映射：launchFailure / timedOut / 非零退出码 / 正常结束；
//    - 取消：真取消（Task 取消）与「执行器不理会取消」两种都映射成 cancelled。
//
//  最后一段用**本机回环地址**跑真实的 ping / ping6（不连公网），
//  验证真实进程的解析、取消与退出。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation

@main
struct NetworkToolServiceTests {

    /// 假执行器记下的一次调用。
    struct RecordedCall: Equatable {
        let executable: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    /// 线程安全的调用记录器。
    final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [RecordedCall] = []

        func record(executable: String, arguments: [String], timeout: TimeInterval) {
            lock.lock()
            storage.append(RecordedCall(executable: executable, arguments: arguments, timeout: timeout))
            lock.unlock()
        }

        var calls: [RecordedCall] {
            lock.lock(); defer { lock.unlock() }
            return storage
        }

        var count: Int { calls.count }
        var last: RecordedCall? { calls.last }
    }

    static func main() async {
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

        /// 造一个「固定返回结果、记录参数」的服务。
        func fakeService(result: ExternalCommandResult,
                         recorder: Recorder,
                         searchPaths: [String] = NetworkToolCommandBuilder.searchPaths()) -> NetworkToolService {
            NetworkToolService(searchPaths: searchPaths, executor: { executable, arguments, timeout in
                recorder.record(executable: executable, arguments: arguments, timeout: timeout)
                return result
            })
        }

        // MARK: - 参数转交

        print("\n== 参数转交 ==")

        let whoisSample = """
        Domain Name: EXAMPLE.COM
        Registrar: Test Registrar
        Name Server: A.IANA-SERVERS.NET
        """
        let whoisRecorder = Recorder()
        let whoisService = fakeService(result: ExternalCommandResult(status: 0, stdout: whoisSample),
                                       recorder: whoisRecorder)
        let whois = await whoisService.runWhois(target: "  example.com ")
        checkEqual("whois 正常结束", whois.status, .succeeded)
        checkEqual("whois 执行器只调用一次", whoisRecorder.count, 1)
        checkEqual("whois 参数只含目标", whoisRecorder.last?.arguments ?? [], ["example.com"])
        check("whois executable 是绝对路径",
              whoisRecorder.last?.executable.hasPrefix("/") == true,
              whoisRecorder.last?.executable ?? "")
        checkEqual("whois 超时按命令带走", whoisRecorder.last?.timeout ?? 0, 15)
        check("whois 摘要取到 Registrar",
              whois.summary?.fields.contains { $0.label == "Registrar" } == true,
              "\(whois.summary?.fields ?? [])")
        checkEqual("whois 原始输出完整保留", whois.rawStdout, whoisSample)
        checkEqual("whois 结果带上命令", whois.command?.kind, .whois)

        let digSample = """
        ;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1
        ;; ANSWER SECTION:
        example.com.\t\t3600\tIN\tMX\t10 mail.example.com.
        """
        let dnsRecorder = Recorder()
        let dnsService = fakeService(result: ExternalCommandResult(status: 0, stdout: digSample),
                                     recorder: dnsRecorder)
        let dns = await dnsService.runDNS(host: "example.com", type: .mx, server: "1.1.1.1")
        checkEqual("DNS 正常结束", dns.status, .succeeded)
        checkEqual("DNS 参数原样转交", dnsRecorder.last?.arguments ?? [],
                   ["+timeout=\(NetworkToolCommandBuilder.digQueryTimeoutSeconds)",
                    "+tries=1", "@1.1.1.1", "MX", "example.com"])
        check("DNS 摘要取到 MX",
              dns.summary?.fields.contains { $0.label == "MX" && $0.value == "10 mail.example.com." } == true,
              "\(dns.summary?.fields ?? [])")
        checkEqual("DNS 结果带上命令", dns.command?.kind, .dns)

        let pingRecorder = Recorder()
        let pingService = fakeService(result: ExternalCommandResult(status: 0, stdout: "PING6 ..."),
                                      recorder: pingRecorder)
        let ping = await pingService.runPing(host: "::1", count: 2)
        checkEqual("ping 正常结束", ping.status, .succeeded)
        check("IPv6 ping 走 ping6",
              pingRecorder.last?.executable.hasSuffix("/ping6") == true,
              pingRecorder.last?.executable ?? "")
        checkEqual("ping 参数原样转交", pingRecorder.last?.arguments ?? [],
                   ["-n", "-c", "2", "::1"])

        // MARK: - 校验在启动前

        print("\n== 校验在启动前 ==")

        let validationRecorder = Recorder()
        let validationService = fakeService(result: ExternalCommandResult(status: 0),
                                            recorder: validationRecorder)

        let badTarget = await validationService.runWhois(target: "-n")
        checkEqual("非法目标不调用执行器", validationRecorder.count, 0)
        if case .unavailable(let reason) = badTarget.status {
            check("非法目标文案带原文", reason.contains("-n"), reason)
        } else {
            check("非法目标状态是 unavailable", false, "\(badTarget.status)")
        }
        check("非法目标没有命令", badTarget.command == nil)
        check("非法目标没有输出", !badTarget.hasRawOutput)

        let badServer = await validationService.runDNS(host: "example.com", type: .a, server: "dns.example.com")
        checkEqual("非法 DNS 服务器不调用执行器", validationRecorder.count, 0)
        if case .unavailable(let reason) = badServer.status {
            check("非法 DNS 服务器文案", reason.contains("dns.example.com"), reason)
        } else {
            check("非法 DNS 服务器状态是 unavailable", false, "\(badServer.status)")
        }

        let emptyTarget = await validationService.runPing(host: "   ")
        checkEqual("空目标不调用执行器", validationRecorder.count, 0)
        if case .unavailable = emptyTarget.status {
            check("空目标状态是 unavailable", true)
        } else {
            check("空目标状态是 unavailable", false, "\(emptyTarget.status)")
        }

        // MARK: - 命令缺失

        print("\n== 命令缺失 ==")

        let missingRecorder = Recorder()
        let missingService = fakeService(result: ExternalCommandResult(status: 0),
                                         recorder: missingRecorder,
                                         searchPaths: ["/definitely/not/a/real/directory"])
        let missing = await missingService.runPing(host: "example.com")
        checkEqual("命令缺失不调用执行器", missingRecorder.count, 0)
        if case .unavailable(let reason) = missing.status {
            check("命令缺失文案提到 ping", reason.contains("ping"), reason)
        } else {
            check("命令缺失状态是 unavailable", false, "\(missing.status)")
        }
        check("命令缺失没有命令", missing.command == nil)

        let missingDNS = await missingService.runDNS(host: "example.com", type: .a)
        if case .unavailable(let reason) = missingDNS.status {
            check("dig 缺失文案提到 dig", reason.contains("dig"), reason)
        } else {
            check("dig 缺失状态是 unavailable", false, "\(missingDNS.status)")
        }

        // MARK: - 失败映射

        print("\n== 失败映射 ==")

        let launchRecorder = Recorder()
        let launchService = fakeService(
            result: ExternalCommandResult(status: -1, stderr: "boom", launchFailure: "permission denied"),
            recorder: launchRecorder)
        let launchFailed = await launchService.runWhois(target: "example.com")
        if case .launchFailed(let reason) = launchFailed.status {
            check("启动失败状态带原因", reason.contains("permission denied"), reason)
        } else {
            check("启动失败状态是 launchFailed", false, "\(launchFailed.status)")
        }
        check("启动失败文案不是系统默认文案",
              !launchFailed.status.message.contains("couldn't be completed"),
              launchFailed.status.message)

        let timeoutRecorder = Recorder()
        let timeoutService = fakeService(
            result: ExternalCommandResult(status: -1, timedOut: true),
            recorder: timeoutRecorder)
        let timedOut = await timeoutService.runDNS(host: "example.com", type: .a)
        checkEqual("超时状态", timedOut.status, .timedOut)
        check("超时文案说明已终止", timedOut.status.message.contains("终止"), timedOut.status.message)

        let exitRecorder = Recorder()
        let exitService = fakeService(
            result: ExternalCommandResult(status: 2, stdout: "partial answer", stderr: "dig: some error"),
            recorder: exitRecorder)
        let exitResult = await exitService.runDNS(host: "example.com", type: .a)
        checkEqual("非零退出码映射为 exited", exitResult.status, .exited(2))
        checkEqual("非零退出码仍保留原始输出", exitResult.rawStdout, "partial answer")
        check("非零退出码的原始输出包含 stderr",
              exitResult.rawText.contains("dig: some error"), exitResult.rawText)
        check("非零退出码文案带退出码",
              exitResult.status.message.contains("2"), exitResult.status.message)

        let emptyRecorder = Recorder()
        let emptyService = fakeService(result: ExternalCommandResult(status: 0), recorder: emptyRecorder)
        let emptyResult = await emptyService.runPing(host: "127.0.0.1")
        checkEqual("空输出仍算正常结束", emptyResult.status, .succeeded)
        checkEqual("空输出摘要为空", emptyResult.summary?.fields ?? [], [])
        check("空输出没有原始内容", !emptyResult.hasRawOutput)

        // MARK: - 取消映射

        print("\n== 取消映射 ==")

        // 真取消：执行器在 Task.sleep 上等待，取消时抛 CancellationError，
        // 它把 cancelled 报回来。
        let cancellableService = NetworkToolService(executor: { _, _, _ in
            do {
                try await Task.sleep(nanoseconds: 10_000_000_000)
            } catch {
                // 被取消，正常路径。
            }
            return ExternalCommandResult(status: -1, cancelled: Task.isCancelled)
        })
        let cancelStart = Date()
        let cancelTask = Task { await cancellableService.runWhois(target: "example.com") }
        try? await Task.sleep(nanoseconds: 200_000_000)
        cancelTask.cancel()
        let cancelled = await cancelTask.value
        let cancelElapsed = Date().timeIntervalSince(cancelStart)
        checkEqual("取消映射为 cancelled", cancelled.status, .cancelled)
        check("取消在 2 秒内返回", cancelElapsed < 2.0,
              String(format: "实际 %.2f 秒", cancelElapsed))
        check("取消文案不是成功", cancelled.status.message != NetworkToolRunStatus.succeeded.message)
        check("取消没有可看的新输出", !cancelled.status.hasOutput)

        // 执行器不理会取消：服务仍按 Task.isCancelled 报 cancelled，
        // 不能把「用户已经取消」报成成功。
        let stubbornService = NetworkToolService(executor: { _, _, _ in
            try? await Task.sleep(nanoseconds: 300_000_000)
            return ExternalCommandResult(status: 0, stdout: "ignored")
        })
        let stubbornTask = Task { await stubbornService.runWhois(target: "example.com") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        stubbornTask.cancel()
        let stubborn = await stubbornTask.value
        checkEqual("执行器不理会取消时仍报 cancelled", stubborn.status, .cancelled)

        // MARK: - 真实执行（本机回环）

        print("\n== 真实执行（本机回环）==")

        let real = NetworkToolService()

        let loopback4 = await real.runPing(host: "127.0.0.1", count: 2)
        checkEqual("IPv4 回环 ping 成功", loopback4.status, .succeeded)
        check("IPv4 回环用 ping", loopback4.command?.executable.hasSuffix("/ping") == true,
              loopback4.command?.executable ?? "")
        check("IPv4 回环摘要已接收 2",
              loopback4.summary?.fields.contains(NetworkToolSummaryField(label: "已接收", value: "2")) == true,
              "\(loopback4.summary?.fields ?? [])")
        check("IPv4 回环原始输出保留", loopback4.rawStdout.contains("packets transmitted"),
              loopback4.rawStdout)
        check("IPv4 回环结果带进程 PID", loopback4.processIdentifier != nil)

        let loopback6 = await real.runPing(host: "::1", count: 2)
        checkEqual("IPv6 回环 ping 成功", loopback6.status, .succeeded)
        check("IPv6 回环用 ping6", loopback6.command?.executable.hasSuffix("/ping6") == true,
              loopback6.command?.executable ?? "")
        check("IPv6 回环摘要已接收 2",
              loopback6.summary?.fields.contains(NetworkToolSummaryField(label: "已接收", value: "2")) == true,
              "\(loopback6.summary?.fields ?? [])")

        // 真实取消：20 个包要跑约 19 秒，0.4 秒后取消必须马上回来。
        let realCancelTask = Task { await real.runPing(host: "127.0.0.1", count: 20) }
        try? await Task.sleep(nanoseconds: 400_000_000)
        let realCancelStart = Date()
        realCancelTask.cancel()
        let realCancelled = await realCancelTask.value
        let realCancelElapsed = Date().timeIntervalSince(realCancelStart)
        checkEqual("真实 ping 取消后状态", realCancelled.status, .cancelled)
        check("真实 ping 取消在 3 秒内返回", realCancelElapsed < 3.0,
              String(format: "实际 %.2f 秒", realCancelElapsed))
        if let pid = realCancelled.processIdentifier {
            let probe = kill(pid, 0)
            check("真实 ping 取消后进程已退出", probe == -1 && errno == ESRCH,
                  "kill 返回 \(probe)，errno \(errno)")
        } else {
            check("真实 ping 取消后进程已退出（拿不到 PID）", false)
        }

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
