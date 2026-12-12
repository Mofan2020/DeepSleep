//
//  NetworkToolService.swift
//  Deep Sleep
//
//  网络工具的执行服务：把 N1 的命令构造交给 `ExternalCommand` 跑，再把结果
//  映射成页面能直接用的状态。Whois / DNS / Ping 三个入口共用一条路径。
//
//  ## 分层
//
//    NetworkToolCommandBuilder (N1)   纯逻辑：校验 + executable/arguments
//            ↓
//    NetworkToolService (本文件)      执行 + 状态映射 + 摘要
//            ↓
//    ExternalCommand                 进程生命周期、超时、取消、临时文件
//
//  执行器是注入的：生产用 `ExternalCommand.run`，测试用假执行器验证
//  「参数怎么转交、失败怎么映射、取消怎么传出去」，不依赖公网。
//
//  ## 状态的六种结局
//
//    succeeded / cancelled / timedOut / unavailable / launchFailed / exited
//
//  `unavailable` 是「进程根本没启动」（校验没过或命令缺失），其余是跑过之后
//  的结局。取消与超时分开记 —— 用户点取消和等太久是两回事，页面上的文案
//  也不一样。
//

import Foundation

// MARK: - 状态

/// 一次网络工具运行的结局。
enum NetworkToolRunStatus: Equatable, Sendable {
    /// 命令正常结束（退出码 0）。
    case succeeded
    /// 用户取消了这次查询，子进程已被终止并退出。
    case cancelled
    /// 超时被终止。
    case timedOut
    /// 命令缺失或输入不合法 —— 子进程没有启动。关联值是可直接显示的文案。
    case unavailable(String)
    /// 进程启动失败（权限、路径问题等）。
    case launchFailed(String)
    /// 跑完了但退出码非 0。原始输出仍然保留，页面上照样能看到。
    case exited(Int32)

    /// 一句话状态文案。
    var message: String {
        switch self {
        case .succeeded:
            return L10n.t("查询完成。")
        case .cancelled:
            return L10n.t("已取消这次查询。")
        case .timedOut:
            return L10n.t("命令超时，已终止。")
        case .unavailable(let reason):
            return reason
        case .launchFailed(let reason):
            return L10n.f("无法启动命令：{0}", reason)
        case .exited(let code):
            return L10n.f("命令以退出码 {0} 结束，原始输出仍可查看。", Int(code))
        }
    }

    /// 是否算「有结果可看」。取消与不可用没有新输出。
    var hasOutput: Bool {
        switch self {
        case .succeeded, .timedOut, .launchFailed, .exited:
            return true
        case .cancelled, .unavailable:
            return false
        }
    }
}

// MARK: - 结果

/// 一次网络工具运行的完整结果。
struct NetworkToolRunResult: Sendable {

    /// 实际执行的命令。校验失败或命令缺失时为 nil。
    let command: NetworkToolCommand?
    let status: NetworkToolRunStatus
    let rawStdout: String
    let rawStderr: String
    /// 从 stdout 提取的摘要。原始输出永远保留，摘要只是附加的一层。
    let summary: NetworkToolSummary?
    /// 子进程 PID（跑过才有）。测试用它确认取消之后进程确实退出了。
    let processIdentifier: Int32?

    /// 原始输出（标准输出在前、标准错误在后），供页面展示与复制。
    var rawText: String {
        if rawStderr.isEmpty { return rawStdout }
        if rawStdout.isEmpty { return rawStderr }
        return rawStdout + "\n" + rawStderr
    }

    var hasRawOutput: Bool {
        !rawStdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !rawStderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

// MARK: - 服务

struct NetworkToolService: Sendable {

    /// 执行器签名。生产实现直接转给 `ExternalCommand.run`。
    typealias Executor = @Sendable (_ executable: String, _ arguments: [String],
                                    _ timeout: TimeInterval) async -> ExternalCommandResult

    /// 命令搜索目录。测试注入假目录验证「命令缺失」分支。
    let searchPaths: [String]

    private let executor: Executor

    init(
        searchPaths: [String] = NetworkToolCommandBuilder.searchPaths(),
        executor: @escaping Executor = { executable, arguments, timeout in
            await ExternalCommand.run(executable, arguments, timeout: timeout)
        }
    ) {
        self.searchPaths = searchPaths
        self.executor = executor
    }

    // MARK: 入口

    func runWhois(target: String) async -> NetworkToolRunResult {
        await run(NetworkToolCommandBuilder.whois(target: target, searchPaths: searchPaths))
    }

    func runDNS(host: String, type: DNSRecordType, server: String? = nil) async -> NetworkToolRunResult {
        await run(NetworkToolCommandBuilder.dns(host: host,
                                                type: type,
                                                server: server,
                                                searchPaths: searchPaths))
    }

    func runPing(host: String, count: Int = NetworkToolCommandBuilder.defaultPingCount) async -> NetworkToolRunResult {
        await run(NetworkToolCommandBuilder.ping(host: host, count: count, searchPaths: searchPaths))
    }

    // MARK: 统一路径

    private func run(_ built: Result<NetworkToolCommand, NetworkToolError>) async -> NetworkToolRunResult {
        let command: NetworkToolCommand
        switch built {
        case .failure(let error):
            // 校验失败：执行器一次都不调用 —— 子进程没有启动。
            return NetworkToolRunResult(command: nil,
                                        status: .unavailable(error.description),
                                        rawStdout: "",
                                        rawStderr: "",
                                        summary: nil,
                                        processIdentifier: nil)
        case .success(let value):
            command = value
        }

        let execution = await executor(command.executable, command.arguments, command.timeout)

        let status: NetworkToolRunStatus
        if execution.cancelled || Task.isCancelled {
            // `execution.cancelled` 是执行器的结论；`Task.isCancelled` 兜住
            // 「取消发生在假执行器返回之后」的情况（防御性，生产路径由
            // ExternalCommand 自己保证）。
            status = .cancelled
        } else if execution.timedOut {
            status = .timedOut
        } else if let failure = execution.launchFailure {
            status = .launchFailed(failure)
        } else if execution.status != 0 {
            status = .exited(execution.status)
        } else {
            status = .succeeded
        }

        return NetworkToolRunResult(
            command: command,
            status: status,
            rawStdout: execution.stdout,
            rawStderr: execution.stderr,
            summary: NetworkToolParser.summary(for: command, stdout: execution.stdout),
            processIdentifier: execution.processIdentifier)
    }
}
