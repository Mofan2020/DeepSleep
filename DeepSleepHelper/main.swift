//
//  main.swift
//  deepsleep-helper
//
//  Deep Sleep 的特权助手守护进程（root / launchd LaunchDaemon）。
//
//  存在的意义：macOS 上有一部分电源控制能力（PreventSystemSleep assertion、
//  pmset disablesleep、计划唤醒等）必须有 root 权限。若每次操作都让用户输入
//  管理员密码，体验很差。因此这里做成一次性安装的常驻守护进程：
//
//    1. 用户在 app 内点一次「启用完全控制」→ 系统授权对话框（可用 Touch ID）→ 安装本助手
//    2. 之后 app 每次需要提权操作，只要求 Touch ID 确认，再经 UNIX socket 发命令过来
//
//  安全设计：
//    - socket 文件 chown 给当前登录用户、chmod 0600
//    - 每个连接都用 getpeereid() 校验对端 uid，非登录用户直接拒绝
//    - 可写入的 pmset 键做白名单，值做数字校验，杜绝参数注入
//    - 只暴露本文件列出的固定命令，不接受任意 shell 字符串
//    - `terminateProcesses`（强制结束进程）不信任调用方给的任何判断：
//      pid 只是「待考察对象」，保护名单与进程树全部用 Shared/ 里的
//      同一份实现重新算一遍。名单在 ProcessGuard.swift，改动前先读那里的注释。
//

import Foundation
import IOKit.pwr_mgt
import Security
import SystemConfiguration
import Darwin

// MARK: - 日志

/// 日志写入与轮转。
///
/// 状态都收在这个实例里，且只在它自己的串行队列上访问 ——
/// 助手会并发处理多个连接，日志不能互相踩。
///
/// 轮转同时管两个维度，缺一个都会出事：
///   - **按天**归档：跨天后把当前文件改名成 `xxx.log.YYYY-MM-DD`。
///     只按大小管的话，一个安静的时期会把很久以前的记录一直堆在同一个文件里，
///     根本分不清「什么时候发生的」。
///   - **按大小**截尾：单日文件超过上限时保留末尾内容。
///     原先是超过就直接删掉整个文件 —— 那等于在出问题的时候，
///     把最该看的最近几行一起丢掉。
/// 另外定期清理超过保留天数的归档文件，这才是「不写爆磁盘」的真正保证。
private final class LogWriter {

    static let shared = LogWriter()

    private let queue = DispatchQueue(label: "com.skyc8266.deepsleep.helper.log")
    private let maxBytes = 512 * 1024
    private let retentionDays = 7

    private let archiveFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    /// 上次清理归档的时间，避免每次写日志都扫一遍目录。
    private var lastCleanup = Date.distantPast

    func write(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let data = Data("[\(stamp)] [helper] \(message)\n".utf8)
        queue.async { [self] in
            rotateIfNeeded()
            if !append(data) {
                // 写文件失败时才退回 stderr。
                // 正常情况下不写 stderr：LaunchDaemon 的 StandardErrorPath
                // 已经指向同一个日志文件，两边都写会让每一行都重复两次 ——
                // 看起来就像「每个命令都被执行了两次」。
                FileHandle.standardError.write(data)
            }
        }
    }

    // MARK: - 轮转

    private var path: String { HelperConstants.logPath }

    private func rotateIfNeeded() {
        let manager = FileManager.default

        if let attributes = try? manager.attributesOfItem(atPath: path) {
            let size = attributes[.size] as? Int ?? 0
            let modified = attributes[.modificationDate] as? Date ?? Date()

            if !Calendar.current.isDateInToday(modified) {
                let archived = "\(path).\(archiveFormatter.string(from: modified))"
                try? manager.removeItem(atPath: archived)
                try? manager.moveItem(atPath: path, toPath: archived)
            } else if size > maxBytes {
                trimTail(keeping: maxBytes / 2)
            }
        }

        cleanUpArchives(manager)
    }

    /// 保留文件尾部若干字节，并在换行处切割，免得留下半行乱码。
    private func trimTail(keeping bytes: Int) {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              data.count > bytes else { return }
        let tail = data.suffix(bytes)
        let cleaned = tail.firstIndex(of: 0x0A).map { tail[tail.index(after: $0)...] } ?? tail
        try? Data(cleaned).write(to: URL(fileURLWithPath: path))
    }

    private func cleanUpArchives(_ manager: FileManager) {
        guard Date().timeIntervalSince(lastCleanup) > 3600 else { return }
        lastCleanup = Date()

        let directory = (path as NSString).deletingLastPathComponent
        let prefix = (path as NSString).lastPathComponent + "."
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: Date()),
              let entries = try? manager.contentsOfDirectory(atPath: directory) else { return }

        for entry in entries where entry.hasPrefix(prefix) {
            let stamp = String(entry.dropFirst(prefix.count))
            guard let date = archiveFormatter.date(from: stamp), date < cutoff else { continue }
            try? manager.removeItem(atPath: (directory as NSString).appendingPathComponent(entry))
        }
    }

    /// 追加到日志文件，返回是否成功。
    private func append(_ data: Data) -> Bool {
        let manager = FileManager.default
        if manager.fileExists(atPath: path) {
            if let handle = FileHandle(forWritingAtPath: path) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                do {
                    try handle.write(contentsOf: data)
                    return true
                } catch {
                    return false
                }
            }
            return false
        } else {
            return manager.createFile(atPath: path, contents: data)
        }
    }
}

private func logLine(_ message: String) {
    LogWriter.shared.write(message)
}

// MARK: - 进程执行

@discardableResult
private func runProcess(_ launchPath: String, _ arguments: [String]) -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: launchPath)
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do {
        try process.run()
    } catch {
        return (-1, "启动 \(launchPath) 失败：\(error.localizedDescription)")
    }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

// MARK: - 控制台用户

private func consoleUser() -> (name: String, uid: uid_t)? {
    guard let store = SCDynamicStoreCreate(nil, "com.skyc8266.deepsleep.helper" as CFString, nil, nil),
          let user = SCDynamicStoreCopyConsoleUser(store, nil, nil) as String?,
          !user.isEmpty, user != "loginwindow",
          let pw = getpwnam(user) else {
        return nil
    }
    return (user, pw.pointee.pw_uid)
}

// MARK: - 内部错误类型

/// 助手内部操作的失败原因。用结构体包一层，方便直接塞进 `Result`。
private struct OperationFailure: Error {
    let message: String
}

/// 简化失败分支的书写。
/// Resolve a uid's home directory. Helper runs as root so `HOME` env points
/// to root's home — must use getpwuid to get the caller's actual home.
private func homeDirectory(for uid: uid_t) -> String? {
    guard let pwd = getpwuid(uid) else { return nil }
    let ptr = pwd.pointee.pw_dir
    return ptr.map { String(cString: $0) }
}

private func failure<T>(_ message: String) -> Result<T, OperationFailure> {
    .failure(OperationFailure(message: message))
}

// MARK: - assertion 管理

private final class AssertionStore {
    private var identifiers: [String: IOPMAssertionID] = [:]
    private let lock = NSLock()

    /// 创建（或复用）一个 assertion。
    func acquire(kind: PrivilegedAssertionKind, name: String) -> Result<IOPMAssertionID, OperationFailure> {
        lock.lock()
        defer { lock.unlock() }

        if let existing = identifiers[kind.rawValue] {
            return .success(existing)
        }

        var identifier = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(
            kind.iokitType as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            name as CFString,
            &identifier
        )

        guard result == kIOReturnSuccess else {
            return failure("IOPMAssertionCreateWithName 返回 0x\(String(result, radix: 16))")
        }

        identifiers[kind.rawValue] = identifier
        return .success(identifier)
    }

    func release(kind: PrivilegedAssertionKind) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let identifier = identifiers.removeValue(forKey: kind.rawValue) else { return false }
        IOPMAssertionRelease(identifier)
        return true
    }

    func releaseAll() {
        lock.lock()
        defer { lock.unlock() }
        for (_, identifier) in identifiers {
            IOPMAssertionRelease(identifier)
        }
        identifiers.removeAll()
    }

    func heldKinds() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return identifiers.keys.sorted()
    }
}

// MARK: - pmset 支持

private enum PMSet {
    /// 允许通过助手写入的键白名单，防止任意键被改写。
    static let writableKeys: Set<String> = [
        "sleep", "displaysleep", "disksleep", "hibernatemode",
        "powernap", "womp", "ttyskeepawake", "lowpowermode",
        "standby", "standbydelaylow", "standbydelayhigh", "networkoversleep",
        "autorestart", "lidwake", "gpuswitch", "halfdim", "disablesleep"
    ]

    /// 读取系统级电源设置（全部走 `pmset -g`，只读不需要 root）。
    /// 解析交给 Shared/PMSetOutput.swift 的共享实现 —— 这里原本有一份
    /// 只按空格切分的副本，读不到 TAB 分隔的 `SleepDisabled`。
    static func readSettings() -> [String: String] {
        PMSetOutput.readCurrent()
    }

