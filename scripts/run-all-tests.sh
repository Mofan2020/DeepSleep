#!/bin/bash
# DeepSleep 全量自测回归
# 用法：bash scripts/run-all-tests.sh
# 每个脚本的编译依赖不统一，失败时打印命令供人工排查。

cd "$(dirname "$0")/.." || exit 1
ROOT=$(pwd)
PASS=0
FAIL=0
FAILED_LIST=()

run() {
    local name="$1"; shift
    local out
    out=$("$@" 2>&1)
    local code=$?
    local ok_count failed_count
    # 两种断言风格：逐项 [通过]/[失败]（check 函数）与整体 OK/FAIL（probe 风格）
    ok_count=$(printf '%s' "$out" | grep -cE '\[通过\]|^OK:')
    failed_count=$(printf '%s' "$out" | grep -cE '\[失败\]|^FAIL')
    if [ $code -eq 0 ]; then
        printf '  ✓ %-42s 通过 %s 项\n' "$name" "$ok_count"
        PASS=$((PASS + ok_count))
    else
        printf '  ✗ %-42s 退出码 %s（失败 %s 项）\n' "$name" "$code" "$failed_count"
        printf '%s\n' "$out" | grep '\[失败\]' | head -5 | sed 's/^/      /'
        FAILED_LIST+=("$name")
        FAIL=$((FAIL + 1))
    fi
}

# 多语言底座：界面文案现在走 L10n，任何编译到 Core / Shared / Views 的测试
# 都间接依赖它。统一在这里补进编译清单，省得每个用例各写一遍
# （漏了就是 `cannot find 'L10n' in scope`，一次红二十多个）。
L10N_SOURCE="Shared/L10n.swift"

build_and_run() {
    local name="$1"; local outbin="$2"; shift 2
    if ! swiftc -parse-as-library "$L10N_SOURCE" "$@" -o "$outbin" 2>/tmp/ds_compile_err.txt; then
        printf '  ✗ %-42s 编译失败\n' "$name"
        head -8 /tmp/ds_compile_err.txt | sed 's/^/      /'
        FAILED_LIST+=("$name")
        FAIL=$((FAIL + 1))
        return
    fi
    run "$name" "$outbin"
}

# 需要注入环境变量的测试。格式：build_and_run_env <名> <KEY=VAL> <输出路径> <源码...>
# 用途：测试要写 UserDefaults，但键名跟 App 真实在用的撞了 ——
#       拿 .standard 去写会改掉用户自己的配置，必须换个 suite。
build_and_run_env() {
    local name="$1"; local envspec="$2"; local outbin="$3"; shift 3
    if ! swiftc -parse-as-library "$L10N_SOURCE" "$@" -o "$outbin" 2>/tmp/ds_compile_err.txt; then
        printf '  ✗ %-42s 编译失败\n' "$name"
        head -8 /tmp/ds_compile_err.txt | sed 's/^/      /'
        FAILED_LIST+=("$name")
        FAIL=$((FAIL + 1))
        return
    fi
    local out code ok_count failed_count
    out=$(env "$envspec" "$outbin" 2>&1)
    code=$?
    ok_count=$(printf '%s' "$out" | grep -cE '\[通过\]|^OK:')
    failed_count=$(printf '%s' "$out" | grep -cE '\[失败\]|^FAIL')
    if [ $code -eq 0 ]; then
        printf '  ✓ %-42s 通过 %s 项\n' "$name" "$ok_count"
        PASS=$((PASS + ok_count))
    else
        printf '  ✗ %-42s 退出码 %s（失败 %s 项）\n' "$name" "$code" "$failed_count"
        printf '%s\n' "$out" | grep '\[失败\]' | head -5 | sed 's/^/      /'
        FAILED_LIST+=("$name")
        FAIL=$((FAIL + 1))
    fi
}

# 需要额外 swiftc 参数的（比如 -framework）。参数原样传给 swiftc，
# 不强制加 -parse-as-library —— 用例自己决定。
build_and_run_raw() {
    local name="$1"; local outbin="$2"; shift 2
    if ! swiftc -parse-as-library "$L10N_SOURCE" "$@" -o "$outbin" 2>/tmp/ds_compile_err.txt; then
        printf '  ✗ %-42s 编译失败\n' "$name"
        head -8 /tmp/ds_compile_err.txt | sed 's/^/      /'
        FAILED_LIST+=("$name")
        FAIL=$((FAIL + 1))
        return
    fi
    run "$name" "$outbin"
}

echo "=== DeepSleep 自测回归 ==="

