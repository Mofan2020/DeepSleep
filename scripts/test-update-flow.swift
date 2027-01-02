//
//  test-update-flow.swift
//  DeepSleep 回归测试
//
//  验证自动更新链路里的**纯逻辑**部分：
//    · 「检查完了 / 校验完了，下一步该做什么」的判定；
//    · 版本号比较（沿用 SemanticVersion 的规则，方向不能反）；
//    · 要不要提权；
//    · 结果文件的解析（上一轮更新到底成没成）；
//    · 更新器脚本本身：语法合法、会把结果写下来、失败会回滚。
//
//  全部离线：不连网、不装东西、不碰真实的应用目录。
//  脚本的替换流程是在 /tmp 下的假目录里真跑一遍的 —— 用的是假的 .app，
//  替换的是假目录，`open` 打开不了它（没有可执行文件），不会弹任何东西。
//
//  运行：
//  swiftc -parse-as-library Shared/Version.swift DeepSleep/Core/UpdateFlow.swift \
//      scripts/test-update-flow.swift -o /tmp/t_updateflow && /tmp/t_updateflow
//

import Foundation

@main
struct UpdateFlowTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool, _ actual: String = "") {
        if condition {
            print("  [通过] \(name)")
        } else {
            print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
            failures += 1
        }
    }

    static func main() {
        testCheckDecision()
        testVerificationDecision()
        testInstallMethod()
        testResultParsing()
        testLastOutcome()
        testScriptText()
        testScriptRuns()
        testWatcherRuns()
        testWatcherTreatsZombieAsGone()

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - 检查之后的判定

    static func testCheckDecision() {
        print("== 检查结果 → 下一步 ==")

        check("版本更高 → 标记为可更新",
              UpdateFlow.action(afterCheck: "1.11.0", releaseVersion: "1.11.1")
                == .available(version: "1.11.1"))
        check("同版本 → 什么都不做（不能反复装同一个版本）",
              UpdateFlow.action(afterCheck: "1.11.0", releaseVersion: "1.11.0")
                == .none)
        check("更旧的版本 → 什么都不做（不能降级）",
              UpdateFlow.action(afterCheck: "1.11.0", releaseVersion: "1.10.0")
                == .none)
        check("版本号解析不了 → 什么都不做",
              UpdateFlow.action(afterCheck: "1.11.0", releaseVersion: "banana")
                == .none)
        check("\"1.10.0\" 比 \"1.9.0\" 新（数字段比较，不是字符串比较）",
              UpdateFlow.action(afterCheck: "1.9.0", releaseVersion: "1.10.0")
                == .available(version: "1.10.0"))

        // 从 nightly 切回正式版渠道：nightly 版本号不能与 X.Y.Z 直接比，按构建时的基准版本判断。
        check("nightly 切正式版：正式版比基准高 → 下载",
              UpdateFlow.action(afterNightlyCheck: "1.18.2", releaseVersion: "2.0.0")
                == .available(version: "2.0.0"))
        check("nightly 切正式版：等于基准也下载（回到同版本正式版）",
              UpdateFlow.action(afterNightlyCheck: "2.0.0", releaseVersion: "2.0.0")
                == .available(version: "2.0.0"))
        check("nightly 切正式版：低于基准 → 不降级",
              UpdateFlow.action(afterNightlyCheck: "2.0.0", releaseVersion: "1.18.2") == .none)
        check("nightly 切正式版：版本号解析不了 → 不动作",
              UpdateFlow.action(afterNightlyCheck: "2.0.0", releaseVersion: "banana") == .none)

        // 关键回归：发现新版本只标记可更新（侧边栏红点 + 手动下载按钮），
        // 不在检查阶段自动下载。
        for release in ["1.11.1", "1.12.0", "2.0.0"] {
            let action = UpdateFlow.action(afterCheck: "1.11.0", releaseVersion: release)
            check("发现 \(release) 之后标记为可更新（不自动下载）",
                  action == .available(version: release), "\(action)")
        }
    }

    // MARK: - 校验之后的判定

    static func testVerificationDecision() {
        print("\n== 校验通过之后 → 下一步 ==")

        check("开着「装之前先问我一句」→ 等用户确认",
              UpdateFlow.action(afterVerification: "1.11.1", asksBeforeInstalling: true)
                == .awaitConfirmation(version: "1.11.1"))
        check("关着「装之前先问我一句」→ 直接装",
              UpdateFlow.action(afterVerification: "1.11.1", asksBeforeInstalling: false)
                == .install(version: "1.11.1"))

        // 下载进度回调是异步派发到主线程的：迟到的 100% 不能覆盖「正在校验 / 已就绪」。
        check("下载阶段的同版本进度照常接受并夹在 0 到 1",
              UpdateFlow.acceptedDownloadProgress(isDownloading: true,
                                                  downloadingVersion: "vN20270102_1",
                                                  incomingVersion: "vN20270102_1",
                                                  progress: 0.42) == 0.42
                && UpdateFlow.acceptedDownloadProgress(isDownloading: true,
                                                       downloadingVersion: "vN20270102_1",
                                                       incomingVersion: "vN20270102_1",
                                                       progress: 1.4) == 1.0)
        check("已经进入校验或就绪后拒绝迟到的下载进度",
              UpdateFlow.acceptedDownloadProgress(isDownloading: false,
                                                  downloadingVersion: nil,
                                                  incomingVersion: "vN20270102_1",
                                                  progress: 1.0) == nil)
        check("不同版本的下载进度不能改动当前版本的状态",
              UpdateFlow.acceptedDownloadProgress(isDownloading: true,
                                                  downloadingVersion: "vN20270102_1",
                                                  incomingVersion: "vN20270102_2",
                                                  progress: 0.5) == nil)
    }

    // MARK: - 提权

    static func testInstallMethod() {
        print("\n== 要不要提权 ==")

        check("目标目录可写 → 直接换",
              UpdateFlow.installMethod(targetDirectoryWritable: true) == .direct)
        check("目标目录不可写（/Applications）→ 需要管理员权限",
              UpdateFlow.installMethod(targetDirectoryWritable: false) == .elevated)
    }

    // MARK: - 结果文件

    static func testResultParsing() {
        print("\n== 结果文件解析 ==")

        let ok = UpdateFlow.InstallResult.parse(
            "status=success\nversion=1.11.1\nmessage=已更新到 1.11.1\n")
        check("成功结果解析得出来", ok?.status == .success)
        check("成功结果带着版本号", ok?.version == "1.11.1")
        check("成功结果带着说明", ok?.message == "已更新到 1.11.1")

        let bad = UpdateFlow.InstallResult.parse(
            "status=failure\nversion=1.11.1\nmessage=无法移动旧版本（可能需要管理员权限）：Permission denied\n")
        check("失败结果解析得出来", bad?.status == .failure)
        check("失败原因原样保留",
              bad?.message.contains("需要管理员权限") == true)

        check("没有 status → 认不出来（宁可显示不知道，也不猜）",
              UpdateFlow.InstallResult.parse("version=1.11.1\nmessage=hi\n") == nil)
        check("空文件 → 认不出来", UpdateFlow.InstallResult.parse("") == nil)
        check("乱内容 → 认不出来", UpdateFlow.InstallResult.parse("hello world") == nil)
        check("status 值不认识 → 认不出来",
              UpdateFlow.InstallResult.parse("status=maybe\n") == nil)

        // 说明里带等号时不能被截断 —— 错误信息里常有路径和参数。
        let withEquals = UpdateFlow.InstallResult.parse(
            "status=failure\nmessage=命令失败: mv -f a=b\n")
        check("说明里有等号也不截断", withEquals?.message == "命令失败: mv -f a=b",
              withEquals?.message ?? "nil")

        // 结果文件是逐行键值，末尾没有换行也要认得出来。
        let noTrailingNewline = UpdateFlow.InstallResult.parse(
            "status=success\nversion=1.11.1")
        check("最后一行没有换行也认得出来", noTrailingNewline?.version == "1.11.1")
    }

    // MARK: - 上一次结果的显示形态

    static func testLastOutcome() {
        print("\n== 上一次更新结果的显示 ==")

        check("没装过时状态词是「未装过」",
              UpdateFlow.LastOutcome.never.statusText == "未装过")
        check("成功状态词是「成功」",
              UpdateFlow.LastOutcome.success(version: "1.11.1", message: "").statusText == "成功")
        check("失败状态词是「失败」",
              UpdateFlow.LastOutcome.failure(version: nil, message: "").statusText == "失败")

        let summary = UpdateFlow.LastOutcome.success(version: "1.11.1", message: "已更新到 1.11.1").summary
        check("成功摘要带版本号", summary.contains("1.11.1"), summary)
        check("成功摘要写明「成功」", summary.contains("成功"), summary)

        let failure = UpdateFlow.LastOutcome.failure(version: nil, message: "装不上").summary
        check("失败摘要写明「失败」", failure.contains("失败"), failure)
        check("失败摘要带上原因", failure.contains("装不上"), failure)

        // 结果文件 → 显示形态的转换
        let parsed = UpdateFlow.InstallResult.parse("status=failure\nmessage=需要管理员权限\n")
        check("结果文件能转成显示形态",
              parsed.map { UpdateFlow.LastOutcome($0) } == .failure(version: nil,
                                                                message: "需要管理员权限"))
    }

    // MARK: - 脚本文本

    static func testScriptText() {
        print("\n== 更新器脚本的内容 ==")

        let script = UpdateFlow.updaterScript(
            target: "/Applications/Deep Sleep.app",
            source: "/tmp/work/New.app",
            workDirectory: "/tmp/work",
            pid: 4242,
            resultPath: "/tmp/result.txt",
            version: "1.11.1")

        check("脚本带着结果文件路径", script.contains("/tmp/result.txt"))
        check("脚本带着新版本号", script.contains("1.11.1"))
        check("脚本会写结果状态", script.contains("status="))
        check("脚本会等应用退出", script.contains("kill -0"))
        check("脚本失败时把旧的放回原位", script.contains("\"$OLD\" \"$TARGET\""))
        check("脚本不会先删掉旧应用", !script.contains("rm -rf \"$TARGET\""))
        check("脚本里的目标路径被正确引用", script.contains("'/Applications/Deep Sleep.app'"))

        // 不传结果路径时（--update-script 打印用的那份）脚本依然合法。
        let noResult = UpdateFlow.updaterScript(
            target: "/tmp/Target.app",
            source: "/tmp/New.app",
            workDirectory: "/tmp",
            pid: 1,
            resultPath: "",
            version: "")
        check("不传结果路径时脚本不写结果", noResult.contains("RESULT=''"))

        // MARK: - 重新打开应用

        // v1.17 试过让更新器脚本自己重开（root 时套 launchctl asuser）。
        // 真机上不成立：脚本是 osascript 提权的 root 进程，`open` 落不到用户
        // 会话里，系统日志只有一句「LAUNCH: Asking CSUI to launch 0 items」，
        // 而 stderr 被 2>/dev/null 吞掉。现在更新器只负责替换，重开交给
        // 用户身份的看门狗。
        check("更新器脚本不再自己重开", !script.contains("/usr/bin/open"))
        check("更新器脚本不再套 launchctl asuser", !script.contains("launchctl asuser"))

        let watcher = UpdateFlow.relaunchWatcherScript(
            pid: 4242,
            resultPath: "/tmp/result.txt",
            relaunchLogPath: "/tmp/relaunch-error.txt",
            target: "/Applications/Deep Sleep.app")
        check("看门狗等应用退出", watcher.contains("kill -0 \"$PID\""))
        check("看门狗带着结果文件路径", watcher.contains("/tmp/result.txt"))
        check("看门狗带着应用路径", watcher.contains("'/Applications/Deep Sleep.app'"))
        check("看门狗用普通 open（用户身份，不需要 asuser）",
              watcher.contains("/usr/bin/open \"$TARGET\"") && !watcher.contains("launchctl"))
        check("看门狗把打开失败写进日志文件",
              watcher.contains("/tmp/relaunch-error.txt"))
        check("看门狗不静默吞掉 open 的错误", watcher.contains("2>&1"))
    }

    // MARK: - 脚本真跑一遍

    static func testScriptRuns() {
        print("\n== 更新器脚本实跑（假目录）==")

        guard let deadPID = findDeadPID() else {
            check("找一个已经退出的进程号", false, "找不到")
            return
        }

        // 场景一：替换成功。
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let work = root + "/work"
        let targetDir = root + "/target"
        let sourceApp = work + "/New.app"
        let targetApp = targetDir + "/Target.app"
        let result = root + "/result.txt"

        try? FileManager.default.createDirectory(atPath: sourceApp,
                                                 withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: targetApp,
                                                 withIntermediateDirectories: true)
        try? "新版本".write(toFile: sourceApp + "/marker.txt",
                            atomically: true, encoding: .utf8)
        try? "旧版本".write(toFile: targetApp + "/marker.txt",
                            atomically: true, encoding: .utf8)

        let scriptPath = work + "/updater.sh"
        let script = UpdateFlow.updaterScript(
            target: targetApp,
            source: sourceApp,
            workDirectory: work,
            pid: deadPID,
            resultPath: result,
            version: "1.11.1")
        write(script: script, to: scriptPath)

        check("生成的脚本语法合法", shellSyntaxOK(scriptPath))
        runShell(scriptPath)

        let replaced = (try? String(contentsOfFile: targetApp + "/marker.txt",
                                    encoding: .utf8)) ?? ""
        check("旧应用被换成了新版本", replaced.contains("新版本"), replaced)
        check("旧版本没有被留在原处",
              !FileManager.default.fileExists(atPath: targetApp + "/updating"))

        let text = (try? String(contentsOfFile: result, encoding: .utf8)) ?? ""
        let parsed = UpdateFlow.InstallResult.parse(text)
        check("脚本把成功写进了结果文件", parsed?.status == .success, text)
        check("结果文件里带着版本号", parsed?.version == "1.11.1", text)

        // 场景二：目标目录不可写 —— 替换必须失败，而且必须说清楚。
        if getuid() == 0 {
            print("  [跳过] 目标目录不可写的场景（当前是 root，权限拦不住它）")
        } else {
            let root2 = makeTempRoot()
            defer { try? FileManager.default.removeItem(atPath: root2) }

            let work2 = root2 + "/work"
            let targetDir2 = root2 + "/target"
            let sourceApp2 = work2 + "/New.app"
            let targetApp2 = targetDir2 + "/Target.app"
            let result2 = root2 + "/result.txt"

            try? FileManager.default.createDirectory(atPath: sourceApp2,
                                                     withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(atPath: targetApp2,
                                                     withIntermediateDirectories: true)
            try? "新版本".write(toFile: sourceApp2 + "/marker.txt",
                                atomically: true, encoding: .utf8)
            try? "旧版本".write(toFile: targetApp2 + "/marker.txt",
                                atomically: true, encoding: .utf8)

            let scriptPath2 = work2 + "/updater.sh"
            let script2 = UpdateFlow.updaterScript(
                target: targetApp2,
                source: sourceApp2,
                workDirectory: work2,
                pid: deadPID,
                resultPath: result2,
                version: "1.11.1")
            write(script: script2, to: scriptPath2)

            // 把目标目录变成只读 —— 当前的普通用户就写不进去了。
            try? FileManager.default.setAttributes([.posixPermissions: 0o500],
                                                   ofItemAtPath: targetDir2)
            runShell(scriptPath2)
            try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                   ofItemAtPath: targetDir2)

            let stillOld = (try? String(contentsOfFile: targetApp2 + "/marker.txt",
                                        encoding: .utf8)) ?? ""
            check("换不动的时候旧版本原样还在", stillOld.contains("旧版本"), stillOld)

            let text2 = (try? String(contentsOfFile: result2, encoding: .utf8)) ?? ""
            let parsed2 = UpdateFlow.InstallResult.parse(text2)
            check("换不动的时候结果文件写的是失败", parsed2?.status == .failure, text2)
            check("失败原因里点明可能要管理员权限",
                  parsed2?.message.contains("管理员权限") == true, parsed2?.message ?? "")
        }
    }

    // MARK: - 看门狗真跑一遍

    /// 看门狗是「重开」的唯一执行者，它的失败路径必须验证：
    /// 打不开应用时要把原因写下来，而不是静默退出 —— 静默正是上一次
    /// 「更新装完了但应用没回来」最难查的地方。
    ///
    /// 这里故意把 TARGET 指向一个不存在的路径，`open` 必然失败。不会弹出
    /// 任何窗口：没有可打开的东西。
    static func testWatcherRuns() {
        print("\n== 重开看门狗实跑（打不开的场景）==")

        guard let deadPID = findDeadPID() else {
            check("找一个已经退出的进程号", false, "找不到")
            return
        }

        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        let result = root + "/result.txt"
        let relaunchLog = root + "/relaunch-error.txt"
        let missingApp = root + "/NotThere.app"
        let watcherPath = root + "/watcher.sh"

        // 结果文件提前放好，代表「替换已经完成」——看门狗不必等满 30 秒。
        try? "status=success\nversion=1.11.1\nmessage=x\n"
            .write(toFile: result, atomically: true, encoding: .utf8)

        let script = UpdateFlow.relaunchWatcherScript(
            pid: deadPID,
            resultPath: result,
            relaunchLogPath: relaunchLog,
            target: missingApp)
        write(script: script, to: watcherPath)

        check("看门狗语法合法", shellSyntaxOK(watcherPath))
        runShell(watcherPath)

        let text = (try? String(contentsOfFile: relaunchLog, encoding: .utf8)) ?? ""
        check("打不开应用时写下了原因", text.contains("重新打开失败"), text)
        check("原因里带着 open 的输出（不是空话）", text.count > "重新打开失败：".count, text)
        check("看门狗跑完把自己删掉了",
              !FileManager.default.fileExists(atPath: watcherPath))
    }

    /// 应用退出后、被父进程回收之前是僵尸：PID 还在，`kill -0` 仍然成功。
    /// 看门狗必须把这一态当成「已经退出」，否则会白等满 60 秒然后放弃 ——
    /// 表现就又回到「说了会重开却没重开」。
    static func testWatcherTreatsZombieAsGone() {
        print("\n== 看门狗把僵尸当成已退出 ==")

        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }

        // 起一个 1 秒后自己退出的进程，**故意不 wait**：它会停在僵尸态。
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "sleep 1"]
        guard (try? child.run()) != nil else {
            check("能起一个短命进程", false)
            return
        }

        let result = root + "/result.txt"
        let relaunchLog = root + "/relaunch-error.txt"
        let watcherPath = root + "/watcher.sh"
        try? "status=success\n".write(toFile: result, atomically: true, encoding: .utf8)

        write(script: UpdateFlow.relaunchWatcherScript(
                pid: child.processIdentifier,
                resultPath: result,
                relaunchLogPath: relaunchLog,
                target: root + "/NotThere.app"),
              to: watcherPath)

        let started = Date()
        runShell(watcherPath)
        let elapsed = Date().timeIntervalSince(started)

        check("僵尸态不会被当成还活着（耗时 \(Int(elapsed)) 秒）", elapsed < 15,
              "耗时 \(Int(elapsed)) 秒，说明它又回去死等 60 秒了")
        check("僵尸之后仍然尝试了打开（写下了失败原因）",
              (try? String(contentsOfFile: relaunchLog, encoding: .utf8))?
                  .contains("重新打开失败") == true)

        child.waitUntilExit()
    }

    // MARK: - 工具

    static func makeTempRoot() -> String {
        let path = NSTemporaryDirectory() + "ds-update-test-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: path,
                                                 withIntermediateDirectories: true)
        return path
    }

    /// 找一个已经不存在的进程号 —— 脚本会立刻跳过「等应用退出」那一段。
    static func findDeadPID() -> Int32? {
        for candidate in stride(from: 999_000, to: 999_100, by: 1) {
            if kill(pid_t(candidate), 0) != 0 { return Int32(candidate) }
        }
        return nil
    }

    static func write(script: String, to path: String) {
        try? script.write(toFile: path, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700],
                                               ofItemAtPath: path)
    }

    /// `sh -n` 只做语法检查，不执行任何东西。
    static func shellSyntaxOK(_ path: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n", path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do { try process.run() } catch { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    static func runShell(_ path: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do { try process.run() } catch { return }
        process.waitUntilExit()
    }
}