    static func writeSetting(key: String, value: String) -> Result<Void, OperationFailure> {
        guard writableKeys.contains(key) else {
            return failure("键 \(key) 不在允许写入的白名单内")
        }
        // 值必须是非负整数，杜绝 `1; rm -rf /` 之类的参数注入。
        guard !value.isEmpty, value.allSatisfy({ $0.isNumber }) else {
            return failure("值 \(value) 必须是非负整数")
        }
        let result = runProcess("/usr/bin/pmset", ["-a", key, value])
        guard result.status == 0 else {
            return failure("pmset -a \(key) \(value) 失败：\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return .success(())
    }

    static func setSleepDisabled(_ disabled: Bool) -> Result<Void, OperationFailure> {
        let result = runProcess("/usr/bin/pmset", ["-a", "disablesleep", disabled ? "1" : "0"])
        guard result.status == 0 else {
            return failure("pmset disablesleep 失败：\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return .success(())
    }

    static func isSleepDisabled() -> Bool {
        readSettings()["SleepDisabled"] == "1"
    }
}

// MARK: - 命令分发

private final class CommandHandler {
    let assertions = AssertionStore()

    func handle(_ request: HelperRequest) -> HelperResponse {
        switch request.command {
        case .ping:
            // 回报自身二进制的摘要：应用据此判断装着的助手是不是它内置的那一份。
            return .ok("pong", payload: [
                "version": "\(HelperConstants.protocolVersion)",
                "digest": HelperSelfUpdate.selfDigest()
            ])

        case .status:
            let settings = PMSet.readSettings()
            return .ok("status", payload: [
                "version": "\(HelperConstants.protocolVersion)",
                "digest": HelperSelfUpdate.selfDigest(),
                "assertions": assertions.heldKinds().joined(separator: ","),
                "sleepDisabled": settings["SleepDisabled"] ?? "0",
                "pid": "\(getpid())"
            ])

        case .acquireAssertion:
            guard let raw = request.arguments["kind"],
                  let kind = PrivilegedAssertionKind(rawValue: raw) else {
                return .failure("缺少或非法的 kind 参数")
            }
            let name = request.arguments["name"] ?? "Deep Sleep"
            switch assertions.acquire(kind: kind, name: name) {
            case .success(let identifier):
                logLine("acquired assertion \(kind.rawValue) id=\(identifier)")
                return .ok("已获取 \(kind.displayName)", payload: ["id": "\(identifier)"])
            case .failure(let error):
                logLine("acquire failed: \(error.message)")
                return .failure(error.message)
            }

        case .releaseAssertion:
            guard let raw = request.arguments["kind"],
                  let kind = PrivilegedAssertionKind(rawValue: raw) else {
                return .failure("缺少或非法的 kind 参数")
            }
            let released = assertions.release(kind: kind)
            logLine("released assertion \(kind.rawValue) → \(released)")
            return released ? .ok("已释放 \(kind.displayName)") : .failure("该 assertion 未被持有")

        case .setSleepDisabled:
            let enabled = ["1", "true", "yes"].contains((request.arguments["enabled"] ?? "0").lowercased())
            switch PMSet.setSleepDisabled(enabled) {
            case .success:
                logLine("disablesleep → \(enabled ? 1 : 0)")
                return .ok(enabled ? "已禁用系统睡眠（合盖也不休眠）" : "已恢复系统正常睡眠")
            case .failure(let error):
                logLine("setSleepDisabled failed: \(error.message)")
                return .failure(error.message)
            }

        case .readPowerSettings:
            return .ok("settings", payload: PMSet.readSettings())

        case .writePowerSetting:
            guard let key = request.arguments["key"], let value = request.arguments["value"] else {
                return .failure("缺少 key 或 value")
            }
            switch PMSet.writeSetting(key: key, value: value) {
            case .success:
                logLine("pmset -a \(key) \(value)")
                return .ok("已设置 \(key) = \(value)")
            case .failure(let error):
                logLine("writePowerSetting failed: \(error.message)")
                return .failure(error.message)
            }

        case .scheduleWake:
            guard let date = request.arguments["date"], !date.isEmpty else {
                return .failure("缺少 date 参数")
            }
            let result = runProcess("/usr/bin/pmset", ["schedule", "wake", date])
            return result.status == 0
                ? .ok("已排定唤醒：\(date)")
                : .failure("排定唤醒失败：\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")

        case .cancelScheduledWake:
            let result = runProcess("/usr/bin/pmset", ["schedule", "cancelall"])
            return result.status == 0
                ? .ok("已取消所有排定的唤醒")
                : .failure("取消失败：\(result.output.trimmingCharacters(in: .whitespacesAndNewlines))")

        case .sleepNow:
            assertions.releaseAll()
            // 后台异步执行：立刻睡眠会让本进程来不及回包。
            let script = "sleep 0.4; /usr/bin/pmset sleepnow"
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            try? process.run()
            logLine("sleepnow scheduled")
            return .ok("即将进入睡眠")

        case .updateSelf:
            switch HelperSelfUpdate.perform(arguments: request.arguments) {
            case .success:
                logLine("self-update scheduled")
                // 先回包再退出：立刻退出来不及把响应写回 socket，
                // 应用会误判成「助手没响应」。
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.6) { exit(0) }
                return .ok("助手更新已安排，即将重启")
            case .failure(let error):
                logLine("self-update rejected: \(error.message)")
                return .failure(error.message)
            }

        case .terminateProcesses:
            return terminateProcesses(request)

        case .getProcessStats:
            return getProcessStats()

        case .suspendProcesses:
            return suspendProcesses(request)

        case .killProcesses:
            return killProcesses(request)

        case .getCPUTemperature:
            return getCPUTemperature()

        case .readNeighborTable:
            return readNeighborTable()

        // MARK: - 风扇控制（v1.9 起）

        case .getFanState:
            return getFanState()

        case .setFanSpeed:
            return setFanSpeed(request)

        case .getTemperatureSnapshot:
            return getTemperatureSnapshot()

        case .releaseFanControl:
            return releaseFanControl()

        case .setFanDisclaimerAccepted:
            return setFanDisclaimerAccepted(request)

        // MARK: - 排定唤醒增强（v1.9 起）

        case .listScheduledEvents:
            return listScheduledEvents()

        case .scheduleWakeWithOwner:
            return scheduleWakeWithOwner(request)

        case .cancelScheduledEvent:
            return cancelScheduledEvent(request)

        case .scheduleRepeatWake:
            return scheduleRepeatWake(request)

        case .cancelRepeatWake:
            return cancelRepeatWake()

        case .sleepDisplay:
            return sleepDisplay()

        case .lockScreen:
            return lockScreen()

        case .getProcessNice:
            return getProcessNice(request)

        case .setProcessNice:
            return setProcessNice(request)

        case .setProcessNiceBatch:
            return setProcessNiceBatch(request)

        case .readPrivilegedPlist:
            return readPrivilegedPlist(request)

        case .writePrivilegedPlist:
            return writePrivilegedPlist(request)

        case .readHosts:
            return readHosts(request)

        case .writeHosts:
            return writeHosts(request)

        case .listHostsEditors:
            return listHostsEditors(request)

        case .setHostsEditors:
            return setHostsEditors(request)

        case .installWeeklyRestart:
            return installWeeklyRestart(request)

        case .uninstallWeeklyRestart:
            return uninstallWeeklyRestart(request)

        case .setPortForwards:
            let rules = request.arguments["rules"] ?? ""
            if let failure = PortForwarder.shared.apply(rules: rules) {
                return .failure(failure)
            }
            logLine("setPortForwards \(rules)")
            return .ok("端口转发已更新", payload: ["count": "\(PortForwarder.shared.listenerCount)"])

        case .startPrivilegedServer:
            guard let id = request.arguments["id"], !id.isEmpty,
                  let executable = request.arguments["executable"],
                  let argumentsJSON = request.arguments["arguments"],
                  let argumentsData = argumentsJSON.data(using: .utf8),
                  let arguments = try? JSONDecoder().decode([String].self, from: argumentsData),
                  let workingDirectory = request.arguments["workingDirectory"],
                  let logFile = request.arguments["logFile"] else {
                return .failure("缺少启动参数")
            }
            let uid = request.callerUID ?? 0
            switch PrivilegedServerManager.shared.start(id: id,
                                                         executablePath: executable,
                                                         arguments: arguments,
                                                         workingDirectory: workingDirectory,
                                                         logFile: logFile,
                                                         callerUID: uid) {
            case .failure(let error):
                return .failure(error.message)
            case .success(let info):
                logLine("startPrivilegedServer \(id) pid=\(info.pid) \(info.label)")
                return .ok("已启动", payload: ["pid": "\(info.pid)", "label": info.label])
            }

        case .stopPrivilegedServer:
            guard let id = request.arguments["id"], !id.isEmpty else {
                return .failure("缺少进程 id")
            }
            let grace = TimeInterval(request.arguments["grace"] ?? "") ?? 5
            switch PrivilegedServerManager.shared.stop(id: id, grace: grace) {
            case .failure(let error):
                return .failure(error.message)
            case .success:
                logLine("stopPrivilegedServer \(id)")
                return .ok("已停止")
            }

        case .queryPrivilegedServer:
            guard let id = request.arguments["id"], !id.isEmpty else {
                return .failure("缺少进程 id")
            }
            switch PrivilegedServerManager.shared.status(id: id) {
            case .failure(let error):
                return .failure(error.message)
            case .success(let status):
                var payload: [String: String] = ["running": status.running ? "1" : "0"]
                if let pid = status.pid { payload["pid"] = "\(pid)" }
                if let code = status.exitCode { payload["exitCode"] = "\(code)" }
                return .ok("查询完成", payload: payload)
            }

        case .uninstall:
            logLine("uninstall requested")
            PrivilegedServerManager.shared.stopAll()
            uninstallSelf()
            return .ok("助手已开始卸载")
        }
    }

    // MARK: - 强制结束进程

    /// 强制结束一批进程及其全部子进程。
    ///
    /// 这是助手暴露的行为最重的命令，所以校验全部发生在助手这一侧：
    /// 应用传来的只有一个 pid 列表，其余判断（谁是受保护进程、哪些子进程
    /// 要一起处理）全部用共享实现重新算一遍。调用方就算被替换成一个
    /// 乱发 pid 的程序，能造成的结果也只限于这份名单允许的范围。
    private func terminateProcesses(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["pids"] else {
            return .failure("缺少 pids 参数")
        }
        let roots = raw
            .split(separator: ",")
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }

        guard !roots.isEmpty else {
            return .failure("pids 为空或无法解析")
        }
        guard roots.count <= ProcessGuard.maximumRootCount else {
            return .failure("一次最多接受 \(ProcessGuard.maximumRootCount) 个目标进程，收到 \(roots.count) 个")
        }

        let snapshot = ProcessInventory.snapshot()
        let plan = ProcessGuard.plan(roots: roots, in: snapshot)

        guard plan.targets.count <= ProcessGuard.maximumTargetCount else {
            // 整体拒绝而不是「杀一部分」：半个进程树比一棵完整的树更难收拾。
            logLine("terminate 拒绝：目标数 \(plan.targets.count) 超过上限")
            return .failure("待结束的进程数 \(plan.targets.count) 超过上限 \(ProcessGuard.maximumTargetCount)，已整体取消")
        }

        let outcome = ProcessTerminator.terminate(plan.targets, in: snapshot)

        var report = TerminationReport()
        report.killed = outcome.killed.map { .init(pid: $0.pid, name: $0.name) }
        report.failed = outcome.failed.map { .init(pid: $0.pid, name: $0.name, reason: $0.reason) }
        report.refused = plan.refusals.map { .init(pid: $0.pid, name: $0.name, reason: $0.reason) }
        report.skippedDescendants = plan.skippedDescendantCount

        logLine("terminate 根进程=\(roots.count) 目标=\(plan.targets.count) "
                + "已退出=\(report.killed.count) 受保护=\(report.refused.count) 失败=\(report.failed.count)")
        for refusal in report.refused {
            logLine("  refused pid=\(refusal.pid) \(refusal.name)：\(refusal.reason)")
        }

        guard !plan.targets.isEmpty || !report.refused.isEmpty else {
            return .failure("没有可结束的进程（目标可能已经退出）")
        }
        return .ok(report.summary, payload: report.encode())
    }

    // MARK: - 进程监控相关（v2 协议）

    /// 返回一份进程快照。CPU% 基于 ProcessSnapshotCache 内部的差值缓存。
    /// 第一次调用所有 cpuPercent=0（这是显式约定，不是计算失败）。
    private func getProcessStats() -> HelperResponse {
        // **优先取预热好的缓存**，不陪着等一次全量扫描。
        //
        // 全量扫描一次要 3~5 秒（这台机器上有 700+ 进程，每个都要开 Mach
        // task port 再逐线程问一次）。App 侧默认每 3 秒就要一份 —— 请求速率
        // 高于服务速率，于是这个 actor 永远在排队，客户端 6 秒超时，
        // 界面上的数值一直不刷新，整个 App 也变得极慢。
        //
        // 现在由后台的预热器按固定节奏把缓存备好（见 HelperServer 的
        // snapshotWarmer），这里直接取 —— 请求是 O(1) 的。
        let snapshot = self.cachedSnapshot()
        // 整机占用单独取，不能用各进程 CPU% 求和 ——
        // 内核时间不属于任何用户进程，求和会漏掉。
        let systemCpu = SystemCPUSampler.shared.sample()
        let payload = ProcessStats(records: snapshot, systemCpuPercent: systemCpu).encode()
        return .ok("已抓取 \(snapshot.count) 个进程，整机 CPU \(String(format: "%.1f", systemCpu))%", payload: payload)
    }

    /// 取预热好的快照。缓存还空着（刚启动、预热器还没跑完第一轮）时，
    /// 才同步算一次 —— 这种情况下宁可等一次，也不要空手返回。
    private func cachedSnapshot() -> [ProcessStats.Record] {
        let sem = DispatchSemaphore(value: 0)
        var cached: [ProcessStats.Record] = []
        Task.detached {
            cached = await ProcessSnapshotCache.shared.peek()
            sem.signal()
        }
        sem.wait()
        if !cached.isEmpty {
            return cached
        }
        return collectSnapshotSync()
    }

    /// 抓快照。`ProcessSnapshotCache` 是 actor，这里同步取结果再立刻返回；
    /// actor 内部把状态锁在自己身上，没有共享问题。
    private func collectSnapshotSync() -> [ProcessStats.Record] {
        // snapshot() 是 async，这里用 semaphore 把 actor 拉同步。
        let sem = DispatchSemaphore(value: 0)
        var result: [ProcessStats.Record] = []
        Task.detached {
            let records = await ProcessSnapshotCache.shared.snapshot()
            result = records
            sem.signal()
        }
        sem.wait()
        return result
    }

    /// 挂起一组进程。SIGSTOP。
    /// 监控场景调用方已是叶子节点，不连带子树，但**仍然走保护名单**：
    /// 命中白名单的 pid 记到 refused，不挂起。
    private func suspendProcesses(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["pids"] else {
            return .failure("缺少 pids 参数")
        }
        let targets = parsePids(raw)
        guard !targets.isEmpty else { return .failure("pids 为空或无法解析") }
        guard targets.count <= ProcessGuard.maximumRootCount else {
            return .failure("一次最多接受 \(ProcessGuard.maximumRootCount) 个目标")
        }

        let snapshot = ProcessInventory.snapshot()
        let byPid = Dictionary(snapshot.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        var report = TerminationReport()
        for pid in targets {
            guard let process = byPid[pid] else {
                // 进程在快照期间已经退出 —— 当作「不在」，不是失败
                report.killed.append(.init(pid: pid, name: "pid \(pid)"))
                continue
            }
            if let reason = ProcessGuard.refusalReason(for: process) {
                report.refused.append(.init(pid: pid, name: process.name, reason: reason))
                continue
            }
            if Darwin.kill(pid, SIGSTOP) == 0 {
                report.killed.append(.init(pid: pid, name: process.name))
            } else {
                let err = errno
                report.failed.append(.init(
                    pid: pid, name: process.name,
                    reason: String(cString: strerror(err))))
            }
        }

        logLine("suspend 请求=\(targets.count) 已挂起=\(report.killed.count) 拒绝=\(report.refused.count) 失败=\(report.failed.count)")
        return .ok(report.summary, payload: report.encode())
    }

    /// 杀掉一组进程。SIGKILL。同 suspend 一样不连带子树但走保护名单。
    /// 注意：监控场景是叶子节点；快速退出场景用 `terminateProcesses`
    /// （那条路径带子树计算）。
    private func killProcesses(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["pids"] else {
            return .failure("缺少 pids 参数")
        }
        let targets = parsePids(raw)
        guard !targets.isEmpty else { return .failure("pids 为空或无法解析") }
        guard targets.count <= ProcessGuard.maximumRootCount else {
            return .failure("一次最多接受 \(ProcessGuard.maximumRootCount) 个目标")
        }

        let snapshot = ProcessInventory.snapshot()
        let byPid = Dictionary(snapshot.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        var report = TerminationReport()
        for pid in targets {
            guard let process = byPid[pid] else {
                report.killed.append(.init(pid: pid, name: "pid \(pid)"))
                continue
            }
            if let reason = ProcessGuard.refusalReason(for: process) {
                report.refused.append(.init(pid: pid, name: process.name, reason: reason))
                continue
            }
            if Darwin.kill(pid, SIGKILL) == 0 {
                report.killed.append(.init(pid: pid, name: process.name))
            } else {
                let err = errno
                report.failed.append(.init(
                    pid: pid, name: process.name,
                    reason: String(cString: strerror(err))))
            }
        }

        logLine("kill 请求=\(targets.count) 已杀=\(report.killed.count) 拒绝=\(report.refused.count) 失败=\(report.failed.count)")
        return .ok(report.summary, payload: report.encode())
    }

    private func parsePids(_ raw: String) -> [pid_t] {
        raw.split(separator: ",")
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
    }

    // MARK: - 服务器模式（v1.6 起）

    /// 立即关显示器。
    ///
    /// 走 `pmset displaysleepnow` 而不是直接持有 PreventUserIdleDisplaySleep
    /// 反向断言 —— 后者只是「让它不要自己关」，关不掉的瞬间是 powerd 决策的。
    /// 这里是「请现在就关」，符合用户原话「开启后五秒关闭（单系统不休眠）」。
    ///
    /// 不读 `displaysleep` 设置、不修改任何 `pmset` 值 —— 退出服务器模式
    /// 时由应用侧负责把缓存的 `displaysleep` 原样写回。
    private func sleepDisplay() -> HelperResponse {
        let result = runProcess("/usr/bin/pmset", ["displaysleepnow"])
        if result.status == 0 {
            logLine("sleepDisplay ok")
            return .ok("显示器已进入睡眠")
        }
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        logLine("sleepDisplay failed: \(detail)")
        return .failure("pmset displaysleepnow 失败：\(detail)")
    }

    /// 立即锁屏（不解锁）。
    ///
    /// 路径选择：macOS 上没有公开 API 能"立刻锁屏但不解锁"。
    /// 但 macOS 自带的「系统设置 → 锁屏 → 立即要求密码」配合 `pmset displaysleepnow`
    /// 就够了：关屏后 macOS 自动判定为"已离开"，立刻要求密码。
    ///
    /// 与早期版本的区别（v1.6.0 → v1.6.1）：早期实现走 `open -a ScreenSaverEngine`，
    /// 但那只启动屏保动画，**不**等价于锁屏。若系统设置没启用"立即要求密码"，
    /// 屏保启动后用户看到的是屏保界面（而不是黑屏 + 要求密码）。已改为单纯的
    /// `pmset displaysleepnow` —— 等价于 `sleepDisplay` 命令本身。
    ///
    /// 调用方在 UI 上要明确告诉用户：「锁屏」依赖系统设置里已勾选"立即要求密码"。
    /// 否则本命令只关屏，不要求输密码。
    private func lockScreen() -> HelperResponse {
        let sleep = runProcess("/usr/bin/pmset", ["displaysleepnow"])
        if sleep.status != 0 {
            let detail = sleep.output.trimmingCharacters(in: .whitespacesAndNewlines)
            logLine("lockScreen: displaysleepnow 失败 \(detail)")
            return .failure("pmset displaysleepnow 失败：\(detail)")
        }
        logLine("lockScreen ok (= displaysleepnow)")
        return .ok("显示器已关；若系统设置里开启了「立即要求密码」，macOS 会同时要求输入密码")
    }

    // MARK: - 进程优先级 nice（v1.6 起）

    /// 读一组 pid 的 nice。
    /// payload 形如 `nice:<pid>=<value>;...`；读不到记成 `missing:<pid>`。
    private func getProcessNice(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["pids"] else {
            return .failure("缺少 pids 参数")
        }
        let pids = parsePids(raw)
        guard !pids.isEmpty else { return .failure("pids 为空或无法解析") }
        guard pids.count <= ProcessGuard.maximumRootCount else {
            return .failure("一次最多接受 \(ProcessGuard.maximumRootCount) 个 pid")
        }

        var payload: [String: String] = [:]
        for pid in pids {
            if let value = ProcessPriority.nice(of: pid) {
                payload["nice:\(pid)"] = String(value)
            } else {
                payload["missing:\(pid)"] = "1"
            }
        }
        return .ok("已读 \(pids.count) 个进程的 nice", payload: payload)
    }

    /// 改一个进程的 nice。
    ///
    /// 校验流程（与 terminateProcesses 同模式）：
    ///   1. 解析 pid 与 value；
    ///   2. 自己重新抓快照，读出 RunningProcess；
    ///   3. 走 `ProcessGuard.niceRefusalReason` 判定；命中即拒绝；
    ///   4. 调用 `ProcessPriority.setNice`（POSIX setpriority）；
    ///   5. 失败时不重试（避免「设了又改回去」语义不清）。
    private func setProcessNice(_ request: HelperRequest) -> HelperResponse {
        guard let rawPid = request.arguments["pid"], let pid = pid_t(rawPid) else {
            return .failure("缺少或非法的 pid 参数")
        }
        guard let rawValue = request.arguments["value"],
              let value = NiceLevel.parse(rawValue) else {
            return .failure("缺少或非法的 value 参数（应为 [-20, 19] 整数）")
        }

        let snapshot = ProcessInventory.snapshot()
        guard let process = snapshot.first(where: { $0.pid == pid }) else {
            return .failure("找不到 pid \(pid)（可能已退出）")
        }

        if let reason = ProcessGuard.niceRefusalReason(for: process) {
            logLine("setProcessNice 拒绝 pid=\(pid) \(process.name)：\(reason)")
            return .failure("\(reason)；Deep Sleep 不会改系统进程的 nice")
        }

        switch ProcessPriority.setNice(value, of: pid) {
        case .success(let verified):
            logLine("setProcessNice pid=\(pid) \(process.name) → \(verified)")
            return .ok("已将 \(process.name) 的 nice 设为 \(NiceLevel.format(verified))",
                       payload: ["pid": "\(pid)", "value": "\(verified)"])
        case .failure(let reason):
            logLine("setProcessNice 失败 pid=\(pid) \(process.name)：\(reason)")
            return .failure("改 nice 失败：\(reason)")
        }
    }

    /// **批量**改一组进程的 nice（智能进程调度用）。
    ///
    /// 参数 `assignments` = `pid=value` 列表，逗号分隔。
    ///
    /// 校验流程与单条版**完全一致**，逐条独立判断：
    ///   1. 自己重新抓快照（只抓一次，不是每个 pid 抓一次）；
    ///   2. 逐条走 `ProcessGuard.niceRefusalReason`；
    ///   3. 逐条 `ProcessPriority.setNice`，失败不影响其它条目。
    ///
    /// 为什么**不信**调用方给的裁决结果：应用侧的规则引擎已经把结论算好了，
    /// 但调用方是可以被伪造的 —— 别人可以直接构造协议包打这个 socket。
    /// 所以「能不能改」必须在**执行点**重新判一次，用助手自己看到的进程状态。
    /// 助手是 root，它看到的东西比应用多（比如 `/proc` 之外的 uid）。
    ///
    /// 返回 payload：
    ///   `applied:<pid>=<value>`   改成功（value 是回读到的真实值）
    ///   `skipped:<pid>`          拒绝或读不到，没改
    ///   `reason:<pid>=<理由>`     附带的理由
    private func setProcessNiceBatch(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["assignments"] else {
            return .failure("缺少 assignments 参数")
        }

        // 解析 `pid=value` 列表。解析不出来的条目直接丢，不让它影响别的条目。
        var assignments: [(pid: pid_t, value: Int)] = []
        for piece in raw.split(separator: ",") {
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            guard let separator = trimmed.lastIndex(of: "=") else { continue }
            let pidText = String(trimmed[trimmed.startIndex..<separator])
            let valueText = String(trimmed[trimmed.index(after: separator)...])
            guard let pid = pid_t(pidText), let value = NiceLevel.parse(valueText) else { continue }
            assignments.append((pid: pid, value: value))
        }

        guard !assignments.isEmpty else {
            return .failure("assignments 为空或无法解析")
        }
        guard assignments.count <= ProcessGuard.maximumRootCount else {
            return .failure("一次最多接受 \(ProcessGuard.maximumRootCount) 个 pid")
        }

        // 快照只抓一次 —— 每个 pid 抓一次的话，十几条就要十几秒。
        let snapshot = ProcessInventory.snapshot()
        let byPID = Dictionary(snapshot.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })

        var payload: [String: String] = [:]
        var applied = 0
        var skipped = 0

        for assignment in assignments {
            let pid = assignment.pid

            guard let process = byPID[pid] else {
                payload["skipped:\(pid)"] = "1"
                payload["reason:\(pid)"] = "找不到 pid \(pid)（可能已退出）"
                skipped += 1
                continue
            }

            if let reason = ProcessGuard.niceRefusalReason(for: process) {
                logLine("setProcessNiceBatch 拒绝 pid=\(pid) \(process.name)：\(reason)")
                payload["skipped:\(pid)"] = "1"
                payload["reason:\(pid)"] = reason
                skipped += 1
                continue
            }

            switch ProcessPriority.setNice(assignment.value, of: pid) {
            case .success(let verified):
                logLine("setProcessNiceBatch pid=\(pid) \(process.name) → \(verified)")
                payload["applied:\(pid)"] = String(verified)
                applied += 1
            case .failure(let reason):
                logLine("setProcessNiceBatch 失败 pid=\(pid) \(process.name)：\(reason)")
                payload["skipped:\(pid)"] = "1"
                payload["reason:\(pid)"] = reason.description
                skipped += 1
            }
        }

        payload["appliedCount"] = String(applied)
        payload["skippedCount"] = String(skipped)
        return .ok("已改 \(applied) 个进程，跳过 \(skipped) 个", payload: payload)
    }

    // MARK: - Plist 特权读写（v1.15 起）

    /// 特权 plist 允许读写的目录白名单。
    ///
    /// 只有这两个目录。加目录等于放宽 root 权限的边界，要单独审。
    private static let privilegedPlistDirectories = [
        "/Library/LaunchDaemons/",
        "/Library/LaunchAgents/"
    ]

    /// 校验一个路径是否可以走特权读写。
    ///
    /// 三件事一起查：
    ///   1. 是绝对路径且已规范化（`standardizedFileURL` 把 `..` 解析掉，
    ///      防止 `/Library/LaunchDaemons/../../etc/passwd` 这类穿越）；
    ///   2. 落在白名单目录里；
    ///   3. 扩展名是 `.plist`。
    private func privilegedPlistURL(_ raw: String) -> (url: URL, reason: String)? {
        guard raw.hasPrefix("/") else {
            return (URL(fileURLWithPath: "/"), "路径必须是绝对路径")
        }
        let url = URL(fileURLWithPath: raw).standardizedFileURL
        let path = url.path

        guard path.hasSuffix(".plist") else {
            return (url, "只接受 .plist 文件")
        }
        guard Self.privilegedPlistDirectories.contains(where: { path.hasPrefix($0) }) else {
            return (url, "路径不在允许的目录里（只允许 /Library/LaunchDaemons 与 /Library/LaunchAgents）")
        }
        // 规范化之后再确认一次没有跑出白名单（`standardizedFileURL` 已经
        // 解析掉 `..`，这一步是防止大小写/符号链接层面的花招）。
        let resolved = url.resolvingSymlinksInPath().path
        guard Self.privilegedPlistDirectories.contains(where: { resolved.hasPrefix($0) }) else {
            return (url, "路径解析后不在允许的目录里")
        }
        return nil
    }

    /// 读一个特权 plist 的原始字节。
    private func readPrivilegedPlist(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["path"] else {
            return .failure("缺少 path 参数")
        }
        if let rejection = privilegedPlistURL(raw) {
            logLine("readPrivilegedPlist 拒绝 \(raw)：\(rejection.reason)")
            return .failure("读取被拒绝：\(rejection.reason)")
        }
        let url = URL(fileURLWithPath: raw).standardizedFileURL

        guard let data = try? Data(contentsOf: url) else {
            logLine("readPrivilegedPlist 读不到 \(url.path)")
            return .failure("读取失败：读不到 \(url.path)（可能不存在或权限不足）")
        }
        logLine("readPrivilegedPlist ok \(url.path) bytes=\(data.count)")
        return .ok("已读取 \(data.count) 字节", payload: [
            "data": data.base64EncodedString(),
            "bytes": String(data.count)
        ])
    }

    /// 写一个特权 plist。
    private func writePrivilegedPlist(_ request: HelperRequest) -> HelperResponse {
        guard let raw = request.arguments["path"] else {
            return .failure("缺少 path 参数")
        }
        guard let encoded = request.arguments["data"],
              let data = Data(base64Encoded: encoded) else {
            return .failure("缺少或非法的 data 参数（应为 base64）")
        }
        if let rejection = privilegedPlistURL(raw) {
            logLine("writePrivilegedPlist 拒绝 \(raw)：\(rejection.reason)")
            return .failure("写入被拒绝：\(rejection.reason)")
        }
        let url = URL(fileURLWithPath: raw).standardizedFileURL

        // 内容必须是一个合法的 plist 字典。
        //
        // 为什么必须在助手侧再验一遍：写坏的 launchd plist 会让服务起不来，
        // 而且用户多半不会立刻发现。应用侧说「这是合法 plist」不作数。
        guard let root = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? [String: Any] else {
            logLine("writePrivilegedPlist 拒绝 \(url.path)：内容不是合法的 plist 字典")
            return .failure("写入被拒绝：内容不是合法的 plist 字典")
        }
        // launchd 作业必须有 Label，否则加载时会报错。
        if url.path.hasPrefix("/Library/Launch") {
            guard let label = root["Label"] as? String, !label.isEmpty else {
                logLine("writePrivilegedPlist 拒绝 \(url.path)：缺少 Label")
                return .failure("写入被拒绝：launchd 作业必须有非空的 Label")
            }
        }

        let fm = FileManager.default
        let original = fm.fileExists(atPath: url.path) ? (try? Data(contentsOf: url)) ?? Data() : Data()

        // 备份。
        let backup = URL(fileURLWithPath: url.path + ".deepsleep.bak")
        try? original.write(to: backup)

        // 同目录临时文件 + rename（rename 在同一卷内是原子的）。
        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).deepsleep.tmp.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }

        guard fm.createFile(atPath: tmp.path, contents: data) else {
            logLine("writePrivilegedPlist 无法创建临时文件 \(tmp.path)")
            return .failure("写入失败：无法创建临时文件")
        }
        // launchd 要求 plist 属主 root:wheel、权限 0644，否则拒绝加载。
        try? fm.setAttributes([
            .posixPermissions: NSNumber(value: 0o644),
            .ownerAccountName: "root",
            .groupOwnerAccountName: "wheel"
        ], ofItemAtPath: tmp.path)

        guard rename(tmp.path, url.path) == 0 else {
            let detail = String(cString: strerror(errno))
            logLine("writePrivilegedPlist rename 失败 \(url.path)：\(detail)")
            return .failure("写入失败：替换文件出错（\(detail)）")
        }

        // 回读校验。不一致就把原内容写回去。
        guard let written = try? Data(contentsOf: url), written == data else {
            try? original.write(to: url)
            try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o644)], ofItemAtPath: url.path)
            logLine("writePrivilegedPlist 回读不一致，已回滚 \(url.path)")
            return .failure("写入后校验不一致，已回滚原文件")
        }

        logLine("writePrivilegedPlist ok \(url.path) bytes=\(data.count)")
        return .ok("已写入并校验 \(data.count) 字节", payload: ["bytes": String(data.count)])
    }

    /// 读一次 CPU 温度。算法与事实借鉴自 dkorunic/iSMC（GPL-3.0），
    /// 见 `SMCTemperature.swift` 顶部的借鉴声明。本助手仍是 MIT,
    /// 不混 GPL 代码。
    private func getCPUTemperature() -> HelperResponse {
        let reader = SMCTemperature()
        do {
            let sample = try reader.readSample()
            if !sample.hasAnyReading {
                // SMC 接口开了但所有 key 都读不到 —— 通常是固件版本不匹配
                // 平台型号。返回 success=true + payload 都是空,让应用侧
                // 用「没数据」分支(不是「命令失败」)。
                logLine("getCPUTemperature: SMC 开了但所有 key 读不到")
                return .ok("smc read", payload: sample.encode())
            }
            let parts: [String] = [
                sample.maxC.map { String(format: "max=%.2f", $0) },
                sample.averageC.map { String(format: "avg=%.2f", $0) },
                sample.aggregateC.map { String(format: "agg=%.2f", $0) },
            ].compactMap { $0 }
            logLine("getCPUTemperature: \(parts.joined(separator: " "))")
            return .ok("smc read", payload: sample.encode())
        } catch let error as SMCTemperature.SMCError {
            logLine("getCPUTemperature failed: \(error)")
            return .failure("无法读取 SMC：\(error)")
        } catch {
            logLine("getCPUTemperature unexpected: \(error)")
            return .failure("读取 CPU 温度失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 风扇控制（v1.9 起）

    /// 读风扇实时状态。
    ///
    /// 本机读不到风扇键时返回失败而不是空列表 —— 调用方要能区分
    /// 「这台机器没风扇」和「读失败了」。
    private func getFanState() -> HelperResponse {
        do {
            let state = try SMCFanControl.shared.readState()
            let emergency = SMCFanControl.shared.emergencyState
            var payload = state.encode()
            payload["emergency"] = emergency.isEngaged ? "1" : "0"
            let summary = state.fans
                .map { "fan\($0.index) \($0.currentRPM)rpm/\($0.minRPM)-\($0.maxRPM)\($0.isManual ? " 手动" : " 自动")" }
                .joined(separator: "，")
            return .ok("\(state.fans.count) 个风扇：\(summary)", payload: payload)
        } catch {
            logLine("getFanState 失败：\(error)")
            return .failure("\(error)")
        }
    }

    /// 写风扇转速。
    ///
    /// 门禁、租约、90°C 兜底判定全部在 `SMCFanControl.setSpeed` 里执行 ——
    /// 命令层只做参数解析，避免「换一个入口就绕过检查」。
    private func setFanSpeed(_ request: HelperRequest) -> HelperResponse {
        guard let rawFan = request.arguments["fan"], let fan = Int(rawFan) else {
            return .failure("缺少或非法的 fan 参数（应为风扇序号，0 起）")
        }
        guard let rawRPM = request.arguments["rpm"], let rpm = Int(rawRPM) else {
            return .failure("缺少或非法的 rpm 参数（应为整数，0 = 交回系统自动控制）")
        }
        guard fan >= 0 else { return .failure("fan 不能是负数") }
        guard rpm >= 0 else { return .failure("rpm 不能是负数（0 = 交回系统自动控制）") }

        let lease = Int(request.arguments["lease"] ?? "") ?? FanControl.leaseSeconds
        guard lease >= 0 else { return .failure("lease 不能是负数") }
        guard lease <= 3600 else { return .failure("lease 不能超过 3600 秒") }

        let reason = request.arguments["reason"]

        do {
            let result = try SMCFanControl.shared.setSpeed(
                fan: fan, rpm: rpm, leaseSeconds: lease, reason: reason)
            let message = rpm == 0
                ? "fan \(fan) 已交回系统自动控制"
                : "fan \(fan) 目标 \(result.targetRPM) RPM（实际 \(result.actualRPM) RPM，租约 \(lease)s）"
            return .ok(message, payload: result.encode())
        } catch {
            logLine("setFanSpeed 失败 fan=\(fan) rpm=\(rpm)：\(error)")
            return .failure("\(error)")
        }
    }

    /// 读全部温度传感器。
    private func getTemperatureSnapshot() -> HelperResponse {
        do {
            let snapshot = try SMCTemperatureIOHID().readSnapshot()
            let hottest = snapshot.maxCelsius.map { String(format: "%.2f", $0) } ?? "n/a"
            logLine("getTemperatureSnapshot：\(snapshot.readings.count) 个传感器，最高 \(hottest)°C")
            return .ok("\(snapshot.readings.count) 个传感器，最高 \(hottest)°C",
                       payload: snapshot.encode())
        } catch {
            logLine("getTemperatureSnapshot 失败：\(error)")
            return .failure("\(error)")
        }
    }

    /// 所有风扇交回系统自动控制（应用退出 / 启动兜底）。
    private func releaseFanControl() -> HelperResponse {
        do {
            try SMCFanControl.shared.releaseAll()
            return .ok("所有风扇已交回系统自动控制")
        } catch {
            logLine("releaseFanControl 失败：\(error)")
            return .failure("\(error)")
        }
    }

    /// 同步免责声明同意状态。
    ///
    /// 撤回同意（accepted=false）时**先**把风扇交回自动、**再**落盘，
    /// 否则会出现「已标记未同意，但风扇还停在手动模式」这种没人能收回的状态。
    private func setFanDisclaimerAccepted(_ request: HelperRequest) -> HelperResponse {
        let raw = (request.arguments["accepted"] ?? "").lowercased()
        guard raw == "true" || raw == "false" || raw == "1" || raw == "0" else {
            return .failure("accepted 必须是 true / false")
        }
        let accepted = (raw == "true" || raw == "1")

        if !accepted {
            // 绕过门禁直接释放：这一步必须在落盘之前，且不能因「未同意」被拒。
            do {
                try SMCFanControl.shared.releaseAll(reason: "撤回免责声明同意")
            } catch {
                logLine("撤回同意时交回风扇控制失败：\(error)")
            }
        }

        do {
            try FanDisclaimer.shared.setAccepted(accepted)
            logLine("setFanDisclaimerAccepted → \(accepted)")
            return .ok(accepted
                ? "已记录：用户同意风扇控制免责声明（v\(FanControl.disclaimerVersion)）"
                : "已记录：用户撤回风扇控制免责声明同意，风扇已交回系统自动控制")
        } catch {
            logLine("setFanDisclaimerAccepted 落盘失败：\(error)")
            return .failure("\(error)")
        }
    }

    // MARK: - 排定唤醒增强（v1.9 起）

    /// 读系统当前所有排定项。
    ///
    /// `pmset -g sched` 不需要 root，但统一放助手侧，避免应用再写一份解析。
    private func listScheduledEvents() -> HelperResponse {
        let result = runProcess("/usr/bin/pmset", ["-g", "sched"])
        guard result.status == 0 else {
            let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure("pmset -g sched 失败：\(detail)")
        }

        let entries = Self.parseScheduledEvents(result.output)
        return .ok(entries.isEmpty ? "没有排定项" : "\(entries.count) 条排定项",
                   payload: [
                       "entries": entries.joined(separator: ","),
                       "count": "\(entries.count)"
                   ])
    }

    /// 排定一次唤醒，带 owner 标记。
    private func scheduleWakeWithOwner(_ request: HelperRequest) -> HelperResponse {
        guard let date = request.arguments["date"], !date.isEmpty else {
            return .failure("缺少 date 参数（格式 MM/dd/yy HH:mm:ss）")
        }
        guard Self.isValidScheduleDate(date) else {
            return .failure("date 必须是合法日期时间，格式 MM/dd/yy HH:mm:ss（收到：\(date)）")
        }

        let owner = request.arguments["owner"] ?? "Deep Sleep"
        guard Self.isValidOwner(owner) else {
            return .failure("owner 只能是 1–64 个可打印字符（不含引号与换行）")
        }

        // 参数数组直传，不拼 shell 字符串 —— 注入无从谈起。
        let result = runProcess("/usr/bin/pmset", ["schedule", "wake", date, owner])
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else {
            logLine("scheduleWakeWithOwner 失败 date=\(date) owner=\(owner)：\(detail)")
            return .failure("排定唤醒失败：\(detail)")
        }
        logLine("scheduleWakeWithOwner ok date=\(date) owner=\(owner)")
        return .ok("已排定唤醒：\(date)（owner：\(owner)）")
    }

    /// 按条取消排定项。
    ///
    /// 刻意**不做** `cancelall` —— 那会连别的程序排的唤醒一起取消。
    private func cancelScheduledEvent(_ request: HelperRequest) -> HelperResponse {
        guard let date = request.arguments["date"], !date.isEmpty else {
            return .failure("缺少 date 参数（格式 MM/dd/yy HH:mm:ss；应与 listScheduledEvents 返回的 when 一致）")
        }
        guard Self.isValidScheduleDate(date) else {
            return .failure("date 必须是合法日期时间（收到：\(date)）")
        }

        let kind = request.arguments["kind"] ?? "wake"
        guard Self.allowedScheduleKinds.contains(kind) else {
            return .failure("kind 必须是 \(Self.allowedScheduleKinds.joined(separator: " / ")) 之一")
        }

        let result = runProcess("/usr/bin/pmset", ["schedule", "cancel", kind, date])
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else {
            logLine("cancelScheduledEvent 失败 kind=\(kind) date=\(date)：\(detail)")
            return .failure("取消排定失败：\(detail)")
        }
        logLine("cancelScheduledEvent ok kind=\(kind) date=\(date)")
        return .ok("已取消排定：\(kind) @ \(date)")
    }

    /// 循环排定唤醒（每周固定几天、固定时刻）。
    private func scheduleRepeatWake(_ request: HelperRequest) -> HelperResponse {
        guard let weekdays = request.arguments["weekdays"], !weekdays.isEmpty else {
            return .failure("缺少 weekdays 参数（M T W R F S U 的子集，例如 MTWRF）")
        }
        guard Self.isValidWeekdays(weekdays) else {
            return .failure("weekdays 只能由 M/T/W/R/F/S/U 组成且不能重复（收到：\(weekdays)）")
        }

        guard let time = request.arguments["time"], !time.isEmpty else {
            return .failure("缺少 time 参数（格式 HH:mm:ss）")
        }
        guard Self.isValidTimeOfDay(time) else {
            return .failure("time 必须是合法的 HH:mm:ss（收到：\(time)）")
        }

        let result = runProcess("/usr/bin/pmset", ["repeat", "wake", weekdays, time])
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else {
            logLine("scheduleRepeatWake 失败 weekdays=\(weekdays) time=\(time)：\(detail)")
            return .failure("循环排定失败：\(detail)")
        }
        logLine("scheduleRepeatWake ok weekdays=\(weekdays) time=\(time)")
        return .ok("已循环排定：每周 \(weekdays) \(time) 唤醒")
    }

    /// 取消全部循环排定。
    private func cancelRepeatWake() -> HelperResponse {
        let result = runProcess("/usr/bin/pmset", ["repeat", "cancel"])
        let detail = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0 else {
            logLine("cancelRepeatWake 失败：\(detail)")
            return .failure("取消循环排定失败：\(detail)")
        }
        logLine("cancelRepeatWake ok")
        return .ok("已取消全部循环排定")
    }

    // MARK: - 排定项解析与校验

    /// `pmset schedule` 接受的类型。白名单，不接受任意字符串。
    private static let allowedScheduleKinds = ["wake", "sleep", "shutdown", "poweron", "restart"]

    /// 解析 `pmset -g sched` 输出。
    ///
    /// 实测格式（docs/SMC.md / 协议契约 §10）：
    /// ```
    /// Scheduled power events:
    ///  [0]  wake at 10/28/2026 03:17:00 by 'pmset'
    /// ```
    /// 没有排定项时输出为空（本机实测：连表头都不打印）。
    /// 每条转成 `kind|when|owner`，与协议契约的记录格式一致。
    static func parseScheduledEvents(_ output: String) -> [String] {
        var entries: [String] = []

        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let text = line.trimmingCharacters(in: .whitespaces)
            // 只要带序号前缀的行：[0]  wake at ...
            guard let bracketStart = text.firstIndex(of: "["),
                  let bracketEnd = text.firstIndex(of: "]"),
                  bracketStart < bracketEnd,
                  text[bracketStart..<bracketEnd].dropFirst().allSatisfy(\.isNumber) else {
                continue
            }

            var body = text[text.index(after: bracketEnd)...]
                .trimmingCharacters(in: .whitespaces)

            // "wake at 10/28/2026 03:17:00 by 'pmset'"
            guard let atRange = body.range(of: " at ") else { continue }
            let kind = String(body[body.startIndex..<atRange.lowerBound])
                .trimmingCharacters(in: .whitespaces)
            guard !kind.isEmpty else { continue }

            body = String(body[atRange.upperBound...])

            var when = body.trimmingCharacters(in: .whitespaces)
            var owner = ""

            if let byRange = when.range(of: " by '") {
                var tail = String(when[byRange.upperBound...])
                when = String(when[when.startIndex..<byRange.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                if tail.hasSuffix("'") { tail.removeLast() }
                owner = tail
            }

            // 字段分隔用 |、记录分隔用 ,，所以这两个字符不能出现在字段里。
            let safeWhen = when.replacingOccurrences(of: "|", with: "/")
                .replacingOccurrences(of: ",", with: " ")
            let safeOwner = owner.replacingOccurrences(of: "|", with: "/")
                .replacingOccurrences(of: ",", with: " ")

            entries.append("\(kind)|\(safeWhen)|\(safeOwner)")
        }

        return entries
    }

    /// 校验 `MM/dd/yy HH:mm:ss`（也接受 4 位年份，`pmset -g sched` 输出的就是 4 位）。
    static func isValidScheduleDate(_ value: String) -> Bool {
        isValidDate(value, formats: ["MM/dd/yy HH:mm:ss", "MM/dd/yyyy HH:mm:ss"])
    }

    /// 校验 `HH:mm:ss`。
    static func isValidTimeOfDay(_ value: String) -> Bool {
        isValidDate(value, formats: ["HH:mm:ss"])
    }

    /// 严格日期校验：格式匹配 + 字段范围合法 + 往返一致（挡掉 02/30、25:00 这类）。
    private static func isValidDate(_ value: String, formats: [String]) -> Bool {
        // 先挡掉多行 / 控制字符：参数会进 argv，别让换行混进去。
        guard !value.isEmpty, value.count <= 32,
              value.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) else {
            return false
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.isLenient = false

        for format in formats {
            formatter.dateFormat = format
            guard let date = formatter.date(from: value) else { continue }
            // 往返一致：DateFormatter 对 "02/30/26" 这类可能滚到下个月，规范化后不等于原值就拒绝。
            if formatter.string(from: date) == value { return true }
        }
        return false
    }

    /// owner 校验：可打印 ASCII，1–64 字符，不含引号 / 反斜杠 / 换行。
    static func isValidOwner(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 64 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value < 0x7F
                && scalar != "'" && scalar != "\"" && scalar != "\\"
        }
    }

    /// weekdays 校验：只能是 MTWRFSU 的子集，且不能重复。
    static func isValidWeekdays(_ value: String) -> Bool {
        let allowed = Set("MTWRFSU")
        guard !value.isEmpty, value.count <= 7 else { return false }
        var seen = Set<Character>()
        for character in value {
            guard allowed.contains(character) else { return false }
            guard seen.insert(character).inserted else { return false }
        }
        return true
    }

    /// 卸载：写入一个延迟脚本，让本进程退出后再删除文件与 launchd 任务。
    private func uninstallSelf() {
        let script = """
        #!/bin/sh
        sleep 1
        /bin/launchctl bootout system/\(HelperConstants.label) 2>/dev/null || true
        /bin/rm -f '\(HelperConstants.socketPath)'
        /bin/rm -f '\(HelperConstants.installedHelperPath)'
        /bin/rm -f '\(HelperConstants.launchDaemonPath)'
        /bin/rm -f '\(HelperConstants.logPath)'
        /bin/rm -f /tmp/com.skyc8266.deepsleep.uninstall.sh
        """
        let path = "/tmp/com.skyc8266.deepsleep.uninstall.sh"
        try? script.write(toFile: path, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [path]
        try? process.run()

        assertions.releaseAll()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) {
            exit(0)
        }
    }

    // MARK: - /etc/hosts（v1.7 起）

    /// `/etc/hosts` 的路径。SIP 保护到只允许 root 写入；
    /// macOS 上即便 root 写入，路径也由 launchd 缓存，`dscacheutil -flushcache`
    /// 不是助手的工作 —— 调用方在写入后会自行决定要不要 flush。
    private static let hostsPath = "/etc/hosts"

    /// 同目录的备份路径。命名固定，方便用户排查时找到最近一次改之前的原文。
    private static let hostsBackupPath = "/etc/hosts.deepsleep.bak"

    /// 读取 hosts。任何 uid 都能读（读取不做白名单 —— 否则 root 装的本工具
    /// 自己读 hosts 也会被自己写的白名单挡掉，没有意义）。
    private func readHosts(_ request: HelperRequest) -> HelperResponse {
        guard let content = try? String(contentsOfFile: Self.hostsPath, encoding: .utf8) else {
            logLine("readHosts 失败")
            return .failure("无法读取 \(Self.hostsPath)（编码必须是 UTF-8）")
        }
        return .ok("hosts read", payload: [
            "content": content,
            "length": "\(content.utf8.count)"
        ])
    }

    // MARK: - 邻居表

    /// 单个来源最多回传多少个字符。
    ///
    /// 协议帧上限是 4MB（见 `Shared/UnixSocket.swift` 的 `readFrame`）。
    /// 正常机器上 `arp -a` + `arp -l -a` + `netstat -rn -f inet` 加起来
    /// 也就几十 KB；这里留的余量足够大，正常输出不会被截断，同时保证
    /// 帧不会因为某个来源异常膨胀而撑爆。
    private static let neighborOutputLimit = 256 * 1024

    /// 读邻居表的原始文本。
    ///
    /// 为什么要有这条命令：macOS 的「本地网络隐私」按**归属应用**决定谁能读
    /// 邻居缓存。Deep Sleep.app 自己起的 `arp -a` 会返回 0 行、退出码 0、
    /// 也不报错（实测：同一台机器，shell / python3 / osascript 里都有内容，
    /// 第三方编译出的裸二进制里一律为空）。助手是 root 的 LaunchDaemon，
    /// 不在 App 的那个上下文里，所以能读到 App 读不到的那份邻居表。
    ///
    /// **纯只读**：这三个命令都只读内核缓存，不写文件、不改任何系统状态。
    ///
    /// **不解析**：返回的是原文，解析在应用侧做（见
    /// `DeepSleep/Core/WakeOnLANService.swift` 的 `parseClassicARP` /
    /// `parseNeighborTable` / `parseNetstatNeighbors`）。理由：解析函数要能被
    /// 普通权限的单测直接覆盖，不能要求 root 也不能要求网络。
    private func readNeighborTable() -> HelperResponse {
        struct Source {
            let key: String
            let path: String
            let arguments: [String]
        }
        let sources = [
            Source(key: "arp", path: "/usr/sbin/arp", arguments: ["-a"]),
            Source(key: "neighbor", path: "/usr/sbin/arp", arguments: ["-l", "-a"]),
            Source(key: "routes", path: "/usr/sbin/netstat", arguments: ["-rn", "-f", "inet"])
        ]

        var payload: [String: String] = [:]
        var errors: [String] = []
        for source in sources {
            let result = runProcess(source.path, source.arguments)
            guard result.status == 0 else {
                errors.append("\(source.path) \(source.arguments.joined(separator: " ")) 退出码 \(result.status)")
                continue
            }
            payload[source.key] = Self.truncateNeighborOutput(result.output)
        }

        guard !payload.isEmpty else {
            logLine("readNeighborTable 失败：\(errors.joined(separator: "；"))")
            return .failure("读取邻居表失败：\(errors.joined(separator: "；"))")
        }
        if !errors.isEmpty {
            logLine("readNeighborTable 部分来源失败：\(errors.joined(separator: "；"))")
        }
        return .ok("neighbor table", payload: payload)
    }

    /// 截断过长的一段输出。
    private static func truncateNeighborOutput(_ text: String) -> String {
        text.count <= neighborOutputLimit ? text : String(text.prefix(neighborOutputLimit))
    }

    /// 写入 hosts。**关键安全检查**：调用方 uid 必须在 hosts 白名单内
    /// （空白名单 → 放行任何 uid）。先备份原文，再写新内容，最后强制恢复
    /// `root:wheel` + `0644`，避免被任意调用方改成可执行。
    private func writeHosts(_ request: HelperRequest) -> HelperResponse {
        guard let callerUID = request.callerUID else {
            return .failure("助手内部错误：callerUID 未填写")
        }
        let snapshot = HostsAllowedEditors.load()
        guard HostsAllowedEditors.isAllowed(uid: Int(callerUID), snapshot: snapshot) else {
            logLine("writeHosts 拒绝 uid=\(callerUID)：不在白名单")
            return .failure("uid \(callerUID) 不在 hosts 编辑白名单内，请先在「Hosts 编辑」页加入白名单")
        }
        guard let raw = request.arguments["content"], !raw.isEmpty else {
            return .failure("缺少或为空的 content 参数")
        }
        guard raw.data(using: .utf8) != nil else {
            return .failure("content 必须是合法的 UTF-8 字符串")
        }
        // 内容大小上限：避免调用方塞超大字符串。
        // 64 KB 对 hosts 已经远超正常（系统默认 < 1 KB）。
        guard raw.utf8.count <= 64 * 1024 else {
            return .failure("content 超过 64 KB 上限")
        }

        // 备份当前文件 —— 写失败时手动回滚；写成功时也保留一份以便排查。
        do {
            if FileManager.default.fileExists(atPath: Self.hostsBackupPath) {
                try? FileManager.default.removeItem(atPath: Self.hostsBackupPath)
            }
            try FileManager.default.copyItem(
                atPath: Self.hostsPath, toPath: Self.hostsBackupPath)
        } catch {
            logLine("writeHosts 备份失败：\(error.localizedDescription)")
            return .failure("备份 \(Self.hostsPath) 失败：\(error.localizedDescription)")
        }

        // 写新内容。用临时文件 + atomic rename 是惯用做法：
        // rename 在同一文件系统内是原子的，不会出现「半截写入」状态。
        let tempPath = "/tmp/deepsleep.hosts.tmp.\(getpid())"
        do {
            try raw.write(toFile: tempPath, atomically: true, encoding: .utf8)
        } catch {
            logLine("writeHosts 写临时文件失败：\(error.localizedDescription)")
            return .failure("写入临时文件失败：\(error.localizedDescription)")
        }
        // 复制到 /etc/hosts：cp 比 mv 跨设备时更可靠；
        // mv 跨设备会复制 + 删除原文件，留下微秒级窗口期 hosts 不存在。
        let cp = runProcess("/bin/cp", [tempPath, Self.hostsPath])
        try? FileManager.default.removeItem(atPath: tempPath)
        guard cp.status == 0 else {
            logLine("writeHosts cp 失败：\(cp.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            return .failure("写入 \(Self.hostsPath) 失败：\(cp.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        // 强制恢复 owner + mode：调用方不能把 hosts 变成可执行。
        let chown = runProcess("/usr/sbin/chown", ["root:wheel", Self.hostsPath])
        guard chown.status == 0 else {
            logLine("writeHosts chown 失败：\(chown.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            return .failure("恢复 owner 失败：\(chown.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let chmod = runProcess("/bin/chmod", ["0644", Self.hostsPath])
        guard chmod.status == 0 else {
            logLine("writeHosts chmod 失败：\(chmod.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            return .failure("恢复 mode 失败：\(chmod.output.trimmingCharacters(in: .whitespacesAndNewlines))")
        }

        logLine("writeHosts ok caller=\(callerUID) bytes=\(raw.utf8.count)")
        return .ok("已写入 \(Self.hostsPath)，原文件备份在 \(Self.hostsBackupPath)")
    }

    /// 读白名单。读取不需要白名单 —— 否则应用想显示白名单都得先被自己允许。
    private func listHostsEditors(_ request: HelperRequest) -> HelperResponse {
        let snapshot = HostsAllowedEditors.load()
        return .ok("hosts editors", payload: [
            "uids": snapshot.uids.map(String.init).joined(separator: ","),
            "usernames": snapshot.usernames.joined(separator: ",")
        ])
    }

    /// 改白名单。改白名单的权限 = 当前白名单：空白名单时任何人能改（默认）；
    /// 非空白名单时调用方必须在白名单内（防止普通 uid 把自己加进去）。
    private func setHostsEditors(_ request: HelperRequest) -> HelperResponse {
        guard let callerUID = request.callerUID else {
            return .failure("助手内部错误：callerUID 未填写")
        }
        let current = HostsAllowedEditors.load()
        guard HostsAllowedEditors.isAllowed(uid: Int(callerUID), snapshot: current) else {
            logLine("setHostsEditors 拒绝 uid=\(callerUID)")
            return .failure("uid \(callerUID) 当前不在白名单内，无法修改白名单")
        }

        let rawUids = request.arguments["uids"] ?? ""
        let rawUsernames = request.arguments["usernames"] ?? ""
        let newSnapshot = HostsAllowedEditors.Snapshot(
            uids: HostsAllowedEditors.parseUids(rawUids),
            usernames: HostsAllowedEditors.parseUsernames(rawUsernames)
        )

        switch HostsAllowedEditors.save(newSnapshot) {
        case .success:
            logLine("setHostsEditors ok caller=\(callerUID) uids=\(newSnapshot.uids) names=\(newSnapshot.usernames)")
            return .ok("白名单已保存",
                       payload: [
                           "uids": newSnapshot.uids.map(String.init).joined(separator: ","),
                           "usernames": newSnapshot.usernames.joined(separator: ",")
                       ])
        case .failure(let reason):
            logLine("setHostsEditors 失败：\(reason)")
            return .failure("\(reason)")
        }
    }

    // MARK: - 周重启（v1.7.2 起）

    /// 周重启 plist + sudoers 配置：launchd 在指定星期 / 时刻跑 `/usr/bin/sudo -n /sbin/shutdown -r now`。
    ///
    /// 三件东西：
    ///   1. launchd plist 到用户的 `~/Library/LaunchAgents/`
    ///   2. `/etc/sudoers.d/deepsleep-weeklyrestart` 给用户 NOPASSWD 跑 `shutdown -r now`
    ///      （普通用户没有 root 权限直接重启）
    ///   3. 用 `launchctl bootstrap gui/<uid>` 注册 plist
    ///
    /// 卸载：清三件东西。
    private func installWeeklyRestart(_ request: HelperRequest) -> HelperResponse {
        guard let callerUID = request.callerUID else {
            return .failure("助手内部错误：callerUID 未填写")
        }
        guard let weekdayRaw = request.arguments["weekday"],
              let weekday = Int(weekdayRaw),
              (0...6).contains(weekday) else {
            return .failure("weekday 必须是 0–6（0=周日）")
        }
        guard let hourRaw = request.arguments["hour"],
              let hour = Int(hourRaw),
              (0...23).contains(hour) else {
            return .failure("hour 必须是 0–23")
        }
        guard let minuteRaw = request.arguments["minute"],
              let minute = Int(minuteRaw),
              (0...59).contains(minute) else {
            return .failure("minute 必须是 0–59")
        }

        let username = request.arguments["username"] ?? ""

        // 1. sudoers：允许该用户 NOPASSWD 跑 shutdown -r now
        do {
            let sudoersPath = "/etc/sudoers.d/deepsleep-weeklyrestart"
            let body = "# 由 Deep Sleep 助手（v1.7.2 起）写入：仅允许本用户无密码跑 shutdown -r now。\n" +
                "# 任何超出 shutdown -r now 的命令都会被 sudo 拒绝。\n" +
                "\(username) ALL=(root) NOPASSWD: /sbin/shutdown -r now\n"
            try body.write(toFile: sudoersPath, atomically: true, encoding: .utf8)
            // sudoers 文件必须 mode 0440，owner root:root
            let attrs: [FileAttributeKey: Any] = [
                .posixPermissions: 0o440,
                .ownerAccountID: 0
            ]
            try? FileManager.default.setAttributes(attrs, ofItemAtPath: sudoersPath)
        } catch {
            return .failure("写入 sudoers 失败：\(error.localizedDescription)")
        }

        // 2. launchd plist（写到用户自己的 LaunchAgents，不影响其他用户）
        guard let home = homeDirectory(for: callerUID) else {
            return .failure("无法解析用户家目录")
        }
        let agentsDir = "\(home)/Library/LaunchAgents"
        let plistPath = "\(agentsDir)/com.skyc8266.deepsleep.weeklyrestart.plist"
        let plistXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>com.skyc8266.deepsleep.weeklyrestart</string>
            <key>ProgramArguments</key>
            <array>
                <string>/bin/sh</string>
                <string>-c</string>
                <string>exec /usr/bin/sudo -n /sbin/shutdown -r now 'DeepSleep weekly restart'</string>
            </array>
            <key>StartCalendarInterval</key>
            <dict>
                <key>Weekday</key>
                <integer>\(weekday)</integer>
                <key>Hour</key>
                <integer>\(hour)</integer>
                <key>Minute</key>
                <integer>\(minute)</integer>
            </dict>
            <key>RunAtLoad</key>
            <false/>
            <key>StandardOutPath</key>
            <string>\(home)/Library/Logs/com.skyc8266.deepsleep.weeklyrestart.log</string>
            <key>StandardErrorPath</key>
            <string>\(home)/Library/Logs/com.skyc8266.deepsleep.weeklyrestart.log</string>
        </dict>
        </plist>
        """
        do {
            try FileManager.default.createDirectory(
                atPath: agentsDir, withIntermediateDirectories: true)
            try plistXML.write(toFile: plistPath, atomically: true, encoding: .utf8)
            // 改 owner 到该用户（plist 是用户自己的，否则 launchctl bootstrap 会拒）
            try? FileManager.default.setAttributes(
                [.ownerAccountID: callerUID], ofItemAtPath: plistPath)
        } catch {
            return .failure("写入 plist 失败：\(error.localizedDescription)")
        }

        // 3. launchctl bootstrap gui/<uid> 注册
        let label = "gui/\(callerUID)/com.skyc8266.deepsleep.weeklyrestart"
        let bootstrap = Process()
        bootstrap.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootstrap.arguments = ["bootstrap", label, plistPath]
        let pipe = Pipe()
        bootstrap.standardOutput = pipe
        bootstrap.standardError = pipe
        do {
            try bootstrap.run()
            bootstrap.waitUntilExit()
            if bootstrap.terminationStatus != 0 {
                let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(),
                                    encoding: .utf8) ?? ""
                return .failure("launchctl bootstrap 失败：\(output)")
            }
        } catch {
            return .failure("启动 launchctl 失败：\(error.localizedDescription)")
        }

        logLine("installWeeklyRestart ok weekday=\(weekday) hour=\(hour) minute=\(minute) user=\(username)")
        return .ok("周重启已配置：每周\(weekday) \(hour):\(String(format: "%02d", minute))")
    }

    private func uninstallWeeklyRestart(_ request: HelperRequest) -> HelperResponse {
        guard let callerUID = request.callerUID else {
            return .failure("助手内部错误：callerUID 未填写")
        }
        let label = "gui/\(callerUID)/com.skyc8266.deepsleep.weeklyrestart"
        let plistPath: String
        if let home = homeDirectory(for: callerUID) {
            plistPath = "\(home)/Library/LaunchAgents/com.skyc8266.deepsleep.weeklyrestart.plist"
        } else {
            plistPath = ""
        }

        // 先 bootout
        let bootout = Process()
        bootout.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        bootout.arguments = ["bootout", label]
        bootout.standardOutput = Pipe()
        bootout.standardError = Pipe()
        try? bootout.run()
        bootout.waitUntilExit()

        if !plistPath.isEmpty {
            try? FileManager.default.removeItem(atPath: plistPath)
        }
        try? FileManager.default.removeItem(atPath: "/etc/sudoers.d/deepsleep-weeklyrestart")

        logLine("uninstallWeeklyRestart ok")
        return .ok("周重启已取消")
    }

    // MARK: - 证书工具
    //
    // 管理员信任设置（Admin trust domain）必须由带图形界面的应用进程调用
    // SecTrustSettingsSetTrustSettings 弹出管理员授权，后台助手没有可交互的
    // 会话（会返回 -60007），因此这一步放在应用里完成，助手不再提供命令。
}

// MARK: - 服务器

private final class HelperServer {
    private let handler = CommandHandler()
    private let queue = DispatchQueue(label: "com.skyc8266.deepsleep.helper.server", attributes: .concurrent)
    private var listener: Int32 = -1
    private var running = true

    /// 控制台用户缓存，见 currentConsoleUID()。
    private var cachedConsoleUID: uid_t?
    private var consoleCacheAt: UInt64 = 0
    private let consoleLock = NSLock()

    func start() {
        // 只作为诊断输出，不据此决定谁能连 —— 见下面 socket 权限那段。
        if let console = consoleUser() {
            logLine("console user: \(console.name) (uid \(console.uid))")
        } else {
            logLine("启动时还没有控制台用户（开机早期属正常），连接时再判")
        }

        do {
            listener = try UnixSocket.makeListener(at: HelperConstants.socketPath)
        } catch {
            logLine("fatal: 无法创建 socket：\(error.localizedDescription)")
            exit(1)
        }

        // socket 文件对所有人可连，谁有资格发请求由 serve() 里的
        // getpeereid 判定：那个 uid 由内核填写、伪造不了，而且每次连接都现算。
        //
        // 不能在这里 chown 给「启动那一刻的」控制台用户再 chmod 0600。
        // 开机时守护进程比用户登录起得早，那一刻没有控制台用户，
        // 文件就落在 root 名下并锁成 0600，应用（普通用户）从此连不上：
        // 界面显示「已安装但没有响应」，用户只能再输一次管理员密码重装，
        // 而下次开机照旧。权限写在文件模式上，就会被启动时机永久卡住。
        if chown(HelperConstants.socketPath, 0, 0) != 0 {
            logLine("warning: chown socket 失败：\(String(cString: strerror(errno)))")
        }
        if chmod(HelperConstants.socketPath, 0o666) != 0 {
            logLine("warning: chmod socket 失败：\(String(cString: strerror(errno)))")
        }

        logLine("listening on \(HelperConstants.socketPath) (pid \(getpid()))")

        installSignalHandlers()
        startSnapshotWarmer()
        acceptLoop()
    }

    /// 当前控制台用户，最多缓存 2 秒。
    ///
    /// 应用每隔几秒就来一次连接，每次都问一次 SCDynamicStore 没必要；
    /// 但也不能缓存太久 —— 快速切换用户时控制台用户会变。
    private func currentConsoleUID() -> uid_t? {
        consoleLock.lock()
        defer { consoleLock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        if consoleCacheAt != 0, now &- consoleCacheAt < 2_000_000_000 {
            return cachedConsoleUID
        }
        cachedConsoleUID = consoleUser()?.uid
        consoleCacheAt = now
        return cachedConsoleUID
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        signal(SIGPIPE, SIG_IGN)

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            logLine("received SIGTERM, shutting down")
            self?.shutdown()
        }
        termSource.resume()

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            logLine("received SIGINT, shutting down")
            self?.shutdown()
        }
        intSource.resume()
    }

    private func shutdown() {
        running = false
        handler.assertions.releaseAll()
        if listener >= 0 {
            close(listener)
            listener = -1
        }
        unlink(HelperConstants.socketPath)
        exit(0)
    }

    /// 预热进程快照。
    ///
    /// 为什么要有它：全量扫描要 3~5 秒（700+ 进程，每个都要开 Mach task
    /// port 再逐线程问 CPU 时间）。以前是「谁要谁现算」—— App 默认每 3 秒
    /// 要一份，而扫描要 3~5 秒，**请求速率高于服务速率**，助手的队列越滚
    /// 越长：客户端 6 秒超时、数值不刷新，客户端那边每个请求还占着一个线程
    /// 等超时，整个 App 变得极慢、点什么都像没反应。
    ///
    /// 现在改成**助手自己按固定节奏把缓存备好**，客户端来了直接取现成的，
    /// 请求是 O(1) 的，扫描再慢也���会拖累谁。
    private func startSnapshotWarmer() {
        // 两档节奏：
        //   轻量（2.5 秒一次）—— 不取 CPU 计数，几十毫秒，进程列表与内存很新；
        //   全量（15 秒一次）  —— 取 CPU 计数，3~5 秒，是扫描里唯一的大头。
        //
        // 单飞由 actor 自己管（`inFlight`）：上一轮没算完时，这一轮直接返回
        // 现成的缓存，不会再发起一次扫描。
        let light = DispatchSource.makeTimerSource(queue: queue)
        light.schedule(deadline: .now() + 1, repeating: 2.5)
        light.setEventHandler {
            Task.detached {
                _ = await ProcessSnapshotCache.shared.snapshotLight()
            }
        }
        light.resume()

        let full = DispatchSource.makeTimerSource(queue: queue)
        full.schedule(deadline: .now() + 3, repeating: 15)
        full.setEventHandler {
            Task.detached {
                _ = await ProcessSnapshotCache.shared.snapshot()
            }
        }
        full.resume()

        snapshotWarmers = [light, full]
    }

    private var snapshotWarmers: [DispatchSourceTimer] = []

    private func acceptLoop() {
        while running {
            var clientAddr = sockaddr_un()
            var length = socklen_t(MemoryLayout<sockaddr_un>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    accept(listener, sa, &length)
                }
            }

            if client < 0 {
                if errno == EINTR { continue }
                logLine("accept 失败：\(String(cString: strerror(errno)))")
                usleep(100_000)
                continue
            }

            queue.async { [weak self] in
                self?.serve(client)
            }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        UnixSocket.setTimeout(client, seconds: 15)

        // 关键安全检查：只服务当前登录用户与 root。
        guard let credentials = UnixSocket.peerCredentials(client) else {
            logLine("拒绝连接：无法获取对端凭据")
            return
        }
        if credentials.uid != 0 {
            guard let consoleUID = currentConsoleUID() else {
                logLine("拒绝连接：uid \(credentials.uid)，当前没有用户登录")
                _ = try? UnixSocket.sendFrame(client, HelperResponse.failure("当前没有用户登录"))
                return
            }
            guard credentials.uid == consoleUID else {
                logLine("拒绝连接：uid \(credentials.uid) 非控制台用户 \(consoleUID)")
                _ = try? UnixSocket.sendFrame(client, HelperResponse.failure("权限不足"))
                return
            }
        }

        do {
            let request = try UnixSocket.readFrame(client, as: HelperRequest.self)
            var requestWithCaller = request
            requestWithCaller.callerUID = credentials.uid
            logLine("← \(request.command.rawValue) \(request.arguments.isEmpty ? "" : "\(request.arguments)")")
            let response = handler.handle(requestWithCaller)
            try UnixSocket.sendFrame(client, response)
        } catch {
            logLine("处理连接出错：\(error.localizedDescription)")
            _ = try? UnixSocket.sendFrame(client, HelperResponse.failure(error.localizedDescription))
        }
    }
}

// MARK: - 入口

// 只允许 root 运行：非 root 时功能不完整且可能误报成功。
guard geteuid() == 0 else {
    FileHandle.standardError.write(Data("deepsleep-helper 必须以 root 身份运行\n".utf8))
    exit(1)
}

// 助手处理客户端连接与子进程管道时都可能碰到对端已关闭的情况。
// 默认 SIGPIPE 会直接杀死整个守护进程（把这台机器上的 root nginx 变成孤儿），
// 这里在启动任何线程前就忽略它，配合 UnixSocket.sendFrame 的 SO_NOSIGPIPE。
signal(SIGPIPE, SIG_IGN)

// 测试模式：--test-cputemp 触发一次 SMC 读并打印结果后退出。
// 仅供 sudo 手工跑验证,不参与 launchd 启动路径。
if CommandLine.arguments.contains("--test-cputemp") ||
   CommandLine.arguments.contains("--trace-cputemp") {
    let traceMode = CommandLine.arguments.contains("--trace-cputemp")
    do {
        let sample = try SMCTemperature().readSample()
        let fmt: (Double?) -> String = { v in
            if let v { return String(format: "%.2f°C", v) }
            return "n/a"
        }
        print("max=\(fmt(sample.maxC)) avg=\(fmt(sample.averageC)) agg=\(fmt(sample.aggregateC))")
        print("timestamp=\(sample.timestamp)")
        if traceMode {
            // 走 SMCTemperature 的私有 probe,看每个候选 key 的具体失败原因
            let probe = SMCTemperatureProbe()
            let keys = ["TCMz","TCMb","TCDX","TC0F","TC0P","TC0D","TC0c","TC1c","TC0E","TC0H","TC0G","TCAD"]
            print("\n[trace 每个候选 key]")
            print("key    | dataType | size | raw            | reason")
            print("-------|----------|------|----------------|--------")
            for k in keys {
                let r = probe.singleKey(k)
                let rawHex = r.rawBytes.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")
                let line = "\(k.padding(toLength: 6, withPad: " ", startingAt: 0)) | \(r.dataType.padding(toLength: 8, withPad: " ", startingAt: 0)) | \(String(r.dataSize).padding(toLength: 4, withPad: " ", startingAt: 0)) | \(rawHex.padding(toLength: 14, withPad: " ", startingAt: 0)) | \(r.reason)"
                print(line)
            }
        }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("test-cputemp 失败: \(error)\n".utf8))
        exit(2)
    }
}

logLine("=== deepsleep-helper 启动 (protocol v\(HelperConstants.protocolVersion)) ===")

// 风扇控制：启动租约心跳与 90°C 兜底监控，并注册退出时的交回收尾。
// 必须在 HelperServer().start() 之前 —— 心跳要覆盖「助手刚起、应用还没连上」这段窗口。
FanControlBootstrap.start()

HelperServer().start()