build_and_run "version-compare"      /tmp/t_version  Shared/Version.swift scripts/test-version-compare.swift
build_and_run "update-flow"          /tmp/t_updateflow Shared/Version.swift DeepSleep/Core/UpdateFlow.swift scripts/test-update-flow.swift
build_and_run "update-channel"       /tmp/t_updatechannel DeepSleep/Core/UpdateChannel.swift scripts/test-update-channel.swift
build_and_run "hexo-project"         /tmp/t_hexo DeepSleep/Core/HexoProject.swift scripts/test-hexo-project.swift
build_and_run "trustme-policy"       /tmp/t_trustme DeepSleep/Core/TrustMeModels.swift scripts/test-trustme-policy.swift
build_and_run "trustme-service"      /tmp/t_trustme_service DeepSleep/Core/TrustMeModels.swift DeepSleep/Core/KeychainVault.swift DeepSleep/Core/SystemPermissionChecks.swift DeepSleep/Core/TrustMeService.swift scripts/test-trustme-service.swift
build_and_run "photo-import-policy"  /tmp/t_photo_policy DeepSleep/Core/PhotoImportModels.swift scripts/test-photo-import-policy.swift
build_and_run "photo-import-service" /tmp/t_photo_service DeepSleep/Core/PhotoImportModels.swift DeepSleep/Core/PhotoImportPersistence.swift DeepSleep/Core/PhotoImportService.swift scripts/test-photo-import-service.swift
build_and_run "deploy-catalog"       /tmp/t_deploy_catalog DeepSleep/Core/DeployCatalog.swift scripts/test-deploy-catalog.swift
build_and_run "cloudflare-tunnel"    /tmp/t_cf_tunnel DeepSleep/Core/CloudflareTunnel.swift scripts/test-cloudflare-tunnel.swift
build_and_run "nice-page-size"       /tmp/t_nice     Shared/NicePageSize.swift scripts/test-nice-page-size.swift
build_and_run "hosts-allowed-editors" /tmp/t_hosts   Shared/HelperProtocol.swift Shared/HostsAllowedEditors.swift scripts/test-hosts-allowed-editors.swift
build_and_run "pmset-parse"          /tmp/t_pmset    Shared/PMSetOutput.swift scripts/test-pmset-parse.swift
build_and_run "process-guard"        /tmp/t_guard    Shared/ProcessInventory.swift Shared/ProcessGuard.swift Shared/ProcessPriority.swift Shared/TerminationReport.swift scripts/test-process-guard.swift
build_and_run "process-snapshot"     /tmp/t_snap     Shared/ProcessStats.swift Shared/HelperProtocol.swift Shared/ProcessSnapshot.swift Shared/ProcessPriority.swift Shared/ProcessInventory.swift Shared/CPUAccounting.swift scripts/test-process-snapshot.swift
build_and_run "process-stats"        /tmp/t_stats    Shared/ProcessStats.swift scripts/test-process-stats.swift
build_and_run "servermode-fsm"       /tmp/t_smode    Shared/ServerModeIdlePolicy.swift scripts/test-servermode-fsm.swift
build_and_run_env "monitor-config" "DEEPSLEEP_MONITOR_CONFIG_SUITE=com.skyc8266.deepsleep.tests.monitor-config" /tmp/t_mcfg Shared/NicePageSize.swift DeepSleep/Core/MonitorConfig.swift scripts/test-monitor-config.swift
build_and_run "cpu-temp-alert"       /tmp/t_cputempalert Shared/CPUTemperatureAlert.swift scripts/test-cpu-temperature-alert.swift
build_and_run "idle-time"            /tmp/t_idle     Shared/IdleTime.swift scripts/test-idle-time.swift
build_and_run "selfupdate"           /tmp/t_selfupd  Shared/HelperProtocol.swift DeepSleepHelper/SelfUpdate.swift scripts/test-selfupdate.swift
build_and_run "auto-start-manager"   /tmp/t_autostart DeepSleep/Core/AutoStartManager.swift scripts/test-auto-start-manager.swift
build_and_run "cpu-temperature-decode" /tmp/t_cputemp DeepSleepHelper/SMCTemperature.swift Shared/CPUTemperatureSample.swift scripts/test-cpu-temperature-decode.swift
build_and_run "fan-models"          /tmp/t_fanmodels Shared/FanModels.swift scripts/test-fan-models.swift
build_and_run "fan-mode-store"      /tmp/t_fanmodestore DeepSleep/Core/FanMode.swift DeepSleep/Core/FanModeStore.swift scripts/test-fan-mode-store.swift
build_and_run "fan-stall"           /tmp/t_fanstall Shared/FanModels.swift Shared/FanWriteFailureTracker.swift scripts/test-fan-stall.swift
build_and_run "cpu-accounting"      /tmp/t_cpuacct Shared/CPUAccounting.swift scripts/test-cpu-accounting.swift
build_and_run "fan-control"         /tmp/t_fanctl Shared/FanModels.swift Shared/HelperProtocol.swift Shared/UnixSocket.swift DeepSleep/Privileged/HelperClient.swift DeepSleep/Core/ThermalMonitor.swift DeepSleep/Core/FanMode.swift DeepSleep/Core/FanModeStore.swift DeepSleep/Core/RunState.swift DeepSleep/Core/FanController.swift DeepSleep/Core/FanDisclaimer.swift scripts/test-fan-control.swift
build_and_run "alert-rules"         /tmp/t_alertrules DeepSleep/Core/AlertRule.swift DeepSleep/Core/AlertRuleEngine.swift scripts/test-alert-rules.swift
build_and_run "disk-idle-assertion" /tmp/t_diskidle scripts/test-disk-idle-assertion.swift
build_and_run_raw "cgeventtap"       /tmp/t_cgevtap  -parse-as-library -framework ApplicationServices scripts/test-cgeventtap.swift

# check-docs.py 自身的负向测试：故意改坏文档，确认校验器会拦。
# 它是 Python 脚本不是 Swift，单独跑。
if [ -f scripts/test-check-docs.py ]; then
    if python3 scripts/test-check-docs.py > /tmp/t_checkdocs.log 2>&1; then
        printf '  ✓ %-42s 通过\n' "check-docs 负向测试"
        PASS=$((PASS + 1))
    else
        printf '  ✗ %-42s 有失败项\n' "check-docs 负向测试"
        grep '\[失败\]' /tmp/t_checkdocs.log | head -5 | sed 's/^/      /'
        FAILED_LIST+=("check-docs 负向测试")
        FAIL=$((FAIL + 1))
    fi
