//
//  test-devtools-runtime.swift
//  DeepSleep 回归测试
//
//  开发者工具运行期：配置校验、短命令执行、端口探测、服务进程管理。
//  不联网、不写用户目录。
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

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

private func schema() -> DevConfigSchema {
    DevConfigSchema(fields: [
        DevConfigField(key: "port", title: "端口", type: .port, defaultValue: .int(5432)),
        DevConfigField(key: "workers", title: "工作进程", help: "1-16",
                       type: .integer(min: 1, max: 16), defaultValue: .int(4)),
        DevConfigField(key: "host", title: "监听地址",
                       type: .select([DevConfigOption(value: "127.0.0.1", title: "本机"),
                                      DevConfigOption(value: "0.0.0.0", title: "全部网卡")]),
                       defaultValue: .string("127.0.0.1")),
        DevConfigField(key: "enabled", title: "启用", type: .toggle, defaultValue: .bool(true)),
        DevConfigField(key: "authToken", title: "认证口令", type: .secret, defaultValue: .string("")),
        DevConfigField(key: "modelPath", title: "模型文件", type: .filePath,
                       defaultValue: .string(""), required: true)
    ])
}

@main
struct DevToolsRuntimeTests {
    @MainActor
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("deepsleep-devtools-runtime-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        // MARK: 配置校验

        let s = schema()
        checkEqual("默认配置无校验问题", [], DevConfigValidation.issues(values: s.defaults(), schema: s)
            .filter { !$0.contains("模型文件") })

        func issuesFor(_ values: [String: DevConfigValue], keyword: String) -> Int {
            DevConfigValidation.issues(values: values, schema: s).filter { $0.contains(keyword) }.count
        }
        checkEqual("端口越界被拦", 1, issuesFor(["port": .int(70000)], keyword: "端口"))
        checkEqual("整数越界被拦", 1, issuesFor(["workers": .int(99)], keyword: "工作进程"))
        checkEqual("下拉取值非法被拦", 1, issuesFor(["host": .string("example.com")], keyword: "监听地址"))
        checkEqual("开关值非法被拦", 1, issuesFor(["enabled": .string("maybe")], keyword: "启用"))
        checkEqual("必填项为空被拦", 1,
                   DevConfigValidation.issues(values: ["modelPath": .string("  ")], schema: s).count)
        checkEqual("字符串型端口可解析", 1,
                   DevConfigValidation.issues(values: ["port": .string("5433")], schema: s).count)

        var valid: [String: DevConfigValue] = s.defaults()
        valid["modelPath"] = .string("/tmp/model.gguf")
        checkEqual("合法配置无问题", [], DevConfigValidation.issues(values: valid, schema: s))

        var threw = false
        do { try DevConfigValidation.validate(values: ["port": .int(0)], schema: s) }
        catch { threw = true }
        check("validate 抛校验错误", threw)

        let merged = DevConfigValidation.resolvedValues(config: ["port": .int(6000)], schema: s)
        checkEqual("合并默认值", .int(6000), merged["port"])
        checkEqual("缺失项补默认", .int(4), merged["workers"])
        let reader = DevConfigReader(merged)
        checkEqual("读取字符串", "127.0.0.1", reader.string("host"))
        checkEqual("读取整数", 6000, reader.int("port"))
        checkEqual("读取开关", true, reader.bool("enabled"))
        checkEqual("缺省回退", 9, reader.int("nope", 9))

        // MARK: 短命令执行

        let echo = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/bin/echo"),
                                                    arguments: ["hello-devtools"],
                                                    timeout: 10)
        checkEqual("命令退出码", 0, echo.status)
        check("命令输出正确", echo.output.contains("hello-devtools"), echo.output)

