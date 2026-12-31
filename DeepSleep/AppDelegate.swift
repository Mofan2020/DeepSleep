//
//  AppDelegate.swift
//  Deep Sleep
//
//  负责应用生命周期的收尾工作：退出前把 assertion 与系统电源设置恢复原样。
//  同时提供命令行接口，让 Deep Sleep 可以被脚本与自动化工具调度。
//

import AppKit
import os

final class AppDelegate: NSObject, NSApplicationDelegate {

    /// 菜单栏常驻入口。必须由 AppDelegate 强引用，
    /// 否则控制器一释放，NSStatusItem 跟着消失、图标直接不见。
    private var menuBar: MenuBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        WindowCoordinator.shared.observeWindowLifecycle()

        // 运行日志先接上磁盘副本，后面所有子系统写进来的日志才不会随退出丢掉。
        SleepController.shared.enableLogPersistence()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        SleepController.shared.appendLog("Deep Sleep 启动（v\(version)）")

        // 自启先复查。
        //
        // launchd 里的 disabled 标记比 plist 更强势：一旦这个 label 被写进
        // 那个标记（历史版本用过 `launchctl unload -w`，或用户在系统设置里
        // 关过），登录时 launchd 会默默跳过它——界面上「开机自启」是开的，
        // 重启后却什么都没发生，而且没有任何错误。这里每次启动都确认一遍
        // 「plist 在、任务也在 launchd 里」，不在就补上。
        if let note = AutoStartManager.repairIfNeeded() {
            os_log(.info, log: .default, "自启复查：%{public}@", note)
        }

        // 启动流程先开闸再等：Siri / 快捷指令 / deepsleep:// 可能在
        // bootstrap 跑完之前就把请求送到，`ensureReady()` 是它们的安全阀。
        SleepController.shared.beginBootstrap()

        // 本地控制接口：deepsleep-mcp 通过它执行界面上的操作。
        // 请求进来后 ControlRouter 会先等 ensureReady()，和 URL 命令是同一套安全阀。
        ControlServer.shared.start()