fi

# 多语言一致性：源码里的每条中文 key 都要有英文译文，占位符个数要对得上。
# 改了一句中文文案而没同步译文时不会报错，只会安静地显示中文，所以必须有这道检查。
if [ -f scripts/check-l10n.py ]; then
    if python3 scripts/check-l10n.py > /tmp/t_l10n.log 2>&1; then
        printf '  ✓ %-42s 通过\n' "多语言一致性" "$(grep -m1 '源码 key' /tmp/t_l10n.log)"
        PASS=$((PASS + 1))
    else
        printf '  ✗ %-42s 有缺译或不匹配\n' "多语言一致性"
        sed -n '2,8p' /tmp/t_l10n.log | sed 's/^/      /'
        FAILED_LIST+=("多语言一致性")
        FAIL=$((FAIL + 1))
    fi
fi

# 助手 socket 的访问控制：权限必须写在连接时的现算上，不能冻结在启动那一刻。
# 写错的那一版编译得过、跑得起来，只有在真机重启之后才会暴露（开机时
# 守护进程比用户登录起得早，那一刻没有控制台用户），所以只能靠读源码守。
if [ -f scripts/check-helper-socket-acl.py ]; then
    if python3 scripts/check-helper-socket-acl.py > /tmp/t_helper_acl.log 2>&1; then
        printf '  ✓ %-42s 通过 %s 项\n' "助手 socket 访问控制" "$(grep -c '^\[通过\]' /tmp/t_helper_acl.log)"
        PASS=$((PASS + 1))
    else
        printf '  ✗ %-42s 有失败项\n' "助手 socket 访问控制"
        grep '^\[失败\]' /tmp/t_helper_acl.log | head -5 | sed 's/^/      /'
        FAILED_LIST+=("助手 socket 访问控制")
        FAIL=$((FAIL + 1))
    fi
fi

# 保活独立性检查：保活不许依赖网关（网关随时可能被移除）。
# 这是 Python 脚本不是 Swift，单独跑。
if [ -f scripts/check-keepalive-isolation.py ]; then
    if python3 scripts/check-keepalive-isolation.py > /tmp/t_ka_isolation.log 2>&1; then
        printf '  ✓ %-42s 通过\n' "保活独立性检查"
        PASS=$((PASS + 1))
    else
        printf '  ✗ %-42s 有失败项\n' "保活独立性检查"
        grep -E '^\s+[0-9]+\.' /tmp/t_ka_isolation.log | head -5 | sed 's/^/      /'
        FAILED_LIST+=("保活独立性检查")
        FAIL=$((FAIL + 1))
    fi
fi
build_and_run "keepalive-url"        /tmp/t_kaurl    DeepSleep/AIKeepAlive/KeepAliveModels.swift scripts/test-keepalive-url.swift
build_and_run "keepalive-keychain-access" /tmp/t_kakc DeepSleep/AIKeepAlive/KeepAliveKeychainAccess.swift scripts/test-keepalive-keychain-access.swift
build_and_run "keychain-authorizer"  /tmp/t_kcauthz DeepSleep/Core/KeychainVault.swift DeepSleep/AIKeepAlive/KeepAliveKeychainAuthorizer.swift DeepSleep/AIKeepAlive/KeepAliveKeychain.swift DeepSleep/AIKeepAlive/KeepAliveKeychainAccess.swift scripts/test-keychain-authorizer.swift
build_and_run "code-sign-identity"  /tmp/t_sigid   scripts/test-code-sign-identity.swift
# keychain-auth-behavior **故意不放进回归**：它要弹钥匙串授权框、要人输密码，
# 跑一次弹一次，密码长的话每弹一次都是折磨。默认跳过，要跑得显式设
# DS_KEYCHAIN_AUTH_TEST=1，而且跑之前要跟用户打招呼。
# 说明见 scripts/test-keychain-auth-behavior.swift 顶部。
# build_and_run "keychain-auth-behavior" /tmp/t_kcauth scripts/test-keychain-auth-behavior.swift
build_and_run "lsof-service"         /tmp/t_lsof    DeepSleep/Core/ExternalCommand.swift DeepSleep/Core/LsofService.swift scripts/test-lsof-service.swift
# 端口占用强制退出：5 秒普通退出窗口、到期 SIGKILL、部分退出 / 被拒绝 / 进度护栏。
build_and_run "devtools-port-termination" /tmp/t_portkill \
    DeepSleep/Core/DevPortTermination.swift scripts/test-devtools-port-termination.swift