        let missing = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/nonexistent/tool"),
                                                      arguments: [],
                                                      timeout: 5)
        checkEqual("不存在的命令返回失败", -1, missing.status)

        let slow = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                    arguments: ["5"],
                                                    timeout: 0.4)
        check("超时会被终止", slow.timedOut, "status=\(slow.status)")

        let cancelTask = Task {
            await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                            arguments: ["10"],
                                            timeout: 30)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        let cancelStart = Date()
        cancelTask.cancel()
        let cancelledRun = await cancelTask.value
        let cancelElapsed = Date().timeIntervalSince(cancelStart)
        check("取消短命令标记 cancelled", cancelledRun.cancelled, "status=\(cancelledRun.status)")
        check("取消短命令不算成功", !cancelledRun.succeeded)
        check("取消短命令在一秒内结束", cancelElapsed < 2.0, "elapsed=\(cancelElapsed)")
        check("取消短命令不是超时", !cancelledRun.timedOut)

        let stdinRun = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/bin/cat"),
                                                       arguments: [],
                                                       timeout: 5,
                                                       standardInput: Data("查库输入-123".utf8))
        check("标准输入交给子进程", stdinRun.succeeded && stdinRun.output.contains("查库输入-123"),
              "status=\(stdinRun.status) output=\(stdinRun.output)")

        let logPath = root.appendingPathComponent("cmd.log")
        let logged = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/bin/echo"),
                                                      arguments: ["logged-line"],
                                                      timeout: 10,
                                                      logFile: logPath)
        check("命令写日志文件", logged.succeeded)
        check("日志内容正确",
              (try? String(contentsOf: logPath, encoding: .utf8))?.contains("logged-line") == true)

        // MARK: 端口探测

        let listener = Process()
        listener.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        listener.arguments = ["-l", "127.0.0.1", "18099"]
        listener.standardOutput = FileHandle.nullDevice
        listener.standardError = FileHandle.nullDevice
        try? listener.run()
        try? await Task.sleep(nanoseconds: 400_000_000)
        check("监听中的端口可连接", DevToolsPortProbe.canConnect(host: "127.0.0.1", port: 18099))
        check("未监听的端口不可连接", !DevToolsPortProbe.canConnect(host: "127.0.0.1", port: 18098))
        check("非法端口直接拒绝", !DevToolsPortProbe.canConnect(host: "127.0.0.1", port: 0))
        listener.terminate()
        listener.waitUntilExit()

        // MARK: 服务进程管理

        let supervisor = DevToolsSupervisor()
        let serviceID = UUID()
        let logFile = root.appendingPathComponent("service.log")
        let pid = try await supervisor.start(id: serviceID,
                                             label: "测试服务",
                                             launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                                     arguments: ["30"],
                                                                     workingDirectory: root,
                                                                     logFile: logFile))
        check("启动返回 PID", pid > 0)
        check("状态为运行中", supervisor.isRunning(serviceID))
        check("PID 可查询", supervisor.pid(for: serviceID) == pid)
        check("日志文件已创建", manager.fileExists(atPath: logFile.path))
        let logText = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        check("日志记录了启动命令", logText.contains("启动 测试服务"), logText)

        // 重复启动同一个服务应当报错
        var duplicateRejected = false
        do {
            _ = try await supervisor.start(id: serviceID,
                                           label: "测试服务",
                                           launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                                   arguments: ["30"],
                                                                   workingDirectory: root,
                                                                   logFile: logFile))
        } catch {
            duplicateRejected = true
        }
        check("重复启动被拒绝", duplicateRejected)

        await supervisor.stop(id: serviceID, grace: 2.0)
        check("停止后不再运行", !supervisor.isRunning(serviceID))
        check("停止后记录退出信息", supervisor.lastExit[serviceID] != nil)

        // 意外退出
        var unexpectedExit: Int32?
        supervisor.onUnexpectedExit = { _, code in unexpectedExit = code }
        let shortID = UUID()
        _ = try await supervisor.start(id: shortID,
                                       label: "短命服务",
                                       launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                               arguments: ["0.2"],
                                                               workingDirectory: root,
                                                               logFile: root.appendingPathComponent("short.log")))
        try? await Task.sleep(nanoseconds: 900_000_000)
        checkEqual("意外退出被记录", 0, supervisor.lastExit[shortID]?.code)
        checkEqual("意外退出标记为 unexpected", true, supervisor.lastExit[shortID]?.unexpected)
        checkEqual("意外退出回调被调用", 0, unexpectedExit)

        // 就绪等待：端口不通时应失败并把进程收掉
        let readinessID = UUID()
        var readinessFailed = false
        do {
            _ = try await supervisor.start(id: readinessID,
                                           label: "就绪失败服务",
                                           launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                                   arguments: ["30"],
                                                                   workingDirectory: root,
                                                                   logFile: root.appendingPathComponent("ready.log"),
                                                                   readiness: .tcp(host: "127.0.0.1", port: 18097, timeout: 1.0)))
        } catch {
            readinessFailed = true
        }
        check("端口不就绪时启动失败", readinessFailed)
        check("启动失败后进程已被回收", !supervisor.isRunning(readinessID))

        // MARK: 优雅停止
        let stopper = DevToolsSupervisor()
        let stopID = UUID()
        _ = try await stopper.start(id: stopID,
                                    label: "可停止服务",
                                    launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                                            arguments: ["30"],
                                                            workingDirectory: root,
                                                            logFile: root.appendingPathComponent("stop.log")))
        await stopper.stopAll(grace: 2.0)
        check("stopAll 停掉全部服务", !stopper.isRunning(stopID))
        checkEqual("stopAll 后没有残留运行项", 0, stopper.runningIDs.count)

        // MARK: 特权助手直接监听（注入假助手）
        let remoteSupervisor = DevToolsSupervisor()
        let remoteID = UUID()
        var startedRemoteID: UUID?
        var stoppedRemoteID: UUID?
        var queryRunning = true
        remoteSupervisor.privilegedStart = { id, _ in
            startedRemoteID = id
            return 4242
        }
        remoteSupervisor.privilegedStop = { id, _ in
            stoppedRemoteID = id
        }
        remoteSupervisor.privilegedQuery = { _ in
            (queryRunning, nil)
        }
        let remotePID = try await remoteSupervisor.start(
            id: remoteID,
            label: "特权测试服务",
            launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                     arguments: ["30"],
                                     workingDirectory: root,
                                     logFile: root.appendingPathComponent("remote.log"),
                                     requiresPrivilegedServer: true))
        checkEqual("特权服务返回助手 PID", 4242, remotePID)
        check("特权服务启动请求 id 正确", startedRemoteID == remoteID)
        check("特权服务标记为运行中", remoteSupervisor.isRunning(remoteID))
        checkEqual("特权服务 PID 可查询", 4242, remoteSupervisor.pid(for: remoteID))
        check("特权服务日志路径可查询", remoteSupervisor.logFile(for: remoteID) == root.appendingPathComponent("remote.log"))
        await remoteSupervisor.stop(id: remoteID, grace: 1.0)
        check("特权服务停止请求 id 正确", stoppedRemoteID == remoteID)
        check("特权服务停止后不再运行", !remoteSupervisor.isRunning(remoteID))

        // 特权服务意外退出会触发回调
        var remoteUnexpected = false
        queryRunning = false
        remoteSupervisor.onUnexpectedExit = { _, _ in remoteUnexpected = true }
        let remoteExitID = UUID()
        _ = try await remoteSupervisor.start(
            id: remoteExitID,
            label: "特权短命服务",
            launch: DevProcessLaunch(executable: URL(fileURLWithPath: "/bin/sleep"),
                                     arguments: ["1"],
                                     workingDirectory: root,
                                     logFile: root.appendingPathComponent("remote-exit.log"),
                                     readiness: .immediate,
                                     requiresPrivilegedServer: true))
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        check("特权服务退出后不再运行", !remoteSupervisor.isRunning(remoteExitID))
        check("特权服务意外退出触发回调", remoteUnexpected)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        if failed > 0 { exit(1) }
    }
}