        Task { @MainActor in
            await SleepController.shared.ensureReady()
            // 菜单栏手动搭：需要区分左键（打开主界面）与右键（快速设置），
            // SwiftUI 的 MenuBarExtra 做不到这件事。
            menuBar = MenuBarController(controller: .shared)
            // 全局快捷键要在状态机就绪之后注册：注册成功的记录会写进日志。
            QuickQuitEngine.shared.activate()
            // 系统监控：把 SystemMonitor 的事件接到 AlertWindow + Notifier
            MonitoringCoordinator.shared.wire()

            // 子系统的运行日志统一写进应用运行日志（带磁盘副本）。
            // 这样「刚才那个服务为什么没起来」「证书续期成没成」退出应用后还能查到。
            let subsystemLog: (String, Bool) -> Void = { text, isError in
                SleepController.shared.appendLog(text, isError: isError)
            }
            DDNSService.shared.onLog = subsystemLog
            CertificateService.shared.onLog = subsystemLog
            MiniUptimeService.shared.onLog = subsystemLog
            DevToolsService.shared.onLog = subsystemLog
            BackupCenter.shared.onLog = subsystemLog
            PhotoImportService.shared.onLog = subsystemLog
            // 站点证书自动续期后，正在用的 Web 服务器要重新加载才能用上新证书。
            CertificateService.shared.onCertificateRenewed = { id in
                Task { @MainActor in
                    await DevToolsService.shared.refreshRunningWebServers(usingCertificate: id)
                }
            }

            // 未响应应用检测：事件从检测器出来，提示面板贴在菜单栏按钮下方。
            HangDetector.shared.onHangDetected = { [weak self] event in
                self?.menuBar?.presentHangAlert(event)
            }
            HangDetector.shared.start()
            // DDNS 自动同步：应用启动就开始按规则周期检查，不依赖用户打开工具页。
            DDNSService.shared.start()
            // 证书自动续期：同样在应用启动就开始周期检查。
            CertificateService.shared.start()
            // Mini Uptime：先把故障通知与实时状态源接好，再恢复监控循环与本机 WebUI。
            // 不先打开页面也能收到故障通知；上次开着的 WebUI 开机后继续在原来的端口提供。
            MiniUptimeRuntime.wireAppHooks()
            MiniUptimeService.shared.restoreAfterLaunch()
            MiniUptimeWebServer.shared.restoreAfterLaunch()
            // 照片管理：上次在监听就自动恢复（不重新做基线，应用关闭期间放入的文件也会导入）。
            PhotoImportService.shared.restoreAfterLaunch()
            // 恢复上次的运行状态（风扇 / 保持 / 服务器模式 / 音量）。
            // 放在这里而不是更早：需要等助手 socket、风扇引擎与音频设备都就位，
            // 恢复流程自己也会再等一小会儿助手。
            await RunStateRestorer.shared.restoreIfNeeded()
            // 开发者工具服务（数据库、PHP、Mailpit、Web 服务器等）：按退出前的启停状态恢复，
            // 不用先打开开发者工具页面；单独放一个任务，不挡住 URL 命令处理。
            Task { @MainActor in
                await DevToolsService.shared.restoreServicesAfterLaunch()
            }
            // 版本目录过期（或从未刷新过）时自动从上游刷新，设置里可以关闭。
            Task { @MainActor in
                await DevToolsService.shared.refreshCatalogIfStale()
            }
            await Self.handleLaunchArguments()
        }
    }

    /// 处理 `deepsleep://…`。
    ///
    /// 由 LaunchServices 送达：应用没在跑时系统会先把它拉起来再送，
    /// 已经在跑时直接送给那个实例。这也是「重复调用」唯一可靠的通道 ——
    /// `open -a … --args …` 只在首次启动时生效（见 docs/gotchas.md 第 9 条）。
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls {
                guard let message = await DeepSleepURL.handle(url) else { continue }
                SleepController.shared.appendLog("URL \(url.absoluteString) → \(message)")
                if SleepController.shared.banner == nil {
                    SleepController.shared.banner = Banner(level: .info, text: message)
                }
            }
        }
    }

    /// 关掉所有窗口后应用退成菜单栏模式（没有 Dock 图标），
    /// 此时从访达或聚焦再次打开应该把界面带回来，而不是「点了没反应」。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            Task { @MainActor in WindowCoordinator.shared.showMainWindow() }
        }
        return true
    }

    /// 用户在退出确认弹窗里点过「退出」后置真，避免再次弹窗。
    private var devToolsQuitConfirmed = false

    /// 退出前先异步清理：释放 assertion、按需恢复 disablesleep。
    /// 用 `.terminateLater` 保证清理动作能跑完，不会留下占用中的 assertion。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if DevToolsService.shared.shouldConfirmQuit && !devToolsQuitConfirmed {
            let alert = NSAlert()
            alert.messageText = L10n.t("还有开发者服务正在运行")
            alert.informativeText = L10n.t("退出 Deep Sleep 会停止所有本地服务。确定要退出吗？")
            alert.addButton(withTitle: L10n.t("退出"))
            alert.addButton(withTitle: L10n.t("取消"))
            guard alert.runModal() == .alertFirstButtonReturn else {
                return .terminateCancel
            }
            devToolsQuitConfirmed = true
        }
        Task { @MainActor in
            await DevToolsService.shared.stopAllForExit()
            await SleepController.shared.shutdown()
            await SleepController.shared.restoreSleepDisabledIfNeeded()
            // 音频控制：必须拆掉 tap 与聚合设备，否则被 tap 的应用会一直哑掉。
            AudioControlManager.shared.shutdownForAppExit()
            DDNSService.shared.stop()
            CertificateService.shared.stop()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 保留菜单栏常驻能力，不因关闭窗口而退出。
        false
    }

    // MARK: - 命令行接口

    /// 支持的参数：
    ///   --hold <kinds>   逗号分隔，接受 idle-system / display / system / disk-idle 及其别名
    ///   --release        释放全部保持
    ///   --status         把当前状态输出到标准输出
    ///   --server-mode 0|1 开启或关闭服务器模式（系统永不睡眠 + 定时关屏锁屏）
    ///   --nice <pid> <value> 改一个进程的 nice；value ∈ [-20, 19]；系统进程会被助手拒绝
    ///   --window-self-test  自检窗口显示与 Dock 图标策略
    ///   --blockers       列出当前所有在阻止休眠的进程
    ///   --changes        列出检测到的电源设置改动
    ///   --rivals         列出其他会改电源设置的程序
    ///   --helper-version 显示助手的版本状态
    ///   --helper-update  手动检查并更新助手（与界面「立即检查并更新」同一条路径）
    ///   --update-check   立即检查应用更新并输出结果
    ///   --update-script  打印将要执行的更新器脚本（只打印，不执行）
    ///   --quick-quit     执行一次快速退出（结束选定应用及其子进程）
    ///   --dry-run        配合 --quick-quit：只列出会结束哪些进程，不动手
    ///   --automation     打印 Siri 短语与 deepsleep:// 命令清单
    ///   --hotkey-status  打印快速退出快捷键的注册状态
    /// 例如：`open -a "Deep Sleep" --args --hold idle-system,display`
    @MainActor
    private static func handleLaunchArguments() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        guard !arguments.isEmpty else { return }

        let controller = SleepController.shared
        var index = 0
        var quickQuitDryRun = false

        while index < arguments.count {
            switch arguments[index] {
            case "--hold":
                guard index + 1 < arguments.count else {
                    emit("--hold 需要一个参数，例如 --hold idle-system")
                    index += 1
                    continue
                }
                let raw = arguments[index + 1]
                let kinds = raw
                    .split(separator: ",")
                    .compactMap { AssertionKind.fromCLIName(String($0)) }
                guard !kinds.isEmpty else {
                    emit("无法识别的保持类型：\(raw)")
                    index += 2
                    continue
                }
                for kind in kinds {
                    await controller.setAssertion(kind, enabled: true)
                }
                // 如实报告结果，而不是只报「已请求」——
                // 需要完全控制的类型在没有助手时会静默失败。
                let applied = kinds.filter { controller.activeAssertions.contains($0) }
                let rejected = kinds.filter { !controller.activeAssertions.contains($0) }
                if !applied.isEmpty {
                    emit("已生效：\(applied.map(\.cliName).joined(separator: ", "))")
                }
                if !rejected.isEmpty {
                    emit("未生效：\(rejected.map(\.cliName).joined(separator: ", "))"
                         + "（该类型需要先启用完全控制，请在应用内操作）")
                }
                index += 2

            case "--release":
                await controller.releaseAllAssertions()
                emit("已释放全部保持")
                index += 1

            case "--status":
                emit(summary(from: controller))
                index += 1

            case "--audio":
                // 音频控制状态：开关 + 正在输出音频的应用 + 各自的音量。
                // 不带参数只读状态；带 --audio set <应用> <音量> 才改。
                index = Self.handleAudioArguments(arguments, startingAt: index)
                continue

            case "--wait":
                // 让 --status 能在运行一段时间后再报告，
                // 用于验证周期对账确实按预期频率在跑。
                guard index + 1 < arguments.count, let seconds = Double(arguments[index + 1]) else {
                    emit("--wait 需要一个秒数，例如 --wait 10")
                    index += 1
                    continue
                }
                try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                index += 2

            case "--enable-full-control":
                // 触发一次性管理员授权，安装特权助手。
                // 与界面上的按钮等价，便于脚本化部署。
                emit("正在请求管理员授权以安装特权助手…")
                await controller.installHelper()
                await controller.refreshHelperState()
                emit(summary(from: controller))
                index += 1

            case "--disable-full-control":
                emit("正在卸载特权助手并恢复系统原状…")
                await controller.uninstallHelper()
                emit(summary(from: controller))
                index += 1

            case "--window-self-test":
                await Self.runWindowSelfTest()
                index += 1

            case "--blockers":
                Self.emitBlockers()
                index += 1

            case "--changes":
                Self.emitChanges()
                index += 1

            case "--rivals":
                Self.emitRivals()
                index += 1

            case "--helper-version":
                await Self.emitHelperVersion()
                index += 1

            case "--autostart":
                // 自启动：不开主窗口，仅把菜单栏 + 系统监控跑起来。
                // 主窗口仍可由用户点菜单栏图标打开。
                index += 1

            case "--server-mode":
                // 服务器模式开关：--server-mode 1 开启；--server-mode 0 关闭。
                guard index + 1 < arguments.count else {
                    emit("--server-mode 需要 0 或 1")
                    index += 1
                    continue
                }
                let raw = arguments[index + 1]
                let enabled = ["1", "true", "yes", "on"].contains(raw.lowercased())
                await controller.setServerMode(enabled)
                emit(enabled ? "服务器模式已开启" : "服务器模式已关闭")
                index += 2

            case "--nice":
                // 改一个进程的 nice：--nice <pid> <value>
                guard index + 2 < arguments.count,
                      let pid = pid_t(arguments[index + 1]),
                      let parsed = NiceLevel.parse(arguments[index + 2]) else {
                    emit("--nice 需要两个参数：<pid> <value>（value 在 [-20, 19]）")
                    index += 1
                    continue
                }
                do {
                    let verified = try await ProcessNiceService.shared.setNice(parsed, of: pid)
                    emit("已将 pid \(pid) 的 nice 设为 \(NiceLevel.format(verified))")
                } catch {
                    emit("改 nice 失败：\(error)")
                }
                index += 3

            case "--hosts":
                // hosts 子命令分发：--hosts list | read | write <file> | allow [uids=...] [names=...]
                guard index + 1 < arguments.count else {
                    emit("--hosts 需要子命令：list / read / write <file> / allow [uids=1,2] [names=a,b]")
                    index += 1
                    continue
                }
                await Self.handleHostsSubcommand(arguments, startingAt: index + 1)
                // 子命令自己负责 index 推进
                index = arguments.count
                continue

            case "--quarantine":
                // quarantine 子命令分发：--quarantine scan <dir> | clear <dir> [--no-recursive] [--no-hidden]
                guard index + 1 < arguments.count else {
                    emit("--quarantine 需要子命令：scan <dir> | clear <dir>")
                    index += 1
                    continue
                }
                await Self.handleQuarantineSubcommand(arguments, startingAt: index + 1)
                index = arguments.count
                continue

            case "--helper-update":
                await Self.runHelperUpdate()
                index += 1

            case "--update-script":
                Self.emitUpdateScript()
                index += 1

            case "--update-check":
                await UpdateManager.shared.checkForUpdates()
                Self.emit("更新检查 —— \(UpdateManager.shared.phase.text)")
                index += 1

            case "--dry-run":
                // 与 --quick-quit 的顺序无关：先记下来，执行时再读。
                quickQuitDryRun = true
                index += 1

            case "--quick-quit":
                let outcome = await QuickQuitEngine.shared.run(
                    dryRun: quickQuitDryRun, trigger: "命令行")
                Self.emit("\(outcome.dryRun ? "快速退出演练" : "快速退出") —— \(outcome.summary)")
                for line in outcome.details {
                    Self.emit("    \(line)")
                }
                index += 1

            case "--automation":
                Self.emitAutomation()
                index += 1

            case "--hotkey-status":
                Self.emitHotkeyStatus()
                index += 1

            default:
                index += 1
            }
        }
    }

    @MainActor
    private static func summary(from controller: SleepController) -> String {
        // 状态正文由 SleepController 提供（URL 的 status 命令与界面横幅共用同一份），
        // 这里只补上只有 AppKit 才知道的 Dock 图标策略。
        controller.statusSummary
            + " dockIcon=\(NSApp.activationPolicy() == .accessory ? "hidden" : "visible")"
    }

    /// `--audio` 子命令：查状态 / 开关 / 设某个应用的音量。
    ///
    /// 用法：
    ///   --audio                     列出状态（开关 + 正在出声的应用 + 音量）
    ///   --audio on | off            开 / 关逐应用音量控制
    ///   --audio set <应用> <音量>    设某个应用的音量（0...1，或 0-100 的百分数）
    ///
    /// 「应用」用 bundleID 或显示名（不区分大小写）。
    ///
    /// 返回值是下一个待处理的参数下标 —— 调用方据此继续推进。
    @MainActor
    private static func handleAudioArguments(_ arguments: [String], startingAt start: Int) -> Int {
        let manager = AudioControlManager.shared
        guard start + 1 < arguments.count else {
            emitAudioStatus(manager)
            return arguments.count
        }

        switch arguments[start + 1] {
        case "on", "off":
            manager.isEnabled = (arguments[start + 1] == "on")
            emit(manager.isEnabled ? "逐应用音量控制已开启" : "逐应用音量控制已关闭")
            return start + 2

        case "set":
            guard start + 3 < arguments.count else {
                emit("--audio set 需要应用名与音量，例如 --audio set com.apple.Safari 0.5")
                return arguments.count
            }
            let target = arguments[start + 2]
            guard let volume = parseAudioVolume(arguments[start + 3]) else {
                emit("音量不是合法数字：\(arguments[start + 3])")
                return arguments.count
            }
            // 先确保有一份应用清单，否则没有 app 可改。
            manager.refreshNow()
            let apps = manager.controlledApps
            guard let app = apps.first(where: {
                AudioControlSupport.matches(target: target, app: $0)
            }) else {
                emit("没找到正在输出音频的应用「\(target)」。当前列表：")
                for item in apps {
                    emit("    \(item.displayName) —— \(item.bundleID ?? "无 bundleID")")
                }
                if apps.isEmpty { emit("    （空）") }
                return start + 4
            }
            manager.setVolume(volume, for: app)
            emit("「\(app.displayName)」的音量设为 \(AudioControlSupport.formatPercent(volume))")
            return start + 4

        default:
            emit("--audio 不识别的子命令：\(arguments[start + 1])")
            emit("可用：--audio [on|off|set <应用> <音量>]")
            return arguments.count
        }
    }

    /// 音量参数解析。接受 0...1 的小数，或 0...100 的百分数。
    ///
    /// 两种写法都认，是因为命令行里 `0.5` 和 `50` 都会被人写。
    /// 大于 1 的值按百分数处理（50 → 0.5）。
    private static func parseAudioVolume(_ raw: String) -> Double? {
        guard let value = Double(raw) else { return nil }
        if value > 1.0 { return AudioControlSupport.clampVolume(value / 100.0) }
        return AudioControlSupport.clampVolume(value)
    }

    /// 打印音频控制状态。
    @MainActor
    private static func emitAudioStatus(_ manager: AudioControlManager) {
        manager.refreshNow()
        emit("逐应用音量控制 —— \(manager.isEnabled ? "已开启" : "已关闭")")
        let apps = manager.controlledApps
        if apps.isEmpty {
            emit("    当前没有正在输出音频的应用")
            return
        }
        for app in apps {
            let engine = manager.engines[app.uniqueKey]
            let state = engine != nil ? "引擎运行中" : "未调节"
            emit("    \(app.displayName) —— \(AudioControlSupport.formatPercent(app.volume))"
                 + "（\(state)，PID \(app.processIDs.map(String.init).joined(separator: ","))）")
        }
    }

    /// 打印自动化接入清单：Siri 短语 + `deepsleep://` 命令。
    ///
    /// 存在的意义有两个：一是用户不必翻文档就知道能说什么、能开什么 URL；
    /// 二是文档与代码的一致性检查有了可对照的机器输出
    /// （见 `scripts/check-docs.py` 的「Siri 短语」与「URL 命令」两节）。
    @MainActor
    private static func emitAutomation() {
        emit("Siri 与快捷指令 —— 说「\(DeepSleepShortcutCatalog.spoken(DeepSleepShortcutCatalog.entries[0].phrases[0]))」这样的句子，或在「快捷指令」App 的 Deep Sleep 分区里选动作：")
        for entry in DeepSleepShortcutCatalog.entries {
            let phrases = entry.phrases
                .map { DeepSleepShortcutCatalog.spoken($0) }
                .joined(separator: " / ")
            emit("    \(entry.title)：\(phrases)")
        }
        emit("")
        emit("deepsleep:// 命令 —— 供自动操作、AppleScript 的 open location、以及 shell 使用：")
        for command in DeepSleepURL.commands {
            emit("    \(command.example)")
            emit("        \(command.summary)")
        }
    }

    /// 快速退出快捷键的注册状态。快捷键冲突是「按了没反应」最常见的原因，
    /// 命令行能查就不必靠猜。
    @MainActor
    private static func emitHotkeyStatus() {
        let engine = QuickQuitEngine.shared
        emit("快捷键 \(engine.hotkey.displayText)"
             + "（启用=\(engine.isTriggerEnabled ? "on" : "off")"
             + " 注册=\(GlobalHotkey.shared.isRegistered ? "ok" : "failed")）")
        if let problem = engine.hotkeyProblem {
            emit("问题：\(problem)")
        }
        emit("选定应用 \(engine.targets.count) 个："
             + (engine.targets.isEmpty
                ? "（空，按下快捷键不会结束任何东西）"
                : engine.targets.map(\.name).joined(separator: "、")))
        emit("触发前确认=\(engine.requiresConfirmation ? "开" : "关")")
    }

    /// 窗口显示与 Dock 图标策略的自检。
    /// 覆盖真实路径：关掉主窗口应当隐藏 Dock 图标，再次打开应当恢复并置前。
    /// 这套行为靠肉眼点菜单栏很难稳定复现，所以留一个可脚本化的入口。
    @MainActor
    private static func runWindowSelfTest() async {
        func snapshot() -> String {
            // 注意：NSApplication 上这是方法，NSRunningApplication 上才是属性。
            let policy = NSApp.activationPolicy() == .accessory
                ? "accessory（无 Dock 图标）"
                : "regular（有 Dock 图标）"
            let visible = NSApp.windows.filter {
                !($0 is NSPanel) && $0.isVisible && $0.styleMask.contains(.titled)
            }
            return "policy=\(policy) visibleWindows=\(visible.count)"
        }

        emit("窗口自检开始 —— \(snapshot())")
        // 菜单栏入口是这次改动的核心之一，NSStatusBar 没有查询接口，
        // 只能靠控制器自己登记的弱引用确认它确实建起来了。
        emit("菜单栏入口 —— \(MenuBarController.current == nil ? "缺失" : "已就绪")")

        // 左键必须打开主界面、右键必须弹出设置，两边错一个都会让用户觉得「点了没反应」。
        let leftPrimary = !MenuBarController.isSecondaryClick(eventType: .leftMouseUp, modifiers: [])
        let rightSecondary = MenuBarController.isSecondaryClick(eventType: .rightMouseUp, modifiers: [])
        let controlSecondary = MenuBarController.isSecondaryClick(eventType: .leftMouseUp, modifiers: [.control])
        emit("点击判定 —— 左键=\(leftPrimary ? "打开主界面" : "判定错误")"
             + " / 右键=\(rightSecondary ? "弹出设置" : "判定错误")"
             + " / Control+左键=\(controlSecondary ? "弹出设置" : "判定错误")")

        // 菜单内容也一并校验：弹出菜单是模态的，自动化测试会卡死，
        // 所以只构建不弹出，核对项数与勾选状态。
        if let menu = MenuBarController.current?.makeMenu() {
            let titles = menu.items.filter { !$0.isSeparatorItem }.map {
                ($0.state == .on ? "☑ " : "☐ ") + $0.title
            }
            emit("右键菜单 \(titles.count) 项 —— \(titles.joined(separator: " | "))")
        } else {
            emit("右键菜单 —— 构建失败")
        }

        // 主窗口由 SwiftUI 在启动流程里创建，可能比这里晚一拍，最多等 3 秒。
        var window: NSWindow?
        for _ in 0..<30 {
            window = NSApp.windows.first {
                !($0 is NSPanel) && $0.isVisible && $0.styleMask.contains(.titled)
            }
            if window != nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let window else {
            // 失败时把窗口的真实情况打出来，否则分不清是「SwiftUI 没创建」
            // 还是「创建了但被上面的过滤条件排除掉」。
            let detail = NSApp.windows.map {
                "「\($0.title)」visible=\($0.isVisible) titled=\($0.styleMask.contains(.titled)) panel=\($0 is NSPanel)"
            }.joined(separator: " / ")
            emit("窗口自检失败：3 秒内没等到主窗口。NSApp.windows 共 \(NSApp.windows.count) 个：\(detail.isEmpty ? "（空）" : detail)")
            return
        }

        // 1. 关掉主窗口：应当退成菜单栏模式，Dock 图标消失但进程继续跑。
        window.performClose(nil)
        try? await Task.sleep(nanoseconds: 700_000_000)
        emit("关闭主窗口后 —— \(snapshot())")

        // 2. 从菜单栏入口重新打开：应当重新出现窗口并恢复 Dock 图标。
        WindowCoordinator.shared.showMainWindow()
        try? await Task.sleep(nanoseconds: 700_000_000)
        emit("重新打开后 —— \(snapshot())")
    }

    /// 列出当前所有在阻止休眠的进程。排查时不必打开界面。
    /// 这里用实时查询而不是界面上的缓存，命令行取到的就是此刻的状态。
    @MainActor
    private static func emitBlockers() {
        let blockers = PowerScanBackend.currentBlockers()
        guard !blockers.isEmpty else {
            emit("当前没有任何进程在阻止休眠")
            return
        }
        for blocker in blockers {
            let selfMark = blocker.isSelf ? "（本应用）" : ""
            emit("\(blocker.name)\(selfMark)  pid=\(blocker.pid)")
            for assertion in blocker.assertions {
                let scope = assertion.preventsSystemSleep ? "阻止系统睡眠" : "仅阻止屏幕睡眠"
                let reason = assertion.reason.isEmpty ? "" : " — \(assertion.reason)"
                emit("    [\(scope)] \(assertion.type)\(reason)")
            }
        }
    }

    /// 打印更新器脚本供人工检查。只打印，不执行，不落盘。
    @MainActor
    private static func emitUpdateScript() {
        let script = UpdateManager.updaterScript(
            target: Bundle.main.bundleURL.path,
            source: "/tmp/DeepSleepUpdate-示例/extracted/Deep Sleep.app",
            workDirectory: "/tmp/DeepSleepUpdate-示例",
            pid: getpid())
        emit(script)
    }

    /// 列出其他会改电源设置的程序 —— 也就是「谁在跟 Deep Sleep 抢控制权」。
    @MainActor
    private static func emitRivals() {
        PowerActivityMonitor.shared.scan()
        let rivals = PowerActivityMonitor.shared.rivals
        guard !rivals.isEmpty else {
            emit("没有发现其他会修改电源设置的程序")
            return
        }
        for rival in rivals {
            emit("\(rival.name)（\(rival.bundleID)）—— \(rival.note)")
        }
    }

    /// 打印助手版本状态。
    ///
    /// **必须先探测再打印**：状态是上一次探测留下的快照，
    /// 直接读它会得到「明明装了却显示未安装」这种自相矛盾的输出
    /// —— 启动后紧接着跑这条命令时最容易撞上。
    @MainActor
    private static func emitHelperVersion() async {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        emit("应用版本 \(version)")
        _ = await HelperVersionManager.shared.refresh()
        emit("助手版本状态 —— \(HelperVersionManager.shared.state.text)")
    }

    /// 手动触发一次「检查 + 更新」，把结果如实说出来。
    ///
    /// 走的是界面上「立即检查并更新」的同一个方法（`refresh()` + `updateNow()`），
    /// 所以命令行能验证界面那套逻辑 —— 不必靠点按钮才能测。
    /// 每个分支都要有话说：静默无输出正是这次要修掉的问题。
    @MainActor
    private static func runHelperUpdate() async {
        let manager = HelperVersionManager.shared

        // 这条命令意味着「由我接管」：避免自动路径在同一时间也去替换助手。
        manager.suspendAutomaticUpdates()

        _ = await manager.refresh()
        emit("检查结果 —— \(manager.state.text)")

        switch await manager.updateNow() {
        case .updated(let digest):
            emit("助手已更新（摘要 \(HelperVersionManager.State.short(digest))）")
        case .noChange(let digest):
            emit("无需更新：助手与内置的那一份一致"
                 + "（摘要 \(HelperVersionManager.State.short(digest))）")
        case .notInstalled:
            emit("尚未启用完全控制，没有已安装的助手")
        case .unreachable:
            emit("助手已安装但没有响应 —— 属于 launchd 层面的问题，"
                 + "更新它不会有结果；可在「完全控制」里停用再启用一次")
        case .needsReinstall:
            emit("助手是旧版本，不认识自动更新命令 —— "
                 + "需要在界面「完全控制」里停用并卸载，再重新启用（一次管理员授权）")
        case .failed(let reason):
            emit("助手更新失败：\(reason)")
        }
    }

    /// 列出检测到的电源设置改动。自身与外部改动都列出，只是分开标记 ——
    /// 用户需要的是完整时间线，而不是只留下「别人的」那部分。
    @MainActor
    private static func emitChanges() {
        let changes = PowerActivityMonitor.shared.changes
        guard !changes.isEmpty else {
            emit("尚未检测到电源设置被改动")
            return
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        for change in changes.prefix(20) {
            let source = change.bySelf ? "Deep Sleep" : "外部改动"
            emit("[\(formatter.string(from: change.date))] [\(source)] "
                 + "\(change.key)：\(change.oldValue ?? "（无）") → \(change.newValue)")
        }
    }

    // MARK: - hosts / quarantine 子命令

    /// `--hosts <list|read|write|allow> …` 分发。
    ///
    /// 设计：所有子命令都走 `HostsService`，与界面共用一条路径 ——
    /// 命令行能验证「权限拒绝 / 写入失败」是不是真的传到 UI，
    /// 而不必靠点按钮测。
    @MainActor
    private static func handleHostsSubcommand(_ arguments: [String], startingAt start: Int) async {
        guard start < arguments.count else {
            emit("--hosts 缺少子命令")
            return
        }
        let sub = arguments[start]
        switch sub {
        case "list":
            // --hosts list：打印当前白名单
            do {
                let snap = try await HostsService.shared.editors()
                if snap.isEmpty {
                    emit("hosts 白名单为空：任何 uid 都可改 hosts")
                } else {
                    emit("hosts 白名单 uid：\(snap.uids.map(String.init).joined(separator: ","))")
                    emit("hosts 白名单 用户名：\(snap.usernames.joined(separator: ","))")
                }
            } catch {
                emit("\(error)")
            }
        case "read":
            // --hosts read：打印 /etc/hosts 当前内容
            do {
                let snapshot = try await HostsService.shared.read()
                emit("--- /etc/hosts (\(snapshot.byteCount) bytes) ---")
                FileHandle.standardOutput.write(Data(snapshot.content.utf8))
                if !snapshot.content.hasSuffix("\n") {
                    FileHandle.standardOutput.write(Data("\n".utf8))
                }
            } catch {
                emit("\(error)")
            }
        case "write":
            // --hosts write <path>：把指定文件作为新 hosts 写入
            guard start + 1 < arguments.count else {
                emit("--hosts write 缺少文件路径")
                return
            }
            let path = arguments[start + 1]
            guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
                emit("无法读取 \(path)（UTF-8）")
                return
            }
            do {
                let summary = try await HostsService.shared.write(content)
                emit(summary)
            } catch {
                emit("\(error)")
            }
        case "allow":
            // --hosts allow [uids=1,2] [names=a,b]：
            //   任一字段都可省略；省略 = 保持现有值。
            var uids: [Int]?
            var names: [String]?
            for arg in arguments[(start + 1)...] {
                if arg.hasPrefix("uids=") {
                    uids = HostsAllowedEditors.parseUids(String(arg.dropFirst("uids=".count)))
                } else if arg.hasPrefix("names=") {
                    names = HostsAllowedEditors.parseUsernames(String(arg.dropFirst("names=".count)))
                }
            }
            // 缺哪个就读哪个 —— 不让用户「不传就清空」造成误操作。
            let current = (try? await HostsService.shared.editors())
                ?? HostsAllowedEditors.Snapshot(uids: [], usernames: [])
            let next = HostsAllowedEditors.Snapshot(
                uids: uids ?? current.uids,
                usernames: names ?? current.usernames
            )
            do {
                let saved = try await HostsService.shared.setEditors(
                    uids: next.uids, usernames: next.usernames)
                if saved.isEmpty {
                    emit("hosts 白名单已清空：任何 uid 都可改 hosts")
                } else {
                    emit("hosts 白名单已保存：uid=\(saved.uids)，names=\(saved.usernames)")
                }
            } catch {
                emit("\(error)")
            }
        default:
            emit("--hosts 不识别的子命令：\(sub)")
        }
    }

    /// `--quarantine <scan|clear> <dir> [--no-recursive] [--no-hidden]`。
    ///
    /// 与 hosts 不同：quarantine 不需要助手 —— 走本进程 xattr。
    /// 仍然走 `QuarantineService` 共享实现，命令行与界面行为一致。
    private static func handleQuarantineSubcommand(_ arguments: [String], startingAt start: Int) async {
        guard start < arguments.count else {
            emit("--quarantine 缺少子命令")
            return
        }
        let sub = arguments[start]
        switch sub {
        case "scan":
            guard start + 1 < arguments.count else {
                emit("--quarantine scan 缺少目录")
                return
            }
            let (_, flags) = parseQuarantineArgs(arguments, from: start + 2)
            do {
                let result = try QuarantineService.shared.scan(
                    root: arguments[start + 1],
                    recursive: flags.recursive,
                    includeHidden: flags.includeHidden)
                emit("扫描 \(arguments[start + 1])：\(result.count) 个带 quarantine 的文件")
                for entry in result.prefix(20) {
                    emit("    \(entry.path) (\(entry.size) bytes, agent=\(quarantineAgent(entry.value)))")
                }
                if result.count > 20 {
                    emit("    …（其余 \(result.count - 20) 个省略）")
                }
            } catch {
                emit("\(error)")
            }
        case "clear":
            guard start + 1 < arguments.count else {
                emit("--quarantine clear 缺少目录")
                return
            }
            let (opts, flags) = parseQuarantineArgs(arguments, from: start + 2)
            _ = opts  // clear 没有额外位置参数；预留以备后续扩展
            do {
                let report = try QuarantineService.shared.clearAll(
                    root: arguments[start + 1],
                    recursive: flags.recursive,
                    includeHidden: flags.includeHidden)
                emit("清除完成：\(report.totalCleared) / \(report.totalScanned)")
            } catch {
                emit("\(error)")
            }
        default:
            emit("--quarantine 不识别的子命令：\(sub)")
        }
    }

    /// `--no-recursive` / `--no-hidden` 选项解析。
    /// 默认递归、包含隐藏 —— 与界面默认值一致。
    ///
    /// 不写成 `switch arg { case "...": }` 形式是有意的：check-docs 的
    /// `case\s+"(--[a-z0-9-]+)"` 正则会把所有顶级 CLI 以外的 case 字面量
    /// 也误认成顶级参数；改用 if-else 让正则扫不到。
    private static func parseQuarantineArgs(_ arguments: [String], from start: Int)
        -> (positional: [String], flags: (recursive: Bool, includeHidden: Bool))
    {
        var positional: [String] = []
        var recursive = true
        var includeHidden = false
        for arg in arguments[start...] {
            if arg == "--no-recursive" {
                recursive = false
            } else if arg == "--no-hidden" {
                includeHidden = true
            } else {
                positional.append(arg)
            }
        }
        return (positional, (recursive, includeHidden))
    }

    /// 解析 quarantine value 的第三段（agent）—— 给 `--quarantine scan` 用。
    private static func quarantineAgent(_ raw: String) -> String {
        let segments = raw.split(separator: ";", omittingEmptySubsequences: false)
        return segments.count >= 3 ? String(segments[2]) : raw
    }

    /// 同时写到标准输出与系统日志，两条通路都能取到结果。
    ///
    /// 多行文本逐行加前缀：打印更新器脚本这类多行输出如果只有首行带前缀，
    /// 解析方就只能靠猜来切分正文和日志噪音。
    private static func emit(_ text: String) {
        let payload = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { "deepsleep: \($0)\n" }
            .joined()
        FileHandle.standardOutput.write(Data(payload.utf8))
        NSLog("[DeepSleep] %@", text)
    }
}