build_and_run "toolbox-layout"       /tmp/t_tblay    DeepSleep/Views/ToolboxLayout.swift scripts/test-toolbox-layout.swift
build_and_run "toolbox-gate"         /tmp/t_tbgate   DeepSleep/Views/ToolboxLayout.swift DeepSleep/AIKeepAlive/KeepAliveModels.swift DeepSleep/AIKeepAlive/KeepAliveError.swift DeepSleep/AIKeepAlive/KeepAliveStore.swift DeepSleep/Core/KeychainVault.swift DeepSleep/AIKeepAlive/KeepAliveKeychain.swift DeepSleep/AIKeepAlive/KeepAliveKeychainAccess.swift scripts/test-toolbox-gate.swift
build_and_run "keepalive-schedule"   /tmp/t_kasch    scripts/test-support/KeepAliveTestStubs.swift DeepSleep/AIKeepAlive/KeepAliveModels.swift DeepSleep/AIKeepAlive/KeepAliveError.swift DeepSleep/AIKeepAlive/KeepAliveStore.swift DeepSleep/AIKeepAlive/KeepAliveKeychainAccess.swift DeepSleep/AIKeepAlive/KeepAliveClient.swift DeepSleep/AIKeepAlive/KeepAliveEngine.swift scripts/test-keepalive-schedule.swift
build_and_run "keepalive-backoff"    /tmp/t_kabk     scripts/test-support/KeepAliveTestStubs.swift DeepSleep/AIKeepAlive/KeepAliveModels.swift DeepSleep/AIKeepAlive/KeepAliveError.swift DeepSleep/AIKeepAlive/KeepAliveStore.swift DeepSleep/AIKeepAlive/KeepAliveKeychainAccess.swift DeepSleep/AIKeepAlive/KeepAliveClient.swift DeepSleep/AIKeepAlive/KeepAliveEngine.swift scripts/test-keepalive-backoff-timing.swift
build_and_run "shell-config"         /tmp/t_shellcfg DeepSleep/Core/ShellConfigService.swift scripts/test-shell-config.swift
build_and_run_raw "image-upscaler"  /tmp/t_upscale -sdk $(xcrun --show-sdk-path --sdk macosx) -target arm64-apple-macos26.0 DeepSleep/Core/UpscaleMethod.swift DeepSleep/Core/ImageUpscaler.swift scripts/test-image-upscaler.swift
# 批量超分的队列规则：并发数推荐 / 输出重名 / 先进先出 / 汇总。
# 纯逻辑（UpscaleMethod 已拆出来，不必为了测队列把图像框架拖进来）。
build_and_run "upscale-queue"       /tmp/t_upqueue DeepSleep/Core/UpscaleMethod.swift DeepSleep/Core/UpscaleQueue.swift scripts/test-upscale-queue.swift
# 批量超分的**端到端**：真造 PNG、真跑队列、真检查输出尺寸。
# 光测策略只能证明「该开几个」，证明不了「开了真能跑完」——
# isBatchRunning 没置起来这种 bug 只有真跑一遍才看得见（已抓到一次）。
build_and_run_raw "upscale-runner"  /tmp/t_uprunner -sdk $(xcrun --show-sdk-path --sdk macosx) -target arm64-apple-macos26.0 DeepSleep/Core/UpscaleMethod.swift DeepSleep/Core/ImageUpscaler.swift DeepSleep/Core/UpscaleQueue.swift DeepSleep/Core/UpscaleQueueRunner.swift scripts/test-upscale-runner.swift
# chmod 的权限值换算：八进制↔符号互转、非法输入、特殊位、预设、边界。
build_and_run "chmod-calculator"    /tmp/t_chmod   DeepSleep/Core/ChmodCalculator.swift DeepSleep/Core/ChmodService.swift scripts/test-chmod-calculator.swift
# 代码签名：嵌套代码顺序、Mach-O 识别、未签名如实报告、真签名/真验证。
build_and_run "code-sign-service"   /tmp/t_codesign DeepSleep/Core/CodeSignService.swift scripts/test-code-sign-service.swift
# 音频控制的纯逻辑：增益曲线 / clamp / 同 bundleID 合并 / 存储键。
# 音频引擎本身要真机才有意义，不进回归；能脱离硬件验证的部分全在这里。
build_and_run "audio-control"      /tmp/t_audio   DeepSleep/Core/AudioControlModels.swift scripts/test-audio-control.swift

# ---------------------------------------------------------------- v1.10.0
# 系统监控的换算与格式化（纯逻辑，Shared/ 里那份）。
build_and_run "system-metrics"      /tmp/t_sysmetrics Shared/SystemMetrics.swift scripts/test-system-metrics.swift
# GPU / NPU 使用率的解码（纯逻辑，Shared/ 里那份）。
build_and_run "npu-gpu-metrics"     /tmp/t_npngpu Shared/NgAcceleratorMetrics.swift scripts/test-npu-gpu-metrics.swift
# 设备诊断的判定层（纯逻辑，构造「事实」驱动，不碰真机状态）。
build_and_run "diagnostic-rules"    /tmp/t_diag    Shared/DiagnosticModel.swift DeepSleep/Core/DiagnosticsExtras.swift scripts/test-diagnostic-rules.swift
# 第二批设备诊断检查项（系统隐藏配置 + 已安装软件 / 开发环境）的判定层。
build_and_run "diagnostic-rules2"   /tmp/t_diag2   Shared/DiagnosticModel.swift DeepSleep/Core/DiagnosticsExtras.swift DeepSleep/Core/DiagnosticsExtras2.swift scripts/test-diagnostic-rules2.swift
# 问题导向诊断的聚焦层：症状 → 现有报告条目 → 结论聚合。
# 这条会回读产出诊断条目的三个源文件核对映射里的 id ——
# 映射里猜一个不存在的 id（`dg2.dns` 写成 `dg.dns`）只有这里能抓住。
build_and_run "diagnostic-focus"    /tmp/t_diagfocus Shared/DiagnosticModel.swift DeepSleep/Core/DiagnosticFocus.swift scripts/test-diagnostic-focus.swift
# 针对性排查的执行协调器：一次采集 → 聚焦；空报告 / 失败 / 取消各自是一种状态。
build_and_run "diagnostic-focus-runner" /tmp/t_diagfocus_runner Shared/DiagnosticModel.swift DeepSleep/Core/DiagnosticFocus.swift DeepSleep/Core/DiagnosticFocusRunner.swift scripts/test-diagnostic-focus-runner.swift
# WOL 的魔术包构造与 MAC 解析：发错了在界面上看不出来，只能在这里挡。
# 依赖里带上了助手协议 / socket / 客户端：WOLService 现在会请特权助手
# 读邻居表（兜底），编译期需要这几个文件。ExternalCommand 是 WOL 跑外部
# 命令的依赖（v1.11.4 起），也要带上。
build_and_run "wol-packet"          /tmp/t_wol     Shared/HelperProtocol.swift Shared/UnixSocket.swift DeepSleep/Privileged/HelperClient.swift DeepSleep/Core/ExternalCommand.swift DeepSleep/Core/WakeOnLANService.swift scripts/test-wol-packet.swift
# WOL 的邻居表解析与特权助手兜底：ARP / 邻居表 / netstat 三种格式 + 合并 + 摘要三态。
build_and_run "wol-neighbor-table"  /tmp/t_wolneighbor Shared/HelperProtocol.swift Shared/UnixSocket.swift DeepSleep/Privileged/HelperClient.swift DeepSleep/Core/ExternalCommand.swift DeepSleep/Core/WakeOnLANService.swift scripts/test-wol-neighbor-table.swift
# 未响应检测的过滤器与配置。
build_and_run "hang-config"         /tmp/t_hangcfg DeepSleep/Core/HangDetectionConfig.swift scripts/test-hang-config.swift
# 仪表盘的结构护栏：环形仪表 + 卡片网格 + 令牌合规，改坏了不能发版。
build_and_run "dashboard-layout"    /tmp/t_dashlayout scripts/test-dashboard-layout.swift
# 总览卡片排布：默认顺序、显隐、拖动 / 上下移动、旧存档补齐、恢复默认与持久化。
build_and_run "dashboard-card-layout" /tmp/t_dashcards DeepSleep/Views/DashboardLayout.swift scripts/test-dashboard-card-layout.swift
# 界面清理的护栏：说明卡不许回来 + 删除类操作必须带二次确认。
build_and_run "ui-cleanup"          /tmp/t_uicleanup  scripts/test-ui-cleanup.swift
# 未响应判据本身：符号可用性 + 正常应用不许被误报。
# 这条要 AppKit，所以带 sdk 与 target。
build_and_run_raw "hang-verdict"    /tmp/t_hangverdict -parse-as-library -sdk $(xcrun --show-sdk-path --sdk macosx) -target arm64-apple-macos26.0 DeepSleep/Core/HangDetector.swift DeepSleep/Core/HangDetectionConfig.swift scripts/test-hang-verdict.swift
# 外部命令执行器：基本功能 + 超时 + 并发不死锁。
#
# 这条挡的是 v1.11.4 修的「整个未响应」：旧实现在全局队列上同步等命令
# 结束，64 路并发正好占满根队列的线程软上限 —— 死锁。
build_and_run "external-command"   /tmp/t_extcmd   DeepSleep/Core/ExternalCommand.swift scripts/test-external-command.swift

# -{64} 跨重启运行状态恢复
# 跨重启运行状态恢复：存档编解码、恢复判据、服务器模式的倒计时口径。
# 全部是纯逻辑 —— 恢复失败在真机上只表现为「设置没回来」，开发机复现不了。
build_and_run_env "state-restore" \
    "DEEPSLEEP_RUNSTATE_SUITE=com.skyc8266.deepsleep.tests.runstate" \
    /tmp/t_state DeepSleep/Core/RunState.swift DeepSleep/Core/ServerModeIdleWindow.swift \
    DeepSleep/Core/AudioControlModels.swift \
    Shared/ServerModeIdlePolicy.swift scripts/test-state-restore.swift

# -{40} 智能进程调度
# 三层规则的裁决（用户规则 > 内置安全规则 > 智能调度规则）、具体性排序、
# 降权幅度按基准值算、系统硬边界。纯逻辑，给定输入必须给同样输出。
build_and_run "process-scheduling" /tmp/t_sched \
    Shared/ProcessScheduling.swift Shared/ProcessPriority.swift \
    Shared/ProcessGuard.swift Shared/ProcessInventory.swift \
    scripts/test-process-scheduling.swift

# -{40} Plist 读写与编辑
# 类型判定、树形建模、叶子编辑（含数组下标路径）、写回备份与恢复、
# 二进制格式保持。全部在临时目录里做，不碰用户真实 plist。
build_and_run "plist-document" /tmp/t_plist \
    Shared/PlistDocument.swift Shared/PlistKnowledge.swift \
    scripts/test-plist-document.swift

# -{40} 系统监控洞察
# 持续满载、内存泄漏（要能区分正常锯齿）、压缩与 swap、温度、磁盘、负载排队。
# 判据错了界面会给错建议，而数字是真的，所以只能靠断言盯。
build_and_run "system-insights" /tmp/t_insights \
    Shared/SystemInsights.swift Shared/SystemMetrics.swift \
    scripts/test-system-insights.swift

# -{40} 多语言查表与占位符替换
# 用独立 suite，避免测试写掉用户真实选的语言。
# L10n.swift 由 build_and_run_env 统一前置，这里不要再写一遍（会重复声明）。
build_and_run_env "l10n-format" \
    "DEEPSLEEP_L10N_SUITE=com.skyc8266.deepsleep.tests.l10n" \
    /tmp/t_l10n scripts/test-l10n.swift

# ---------------------------------------------------------------- Mini Uptime
# 监控模型与纯规则：状态转换（连续失败几次算故障、连续成功几次算恢复）、
# 重试边界、历史上限、IPv4/IPv6 配置校验。
#
# 这些规则写错的表现是「偶尔看起来正常」—— 连续失败两次就报故障，
# 或者恢复时抖一下又报故障，用户收到的是一次假告警，而日志里每行都写着成功。
# 等出来的结论不算数，只能断言。
build_and_run "mini-uptime-models" /tmp/t_miniuptime_models \
    DeepSleep/Core/MiniUptimeModels.swift \
    scripts/test-mini-uptime-models.swift

# 域名与证书有效期的纯规则：RDAP 解析、域名/HTTPS 目标判定、刷新周期、30 天标黄。
# 不联网；真实 RDAP 与 TLS 查询在应用里跑，这里只测能稳定断言的解析逻辑。
build_and_run "mini-uptime-expiry" /tmp/t_miniuptime_expiry \
    DeepSleep/Core/MiniUptimeModels.swift \
    DeepSleep/Core/MiniUptimeExpiry.swift \
    scripts/test-mini-uptime-expiry.swift

# 探测层与常驻循环：HTTP（URLSession）/ TCP（Network）/ Ping（ping6 参数有坑）/
# DNS（dig 对 NXDOMAIN 也返回 0）。真实用例在本进程里起回环监听器，
# IPv4 与 IPv6 各通一遍 —— v4 通了不代表 v6 通。不连公网。
build_and_run "mini-uptime-service" /tmp/t_miniuptime_service \
    DeepSleep/Core/MiniUptimeModels.swift \
    DeepSleep/Core/MiniUptimeExpiry.swift \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/MiniUptimeService.swift \
    DeepSleep/Core/MiniUptimePersistence.swift \
    scripts/test-mini-uptime-service.swift

# 本机 WebUI：两个 NWListener 分别绑 127.0.0.1 与 ::1，端口相同。
# 两个栈各自真连一遍；端口被占时必须整体失败并说出原因，不许偷偷只留一个栈。
build_and_run "mini-uptime-web" /tmp/t_miniuptime_web \
    DeepSleep/Core/MiniUptimeModels.swift \
    DeepSleep/Core/MiniUptimeExpiry.swift \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/MiniUptimeService.swift \
    DeepSleep/Core/MiniUptimePersistence.swift \
    DeepSleep/Core/MiniUptimeWebServer.swift \
    scripts/test-mini-uptime-web.swift

# ---------------------------------------------------------------- DDNS
# 模型校验、凭据打码、公网 IP 回退、四家服务商适配器（mock HTTP），
# 以及服务层账户/条目/规则/同步/存档。不联网、不碰真实钥匙串。
build_and_run "ddns" /tmp/t_ddns \
    DeepSleep/Core/DDNSModels.swift \
    DeepSleep/Core/DDNSHTTP.swift \
    DeepSleep/Core/DDNSProviders.swift \
    DeepSleep/Core/DDNSProvidersExtraA.swift \
    DeepSleep/Core/DDNSProvidersExtraB.swift \
    DeepSleep/Core/DDNSPublicIP.swift \
    DeepSleep/Core/DDNSCredentials.swift \
    DeepSleep/Core/KeychainVault.swift \
    DeepSleep/Core/DDNSPersistence.swift \
    scripts/test-ddns.swift

build_and_run "ddns-service" /tmp/t_ddns_service \
    DeepSleep/Core/DDNSModels.swift \
    DeepSleep/Core/DDNSHTTP.swift \
    DeepSleep/Core/DDNSProviders.swift \
    DeepSleep/Core/DDNSProvidersExtraA.swift \
    DeepSleep/Core/DDNSProvidersExtraB.swift \
    DeepSleep/Core/DDNSPublicIP.swift \
    DeepSleep/Core/DDNSCredentials.swift \
    DeepSleep/Core/KeychainVault.swift \
    DeepSleep/Core/DDNSPersistence.swift \
    DeepSleep/Core/DDNSService.swift \
    scripts/test-ddns-service.swift

build_and_run "ddns-extra-a" /tmp/t_ddns_extra_a \
    DeepSleep/Core/DDNSModels.swift \
    DeepSleep/Core/DDNSHTTP.swift \
    DeepSleep/Core/DDNSProviders.swift \
    DeepSleep/Core/DDNSProvidersExtraA.swift \
    DeepSleep/Core/DDNSProvidersExtraB.swift \
    scripts/test-ddns-extra-a.swift

build_and_run "ddns-extra-b" /tmp/t_ddns_extra_b \
    DeepSleep/Core/DDNSModels.swift \
    DeepSleep/Core/DDNSHTTP.swift \
    DeepSleep/Core/DDNSProviders.swift \
    DeepSleep/Core/DDNSProvidersExtraA.swift \
    DeepSleep/Core/DDNSProvidersExtraB.swift \
    scripts/test-ddns-extra-b.swift

# ---------------------------------------------------------------- 网络工具
# 命令构造与输出解析：Whois / DNS / Ping 的 executable + arguments 是纯逻辑。
# 这一层不启动进程 —— PATH 解析、目标校验、摘要解析全部用固定样本断言，
# 摘要在哪一行漏了都只有这里看得见（界面上原始输出照常显示）。
build_and_run "network-tool-command" /tmp/t_nettool_cmd \
    DeepSleep/Core/NetworkToolCommand.swift \
    scripts/test-network-tool-command.swift

# 可取消的执行服务：参数转交、校验在启动前、命令缺失、失败映射、取消。
# 最后一段用本机回环地址跑真实的 ping / ping6（不连公网），
# 取消用例同时验证子进程确实退出（kill(pid, 0) 探测）。
build_and_run "network-tools" /tmp/t_nettool_svc \
    DeepSleep/Core/NetworkToolCommand.swift \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/NetworkToolService.swift \
    scripts/test-network-tools.swift

# ---------------------------------------------------------------- 证书工具
# X.509 引擎：ASN.1 / PEM 编码解析、自签 CA、四种用途的叶子证书、
# 扩展字段（KeyUsage / EKU / SAN / SKI / AKI）、签名校验、导入自签 CA、续期。
# 用真实 Security 密钥，不联网、不写钥匙串、不写用户文件。
build_and_run "certificates" /tmp/t_certificates \
    DeepSleep/Core/CertificateModels.swift \
    DeepSleep/Core/CertificateASN1.swift \
    DeepSleep/Core/X509Certificate.swift \
    scripts/test-certificates.swift

build_and_run "certificate-trust" /tmp/t_certificate_trust \
    DeepSleep/Core/CertificateModels.swift \
    DeepSleep/Core/CertificateASN1.swift \
    DeepSleep/Core/X509Certificate.swift \
    DeepSleep/Core/CertificateTrust.swift \
    scripts/test-certificate-trust.swift

# 服务层：签发与校验、信任自动回退、自动与手动续期、导出备份、导入与删除。
# 引擎、钥匙串、存档、信任全部是内存假实现，不碰系统设置。
build_and_run "certificate-service" /tmp/t_certificate_service \
    Shared/HelperProtocol.swift \
    Shared/UnixSocket.swift \
    DeepSleep/Privileged/HelperClient.swift \
    DeepSleep/Core/CertificateModels.swift \
    DeepSleep/Core/CertificateASN1.swift \
    DeepSleep/Core/X509Certificate.swift \
    DeepSleep/Core/CertificateKeychain.swift \
    DeepSleep/Core/KeychainVault.swift \
    DeepSleep/Core/CertificatePersistence.swift \
    DeepSleep/Core/CertificateTrust.swift \
    DeepSleep/Core/CertificateService.swift \
    scripts/test-certificate-service.swift

# ---------------------------------------------------------------- 开发者工具
# 下载层：自动选线、失败换线、分块合并、SHA 校验、取消清理（假传输，不联网）。
build_and_run "devtools-download" /tmp/t_devtools_download \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsRoutes.swift \
    DeepSleep/Core/DevToolsDownloader.swift \
    DeepSleep/Core/SDMDownloadService.swift \
    scripts/test-devtools-download.swift

# 目录布局、存档读写、解压与布局归一化（临时目录）。
build_and_run "devtools-archive" /tmp/t_devtools_archive \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsPaths.swift \
    DeepSleep/Core/DevToolsPersistence.swift \
    DeepSleep/Core/DevToolsArchive.swift \
    scripts/test-devtools-archive.swift

# 运行日志落盘：追加、读回、按条数与天数裁剪、坏行容错、重写与清空（临时目录）。
build_and_run "app-log-store" /tmp/t_applogstore \
    DeepSleep/Core/AppLogStore.swift \
    scripts/test-app-log-store.swift

# 备份中心核心：分类、设置、定时计划、快照、ZIP、恢复、清理。
build_and_run "backup-core" /tmp/t_backup_core \
    DeepSleep/Core/BackupModels.swift \
    DeepSleep/Core/BackupArchive.swift \
    scripts/test-backup.swift

# 备份服务：手动/定时备份、数据库暂停与恢复、导入导出、恢复、清理。
build_and_run "backup-service" /tmp/t_backup_service \
    DeepSleep/Core/BackupModels.swift \
    DeepSleep/Core/BackupArchive.swift \
    DeepSleep/Core/BackupService.swift \
    scripts/test-backup-service.swift

# 配置校验、进程运行器、服务监督（端口探测、优雅停止、意外退出）。
build_and_run "devtools-runtime" /tmp/t_devtools_runtime \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsPaths.swift \
    DeepSleep/Core/DevToolsConfig.swift \
    DeepSleep/Core/DevToolsProcess.swift \
    DeepSleep/Core/DevToolsSupervisor.swift \
    scripts/test-devtools-runtime.swift

# 内置软件目录完整性、默认端口、hosts / zsh 托管区块、PEM 拆分。
build_and_run "devtools-catalog" /tmp/t_devtools_catalog \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsCatalog.swift \
    DeepSleep/Core/DevToolsSpecs.swift \
    DeepSleep/Core/DevToolsConfig.swift \
    DeepSleep/Core/DevToolsPaths.swift \
    DeepSleep/Core/DevToolsManagedBlocks.swift \
    scripts/test-devtools-catalog.swift

# PHP 源码编译计划：扩展选择、依赖顺序与 configure 参数（纯计划检查）。
build_and_run "devtools-source-php" /tmp/t_devtools_source_php \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevPHPExtensions.swift \
    DeepSleep/Core/DevToolsSourceBuilder.swift \
    scripts/test-devtools-source-php.swift

# 站点配置生成：Nginx / Caddy / Apache 的静态、PHP、反代、重定向、CORS、
# 重写规则、手动配置与旧存档兼容（纯字符串生成，不起进程）。
build_and_run "devtools-sites" /tmp/t_devtools_sites \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsConfig.swift \
    DeepSleep/Core/DevToolsPaths.swift \
    DeepSleep/Core/DevToolsSpecs.swift \
    DeepSleep/Core/DevToolsProcess.swift \
    DeepSleep/Core/DevToolsSupervisor.swift \
    DeepSleep/Core/DevToolsLaunchPlans.swift \
    scripts/test-devtools-sites.swift

# 数据库管理（Adminer）：规格、安装状态、启动计划、登录页参数。
build_and_run "devtools-adminer" /tmp/t_devtools_adminer \
    DeepSleep/Core/ExternalCommand.swift \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsRoutes.swift \
    DeepSleep/Core/DevToolsDownloader.swift \
    DeepSleep/Core/SDMDownloadService.swift \
    DeepSleep/Core/DevToolsPaths.swift \
    DeepSleep/Core/DevToolsConfig.swift \
    DeepSleep/Core/DevToolsArchive.swift \
    DeepSleep/Core/DevToolsProcess.swift \
    DeepSleep/Core/DevToolsSupervisor.swift \
    DeepSleep/Core/DevToolsSpecs.swift \
    DeepSleep/Core/DevToolsLaunchPlans.swift \
    DeepSleep/Core/DevToolsAdminer.swift \
    DeepSleep/Core/DevDatabaseAccounts.swift \
    DeepSleep/Core/KeychainVault.swift \
    scripts/test-devtools-adminer.swift

# 站点目录文件浏览：列目录、读写文本、新建、重命名、导入、删除与越界拦截（临时目录）。
build_and_run "devtools-files" /tmp/t_devtools_files \
    DeepSleep/Core/DevSiteFileBrowser.swift \
    scripts/test-devtools-files.swift

# 版本目录刷新：上游 JSON / GitHub Releases / 列表页解析、模板替换、失败隔离（假 HTTP）。
build_and_run "devtools-catalog-refresh" /tmp/t_devtools_catalog_refresh \
    DeepSleep/Core/DevToolsModels.swift \
    DeepSleep/Core/DevPortTermination.swift \
    DeepSleep/Core/DevToolsPaths.swift \
    DeepSleep/Core/DevToolsCatalog.swift \
    DeepSleep/Core/DevToolsCatalogUpdater.swift \
    scripts/test-devtools-catalog-refresh.swift

# 开发者工具诊断：问题分类、修复清单与执行顺序（纯逻辑，不碰真实文件/进程）。
build_and_run "devtools-diagnostics" /tmp/t_devtools_diagnostics \
    DeepSleep/Core/DevToolsDiagnostics.swift \
    scripts/test-devtools-diagnostics.swift

# 端口占用进程树：worker 反查同族 master、孤儿分组与受保护进程排除（纯逻辑）。
build_and_run "devtools-process-tree" /tmp/t_devtools_process_tree \
    DeepSleep/Core/DevProcessTree.swift \
    scripts/test-devtools-process-tree.swift

# MCP 工具清单与 ControlRouter 注册的方法一一对应（从 handler 源码抓 register 名字比对）。
build_and_run "control-catalog" /tmp/t_control_catalog \
    Shared/ControlProtocol.swift \
    DeepSleepMCP/ControlCatalog.swift \
    scripts/test-control-catalog.swift

# 命令行客户端：全局选项、常用命令映射、方法直通、输出格式与 socket 往返。
build_and_run "cli" /tmp/t_cli \
    Shared/ControlProtocol.swift \
    Shared/UnixSocket.swift \
    DeepSleepMCP/ControlCatalog.swift \
    DeepSleepCLI/CLICore.swift \
    DeepSleepCLI/CLIClient.swift \
    scripts/test-cli.swift

# 更新页赞助二维码：地址常量、图像生成、整数倍放大与扫码还原。
build_and_run "donation-qr" /tmp/t_donation_qr \
    DeepSleep/Views/DonationQRCode.swift \
    scripts/test-donation-qr.swift

# 本地控制服务的 socket 往返：权限、分帧、失败响应、连续连接、stop 清理。
build_and_run "control-server" /tmp/t_control_server \
    Shared/ControlProtocol.swift \
    Shared/UnixSocket.swift \
    DeepSleep/Core/ControlServer.swift \
    scripts/test-control-server.swift

# MCP 接入器：12 个 agent 的 JSON / JSON5 / YAML / TOML 配置写入与移除（临时目录）。
build_and_run "mcp-agent-installer" /tmp/t_mcp_agent_installer \
    Shared/ControlProtocol.swift \
    DeepSleep/Core/MCPAgentInstaller.swift \
    scripts/test-mcp-agent-installer.swift

echo
echo "=== 结果 ==="
echo "  断言通过: $PASS"
echo "  脚本失败: $FAIL"
if [ $FAIL -gt 0 ]; then
    printf '  失败脚本: %s\n' "${FAILED_LIST[*]}"
    exit 1
fi
echo "  全部通过"
