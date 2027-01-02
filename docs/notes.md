# 开发记录

> 本文件只留当前状态、实测证据与设计决策；v1.2.0 ~ v1.12.0 与 2026-11-16 ~ 2026-12-20
> 的逐版实施记录都在 [notes-history.md](notes-history.md)，要查当时的取舍去那儿翻。

## 当前状态（2027-01-01）

- 版本：2.0.1（build 34）。2027-01-01 基于 main 的更新检查、开发者工具诊断与助手修复发布 2.0.1 预发布（tag v2.0.1）；2.0.0 正式版于 2026-12-31 发布；nightly 渠道启用专用版本号 `vNYYYYMMDD_X`（UTC 日期 + 当天序号），由 GitHub Actions 在 main 分支 push 构建时自动分配。
- 工具链：软件包（数据库 / PHP / Web 服务器 / Mailpit）、网站与数据库管理、证书中心、DDNS、备份中心、Mini Uptime（监控循环 + 本机 WebUI + 桌面通知，故障与恢复写入运行日志）。
- 运行日志：应用日志落盘到 `~/Library/Application Support/DeepSleep/logs/app.log`，重启读回、按条数与天数裁剪；开发者工具、DDNS、Mini Uptime、证书中心、备份中心的成败都写进同一条日志。
- 启动恢复：DDNS 循环、证书续期循环、Mini Uptime 监控与本机 WebUI 在应用启动时恢复，不依赖打开页面；Mini Uptime 的故障通知与 WebUI 实时状态源也在启动时接好。
- UI 规范：换新期规则与设计令牌见 `docs/ui-spec-2026-refresh.md`；新增用户可见文案必须同时补 `Resources/en.lproj` 与 `Resources/zh-Hans.lproj`，并跑 `python3 scripts/check-l10n.py`。
- 维护分组新增「诊断与修复」（`DiagnosticsHubView`）：合并原工具箱「设备诊断」与开发者工具「诊断与修复」两个页签，前者全面体检硬件/系统/配置，后者检查目录权限、软件包、服务配置（含配置漂移）、端口占用、残留服务进程、root 遗留文件、站点证书与 hosts/DNS 并可逐项确认修复；设备诊断已从工具箱移除，开发者工具不再有诊断页签。
- 开发者工具删除「端口与进程」页面（`DevPortsView` 与 `.devPorts` 路由），查端口与进程使用工具箱的 lsof 或服务页。
- 更新页改为三档更新渠道（正式版 / 预发布 / 每日构建 nightly），旧「只装正式版」开关迁移为渠道设置；nightly 取 main 分支最近一次成功的 push 构建 artifact（`DeepSleep-nightly`），经 nightly.link 下载。2026-12-31 起 nightly 版本号改为 `NYYYYMMDD_X`（界面显示 `vNYYYYMMDD_X`），由 Actions 按 UTC 日期与当天序号分配，应用按版本号比较是否需要更新；下载按运行 id 取对应那一次构建。
- 软件包页改为 ServBay 风格左右分栏（分类 + 状态点 + 详情/可用版本）；目录现有 32 种软件包、272 个版本；每一种、每一个版本都提供源码编译选项，预编译包在多数版本上可用。
- 新增「部署」页：WordPress / Typecho 一键部署（自动建库、写配置、建站点），Hexo 项目接入（识别、生成、本地预览、Git 推送）。
- 「代码签名」改为多分区「签名管理」：代码签名、签名身份（含 .p12 导入）、文档签名（.p7s/.p7m）、邮件签名（S/MIME）、验签。
- 工具箱新增 TrustMe：把 DeepSleep 的签名证书与本地 CA 加入用户 / 系统信任，扫描 DeepSleep 钥匙串条目的 ACL 并一键串行请求授权。
- 工具箱新增照片管理：监听指定文件夹（含子文件夹），新放入的图片 / 视频静默导入系统「照片」默认图库，导入成功后默认把源文件移到废纸篓（可关闭）；界面包含数据丢失警告与免责声明；开始监听前已有的文件不导入。

## 环境

| 项目 | 值 |
| --- | --- |
| 测试机 | MacBook Pro (Mac14,7, Apple M2, 8 GB) |
| 系统 | macOS 27.2 (BuildVersion 26B5091g) |
| Xcode | 27.0 (27A266a)，macOS 27.0 SDK |
| 部署目标 | macOS 26.0 |
| 签名 | ad-hoc（`CODE_SIGN_IDENTITY = "-"`） |
| 工程生成 | XcodeGen |

## 已实测的项目与证据

### 1. 构建

- `xcodebuild -configuration Debug`：BUILD SUCCEEDED
- `xcodebuild -configuration Release`：BUILD SUCCEEDED
- 产物内容：

  ```
  Deep Sleep.app/Contents/MacOS/Deep Sleep
  Deep Sleep.app/Contents/Library/PrivilegedHelperTools/deepsleep-helper
  Deep Sleep.app/Contents/Resources/{AppIcon.icns,Assets.car,install-helper.sh,uninstall-helper.sh}
  ```

- `CFBundleIdentifier = com.skyc8266.deepsleep`、`LSMinimumSystemVersion = 26.0`

### 2. 应用真实创建系统级 assertion

启动 `--hold idle-system,display` 后 `pmset -g assertions`：

```
pid 55562(Deep Sleep): [0x000145180001896d] 00:00:01 PreventUserIdleSystemSleep
     named: "Deep Sleep - prevent idle system sleep"
pid 55562(Deep Sleep): [0x000145180005896e] 00:00:01 PreventUserIdleDisplaySleep
     named: "Deep Sleep - prevent display sleep"
```

系统级计数 `PreventUserIdleDisplaySleep = 1`、`PreventUserIdleSystemSleep = 1`。

### 3. 退出清理路径

通过 AppleEvent `quit` 正常退出后，应用日志输出
`Deep Sleep 退出，已释放全部 assertion`，且 `pmset -g assertions` 中
Deep Sleep 的 assertion 全部消失。说明 `applicationShouldTerminate` → `shutdown()` 生效。

### 4. 生物识别可用性

`deviceOwnerAuthentication` = true，`biometryType` = 1 (touchID)。
应用内的 `BiometricAuth.authenticate` 会走 Touch ID，失败时回退登录密码。

### 5. 安装 / 卸载脚本

- `sh -n` 语法检查通过
- 缺少必需环境变量时以非 0 退出，并指出缺少哪个变量
- 源文件不存在时以退出码 2 退出
- 沙盒 dry-run（仅用替身替换 `chown` 与 launchd 调用，其余逻辑原样）：
  - socket 就绪时输出 `helper-ready` 并以 0 退出
  - socket 不出现时输出 `helper-socket-missing` 并以 1 退出
  - 生成的 LaunchDaemon plist 通过 `plutil -lint`
  - `Label` / `ProgramArguments[0]` / `KeepAlive` 字段取值正确
  - 拷贝出的助手二进制 sha256 与源文件一致

### 6. 助手守卫

直接以非 root 运行 `deepsleep-helper`：输出「必须以 root 身份运行」并以 1 退出。

### 7. 未启用完全控制时的行为

`--hold system` 在未安装助手时被正确拒绝，`--status` 返回 `hold=none count=0 fullControl=off`。

## 未实测的项目与原因

### 助手的真实安装与提权操作

**原因**：安装需要一次管理员授权。当前执行环境无法交互式输入管理员密码，
`sudo` 也不可用。

**影响范围**：以下路径尚未在真机上跑通，仅有静态与沙盒级验证：

- `osascript ... with administrator privileges` 的实际弹窗与授权结果
- `launchctl bootstrap system` 在真实 `/Library/LaunchDaemons` 下的加载
- 助手进程的 socket 服务、`getpeereid` 校验、`PreventSystemSleep` 断言创建
- `pmset -a disablesleep 1` 的实际写入与回退
- `pmset schedule wake` 的实际排定

**验证方式**：在应用内点击「完全控制 → 启用完全控制」，输入一次管理员密码
（或按指纹），然后：

```sh
pmset -g assertions | grep "Deep Sleep"     # 应出现 PreventSystemSleep
pmset -g | grep SleepDisabled               # 开启完全禁止睡眠后应为 1
sudo launchctl print system/com.skyc8266.deepsleep.helper
tail -f /var/log/com.skyc8266.deepsleep.helper.log
```

### Touch ID 弹窗的实际交互

**原因**：需要人工按指纹，无法脚本化。

**已验证的替代证据**：`LAContext.canEvaluatePolicy(.deviceOwnerAuthentication)`
在本机返回 true 且 `biometryType == .touchID`，即授权弹窗具备弹出条件。

### 界面外观

**原因**：`screencapture` 需要「屏幕录制」权限，`System Events` 需要
「辅助功能」权限，两者在当前环境均未授予，因此无法自动截图或驱动 UI。

**已验证的替代证据**：`CGWindowListCopyWindowInfo` 确认主窗口已创建，
尺寸 1000×700（与 `defaultSize` 一致），layer 0（普通窗口）。

## 设计决策记录

### 为什么需要「期望态 + 对账」而不是「设置了就不管」

实际威胁模型里有一个容易被忽略的场景：**外部程序（或系统本身）会改掉我们依赖的状态**。
原本的实现每 10 秒读一次 `pmset -g`，但那只是「更新界面显示」——
如果别的程序把 `disablesleep` 改回 0，Deep Sleep 只会把开关显示成关闭，不会纠回去。

用户的语义是明确的：「我打开了阻止睡眠，就是不希望它睡」。所以必须主动纠偏。

现在的三层防护：

| 层 | 机制 | 覆盖的场景 |
| --- | --- | --- |
| 1 | 3 秒周期对账 | 空闲睡眠（idle timer 以分钟计，3 秒足够抢在到点前恢复） |
| 2 | `PreventSystemSleep` 断言加固 | 合盖 / 菜单睡眠等**主动**请求（`disablesleep` 只在 powerd 评估空闲睡眠时起作用） |
| 3 | 睡前拦截（`IORegisterForSystemPower` + `IOAllowPowerChange`） | 已经在睡眠等待路径上的最后机会 |

第 3 层的安全边界写在 `PowerWatcher.swift` 里：**用户没有要求阻止睡眠时必须立刻放行**，
且始终有 5 秒兜底超时，绝不允许出现「永远不放行」把系统吊死的状态。

对账与 `reconcile()` 的分工：

- `reconcile()` —— 让实际持有对齐用户意图（内部一致性）
- `auditExternalState()` —— 让系统状态对齐我们的期望（对抗外部干扰）

### 断言不会被外部进程取消（实测）

`Assertion` 归创建它的进程所有，内核拒绝跨进程释放：

```
本进程 pid=57829 尝试释放 assertion id=35300（由另一个进程创建）
IOPMAssertionRelease 返回: kIOReturnNotPermitted（被拒绝）
```

释放尝试后系统侧断言完好。系统确认把它算作阻止睡眠的贡献者：

```
sleep        1 (sleep prevented by UURemote, powerd, Deep Sleep)
displaysleep 0 (display sleep prevented by Deep Sleep)
```

因此第 1、2 档保持状态不存在「被别人取消」的路径，唯一失效途径是本进程死亡。
真正需要对抗外部改动的是 `pmset` 那一类持久设置。

### 系统有权无视断言（Apple 官方文档）

`kIOPMAssertionTypePreventSystemSleep` 的 Discussion 原文：

> Assertions are just suggestions to the OS, and the OS can only honor them to
> the best of its ability. In the case of low power or a thermal emergency,
> the system may sleep anyway despite the assertion.

低电量与过热保护时断言会被忽略，这是任何软件都无法绕过的边界。

### IOKit 电源消息常量必须手动复现

`kIOMessageSystemWillSleep` 等在 `IOMessage.h` 里由 C 宏 `iokit_common_msg()` 定义，
Swift 无法导入宏。`PowerWatcher.swift` 里按同样的位运算规则复现，
message 参数取自 SDK 头文件，并已用 C 程序编译比对确认：

```
kIOMessageCanSystemSleep      = 0xE0000270
kIOMessageSystemWillSleep     = 0xE0000280
kIOMessageSystemHasPoweredOn  = 0xE0000300
```

### 对账频率的可验证性

「对账在跑」不能只靠读代码相信。`--status` 会输出 `audits=<n>` 计数：

```
$ "Deep Sleep" --hold idle-system --wait 10 --status
hold=idle-system count=1 fullControl=off ... powerWatcher=on audits=3 lastRestore=none
```

10 秒得到 `audits=3`，与 3 秒周期一致。

### 为什么不用 SMJobBless

SMJobBless 要求在 Apple Developer Program 中注册并与 Apple 建立信任关系的
代码签名证书，本地开发 / ad-hoc 签名场景无法使用。改用
「一次性授权写入 + launchd 常驻 + socket 通信」的自管方案，
好处是安装与卸载都完全可控、可回退，不依赖开发者账号。

### 为什么 assertion 名必须用 ASCII

首版使用了 `"Deep Sleep: 保持屏幕常亮"` 这样的中文名，
实测在 `pmset -g assertions` 中显示为空字符串：

```
pid 55022(Deep Sleep): [0x...] 00:00:03 PreventUserIdleSystemSleep named: ""
```

这会让排查「谁在阻止睡眠」时无法辨认来源。改为
`Deep Sleep - prevent idle system sleep` 后可正常显示。

### 为什么把安装脚本抽成独立文件

`install-helper.sh` / `uninstall-helper.sh` 会以 root 身份运行并改动 `/Library`，
是全项目风险最高的动作。抽成独立 `.sh` 文件后可以：

- 用 `sh -n` 做语法检查
- 用替身替换 `chown` / `launchctl` 后做 sandbox dry-run
- 直接审阅 diff，而不是读 Swift 字符串插值

### 命令行接口的已知限制

`--hold` / `--release` 只作用于启动它的实例。macOS 单实例机制下，
对已运行实例再次传参不会生效。若要做脚本化的持续控制，
应使用自动化规则，或在未运行实例时启动。

### 为什么菜单栏不用 MenuBarExtra

SwiftUI 的 `MenuBarExtra` 只提供「点击 → 弹出自己的面板」这一种交互，
**拿不到点击事件本身**，因此无法区分左右键。需求是左键打开主界面、右键做设置，
只能改用 AppKit 的 `NSStatusItem`：

```swift
button.sendAction(on: [.leftMouseUp, .rightMouseUp])
```

默认只有左键抬起会发出动作，右键会被直接丢掉 —— 不显式声明两种事件就收不到右键。

菜单弹出用 `menu.popUp(positioning:at:in:)` 而不是

```swift
statusItem.menu = menu          // 反例
statusItem.button?.performClick(nil)
statusItem.menu = nil
```

后者会把菜单挂到状态项上，收起时必须记得摘掉，否则下一次左键也会弹菜单。
`popUp` 没有这个状态要维护。

### 直接运行可执行文件时 SwiftUI 不会创建窗口

自检一开始报告「3 秒内没等到主窗口」，打印 `NSApp.windows` 却是 7 个窗口，
且全部 `titled=false` —— 主窗口根本没被创建。

原因不是代码有问题，而是**启动方式**：

```sh
# 不会创建主窗口：进程直接由终端拉起，没有经过 LaunchServices
"Deep Sleep.app/Contents/MacOS/Deep Sleep" --window-self-test

# 正常创建，1000x700
open -a "Deep Sleep.app"
```

直接执行 bundle 内的可执行文件时 SwiftUI 不会自动开窗。用户实际都是走
Finder / Spotlight / `open` 启动，所以这不影响使用；但**自动化测试必须用 `open` 启动**，
否则测的根本不是用户会走的路径。

用 `open` 又会丢掉 stdout，所以自检读取输出走这两个选项：

```sh
open -a "Deep Sleep.app" --stdout out.log --stderr err.log --args --window-self-test
```

### 为什么把点击判定和菜单构建拆出来

这两件事原本都埋在 `@objc` 的点击回调里，自动化测试碰不到：

- `isSecondaryClick(eventType:modifiers:)` 抽成静态纯函数，自检可以直接传入
  `.leftMouseUp` / `.rightMouseUp` / `[.control]` 验证判定，不必合成系统事件。
- `makeMenu()` 从 `presentMenu()` 抽出来，自检可以只构建不弹出。菜单弹出是**模态的**，
  自动化测试一旦触发就会卡死在那里，所以只能验证内容而不能验证弹出。

`NSStatusBar` 也没有查询接口，为了确认菜单栏图标真的建起来了，
控制器留了一个弱引用 `MenuBarController.current` 供自检核对 ——
否则只能「读代码觉得应该建了」。

### 为什么 Dock 图标的判断条件要处理三个例外

隐藏 Dock 图标的触发条件是「所有窗口都关了」，判据用 `NSApp.windows`，
但要处理三个例外：

- **popover 与菜单都是 `NSPanel`**，它们开合不代表用户关掉了应用界面，
  必须先排除，否则右键菜单一收起就可能误判。
- **最小化的窗口算「有窗口」**。若把它算作没有窗口而隐藏 Dock 图标，
  用户就失去把那个窗口找回来的唯一入口（Dock 上的缩略图）。
- 窗口关闭通知发出时，该窗口**还在 `NSApp.windows` 里**且 `isVisible` 仍为 true，
  立即判断会把最后一个窗口误算成可见窗口，Dock 图标永远不隐藏。
  所以要等一轮事件处理之后再判断。

### 为什么状态栏图标固定不随状态变化

菜单栏图标保持固定的月亮（`moon.zzz.fill`）。状态变化改用 menu 首行的文字摘要
（「正在保持清醒 · 2 项」/「允许正常睡眠」/「已完全禁止睡眠（含合盖）」）表达。
图标频繁变形在菜单栏里反而更难一眼认出是哪个应用。

### `pmset -g` 的分隔符不统一

解析这份输出最容易踩的坑：分隔符是混用的。

```
System-wide power settings:
 SleepDisabled\t\t1        ← TAB 分隔
Currently in use:
 standby              0    ← 空格对齐
```

只按空格 `split(separator: " ")` 切的话，`SleepDisabled\t\t1` 切不出两段，
会被 `guard parts.count == 2` 整行跳过 —— 而这个键正是「完全禁止睡眠」
是否生效的唯一判据。

后果不是报错，而是**静默的错误判断**：每轮对账都读不到值 → 判定「被外部改回」→
重写一遍（其实本来就是 1）→ 下一轮重复。系统状态全程是对的，
只有日志在每 3 秒刷一条，看起来像有程序在跟我们抢控制权。

修法是先把 TAB 归一成空格再切：

```swift
let normalized = line.replacingOccurrences(of: "\t", with: " ")
let parts = normalized.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
```

### 同一段解析为什么必须共享

上面那个 bug 在 app 与特权助手里**各存在一份**：两处独立实现了几乎相同的解析。
于是要修两次，而且极容易只修一处 —— 实际就是这样：应用侧修好后界面立刻正常了，
但助手返回的读数仍然是错的，`--status` 里的 `sleepDisabled` 依旧是 0。

现在统一到 `Shared/PMSetOutput.swift`，两个 target 都引它。
另加 `scripts/test-pmset-parse.swift`：直接编译真实源码做断言，
并且拿真实 `pmset -g` 输出再验一遍。只测手写样本不够 ——
这次的问题恰恰是「样本里没有 TAB」才没被测试发现。

配套防御：助手返回的字典里**缺少** `SleepDisabled` 时不当作「值为 0」，
而是回退本地读取。缺键和值为 0 是两件不同的事，混为一谈会让
「完全禁止睡眠」看起来根本没生效。

### 日志为什么要按两个维度清理

条数与天数缺一不可，因为失效方式不同：

- 只限条数：一台安静运行的机器会把几个月前的日志一直留在内存里。
- 只限天数：一个话痨循环能在几小时内把内存撑爆。

后者不是假设 —— 对账循环每 3 秒跑一次，上面那个解析 bug 就是每 3 秒一条日志。
所以裁剪必须挂在日志产生的路径上（`appendLog` → `trimLog`），而不是靠定时任务。

助手日志是另一套（它要落盘），真正的保证是**磁盘占用上限**：
按天归档 + 单日截尾 + 删除超期归档。原来是超过 1 MB 直接删掉整个文件 ——
那等于在最需要看日志的时候把它清空，现在改为保留尾部并在换行处切割。

### 日志为什么每条都重复两次

排查上面那个 bug 时，助手日志里每条记录都出现两次，很容易误判成
「每个命令被执行了两遍」。实际原因是两条通路写了同一个文件：

- `install-helper.sh` 生成的 LaunchDaemon plist 把 `StandardOutPath` 和
  `StandardErrorPath` 都指向 `LOG_PATH`；
- 代码里的 `logLine` 又显式往 `LOG_PATH` 写了一次。

于是同一行写了两遍。**统计调用次数时要把这个系数算进去** ——
改动前看到的 1406 条 `setSleepDisabled`，实际是 703 次调用，
与「19:15 到 19:50 共 35 分钟 ÷ 3 秒」对得上，这正是读取 bug 的频率指纹。

现在 `logLine` 只写文件，写失败时才退回 stderr。

### 外部改动检测的能力边界

「谁改了 pmset」这件事，能做到什么、做不到什么必须分清：

- **能确定**：改了什么键、从什么值变成什么值、什么时候、**是不是自己改的**。
  「是不是自己」是确定的 —— 我们跟踪自己的每一次写入。
- **不能确定**：是哪个进程写进去的。macOS 没有公开 API 提供这个信息，
  `pmset -g log` 里也只有睡眠/唤醒事件、没有设置变更记录（已实测）。

所以界面上只呈现事实，不列「嫌疑进程」凑数。要真正定位写入者需要
EndpointSecurity 框架，那要求额外的系统授权，不适合这个工具的定位。

### 为什么外部活动扫描是 6 秒

枚举断言（`IOPMCopyAssertionsByProcess`）是纯内核调用，很便宜；
但读一次 `pmset -g` 要 spawn 一个进程。所以扫描挂在 3 秒的对账循环上，
但每两轮才跑一次 —— 断言变化本来也不需要 3 秒级的发现速度。

## 跨重启恢复运行状态

用户的诉求：关掉应用、重启电脑之后，上次设好的东西不该没了。
需要覆盖风扇控制、「保持清醒」、服务器模式、逐应用音量。

### 为什么单独抽一层纯逻辑

恢复判据（这一项能不能恢复、不能的话是什么原因）和存档编解码都放在
`DeepSleep/Core/RunState.swift`，只依赖 Foundation。原因是这些东西在真机上
「失败」的样子非常温和：设置没回来、定时提前释放了、音量没套上 —— 都不会
报错，只是让人觉得应用不可靠。而它们全都是可以离线判定的，没理由留到
真机上碰运气。`scripts/test-state-restore.swift` 直接编译这个文件跑断言，
外加把实现改坏的变异脚本确认断言真的在测（该脚本 2026-11-26 随变异测试一起移出）。

### 存「用户看到的状态」，不存退出那一刻的收尾

退出流程本来就会主动释放断言、把 `disablesleep` 改回 0 —— 那是收尾，
不是用户改主意。如果照抄那一刻的系统状态，下次启动就恢复成「什么都没开」。

所以写存档的入口只有用户操作。为此给几种不同来源的变更分开记
（`StateChangeSource`）：

| 来源 | 写存档 | 弹提权确认 |
| --- | --- | --- |
| `.user` 用户点的 | 写 | 弹 |
| `.restore` 启动恢复 | 不写（存档本来就是它） | 不弹（用户此刻往往不在屏幕前） |
| `.shutdown` 退出收尾 | 不写 | 不弹 |
| `.derived` 别处顺带改的 | 只写「关」不写「开」 | 弹 |

`.derived` 是服务器模式用的：开启服务器模式会顺手把 `disablesleep` 打开，
但存档里那一项只该跟着用户在「完全控制」页按的开关走，不能被这个副作用
写成「用户开了完全禁止睡眠」。

一个例外值得单独说明：**关掉服务器模式时会把 `disablesleep` 改回 0**，
界面上那个开关跟着变暗。这时存档要跟着写 `false`，否则用户看到的是
「关着」、重启后却被恢复成「完全禁止系统睡眠」，白耗电还找不到原因。
反向（开启时顺带打开）不记 —— 只关不记、开不记，两边都跟着界面走。

### 恢复要等环境就绪

`RunStateRestorer` 不在 `init` 里恢复，而是在 `applicationDidFinishLaunching`
的启动任务里、菜单栏与监控都接好之后。恢复要动三样还没就位的东西：

- 特权助手的 socket（冷启动时 launchd 还没把助手拉起来）
- 风扇引擎的「清上次残留」（它一启动就把控制权交回系统，恢复必须排在后面，
  否则刚恢复就被自己清掉）
- CoreAudio 的输出设备枚举

在那些时刻硬恢复，结果是一串必然失败的调用，用户看到的是「设置没恢复」。
现在的做法是先等助手最多 5 秒，等不到就跳过需要助手的项并说明原因。

助手那一项曾经还有一种更隐蔽的失效：socket 文件在、进程也在，可普通用户
就是连不上 —— 助手在启动时把 socket 属主定死给了「当时的」控制台用户，
而开机那一刻控制台用户还是 `loginwindow`。这类问题看 `ls` 和 `pgrep` 都
查不出来，见 gotchas 第 26 条。

### 跳过要说出来

只恢复了一部分时顶部弹一条横幅，写清哪几项没回来、为什么
（`RestoreSkipReason.explanation`）。全部成功则只写日志 —— 每次开机都弹一条
「已恢复」是噪音。

### 定时保持：按绝对时刻续，不重数

存档存的是到期时间点，不是「还剩几分钟」。关了 20 分钟再打开，剩下的是原来
那一轮剩下的时间。已经过期的定时保持会让那一批断言一起跳过：它们本该在到点
时就被释放，应用当时不在，现在补上，而不是恢复成「永不释放」。

### 服务器模式：语义从「开启即关屏」改成「空闲到点才关屏」

原来开启后固定几秒就熄屏（`initialSleepDelaySeconds`）。问题是空闲值本身
是「距最后一次操作多久」，它不关心服务器模式什么时候打开 —— 远程开启
（URL / Siri / 命令行）时机器可能已经空闲了几小时，开启的瞬间就满足阈值，
于是「刚开启」变成「立刻熄屏」。

现在的口径是有效空闲 = min(原始空闲, 开启后经过的时间)，即「以最后一次操作为准，
但不早于开启那一刻」（`DeepSleep/Core/ServerModeIdleWindow.swift`）。
`initialSleepDelaySeconds` 这个参数因此没有存在意义了，直接去掉：
第一次关屏也走同一个阈值。

副作用是 UI 上少了一个「首次关屏延迟」的步进器，多了一句说明。
想做「开启后马上熄屏」的人把空闲时长调到 1 分钟即可。

### 逐应用音量

音量本来就在 `AudioControlManager` 自己的 suite 里按 `volume:<uniqueKey>` 存，
`performRefresh` 每轮都会把存档值套到发现的应用上 —— 这一层不需要新存档。
补的只是「把话说清楚」：恢复时统计一下哪些应用已经套上、哪些当前没在出声
（音量留着等它下次出声）。目标应用没在运行不算错误。

### 顺带推翻了一条旧结论：`HIDIdleTime` 在持有 noidle 断言时仍然累加

服务器模式的倒计时默认走 `kernelIdle`（读 `HIDIdleTime`）。`docs/gotchas.md`
第 17 节当年记的是「持有 `PreventUserIdleSystemSleep` 时 powerd 会停止累加」，
所以那段一直把 `kernelIdle` 当作「存疑但可用」。

本次在 macOS 27.3 上重测（当时 Deep Sleep 主进程持 `PreventUserIdleSystemSleep`、
助手持 `PreventSystemSleep`，也就是服务器模式的核心场景）：

```
t=  0.0 HIDIdleTime=    6.62
t=  8.3 HIDIdleTime=   14.89
t= 16.5 HIDIdleTime=   23.16
t= 28.9 HIDIdleTime=   35.51
单调递增=1
```

30 秒内稳定累加（每 2 秒约 +2.07 秒，采样线程自身的调度误差）。也就是说
这条路径在本机当前系统上是可信的，倒计时不会因为自己持有断言而停摆。

留着这个记录的意义：「重新开启服务器模式后，第一次关屏要等满阈值」这个
改动的正确性完全压在这个结论上。哪天系统行为再变，这条就是第一个要复查的。

### 两处没改但已经过时的注释

- `Shared/ServerModeIdlePolicy.swift` 里 `Phase.starting` 的注释还写着
  「正在 initialSleepDelaySeconds 内关屏 + 锁屏」。现在 `starting` 只表示
  「准备动作进行中」，那个参数已经不存在。这个文件与助手共享，本轮按约定
  没有动它，等下次一起改。
- `scripts/test-servermode-fsm.swift` 里「首次关屏由一次性定时器负责」这句
  同理。断言本身仍然成立（它测的是共享 policy），只是说法旧了。

### 没验证的部分

- 风扇控制恢复后的实际转速（要真机看 SMC 读数，本机没开风扇控制）
- 助手刚更新完立刻重启应用时，5 秒等待够不够
- TCC 授权被撤销后，服务器模式恢复的跳过提示是否准确
- 真实重启（不是重启应用）后的恢复 —— 本机只验证了退出重开

## 2026-12-21 · 日志与可靠性修复

不升版本、不发布；一批围绕「用户能看见真实状态、日志不说谎」的修复。

### 改动

- **运行日志落盘**：新增 `Core/AppLogStore.swift`（JSON Lines、坏行容错、原子重写、0600），`SleepController.enableLogPersistence()` 启动时读回并按条数与天数裁剪；`LogView` 显示文件位置并可「在访达中显示」。日志文件的裁剪策略与内存保留一致，避免几千条历史无限增长。
- **子系统日志接线**：`DevToolsService`（启停、意外退出、安装/卸载、Adminer、证书续期重载站点）、`DDNSService`（同步失败/恢复/记录变更/保存失败）、`MiniUptimeService`（故障/恢复/写盘失败）、`CertificateService`（续期/失败）、`BackupService`（备份/恢复成败）通过 `onLog` 闭包写入应用运行日志，`AppDelegate` 统一接线；闭包默认 nil，独立测试不受影响。
- **Mini Uptime 启动接线**：新增 `Core/MiniUptimeRuntime.swift`，故障通知与 WebUI 实时状态源在 `AppDelegate` 启动时接好（以前只挂在视图 `.task`，不打开页面就没有通知/系统状态）；`MiniUptimeWebServer.restoreAfterLaunch()` 按 `miniuptime.web.wasRunning` 恢复上次开着的 WebUI；`startGeneration` 修掉「启动中点停止又在绑定完成后起来」的竞态；`preferredPort`/`ipv6Enabled`/测试改用注入的 `UserDefaults`，测试用独立 suite。
- **证书续期联动**：`CertificateService.onCertificateRenewed` 在叶子证书续期后回调，`DevToolsService.refreshRunningWebServers(usingCertificate:)` 重启使用该证书的运行中 Web 服务器，避免续期后站点继续拿旧证书。
- **开发者工具日志体验**：HTTPS 站点缺证书/读证书失败不再静默 `continue`，改为明确报错；源码编译与 pip 失败的 `buildFailed` 文本带上构建日志路径；软件包列表失败处可打开「查看构建日志」弹窗，弹窗支持自动刷新开关并跟随到末尾；日志截断跳过半个 UTF-8 字符；服务操作期间显示进度并禁用启停重启按钮。
- **备份结果可见**：`createBackup`/`restoreBackup` 的 `defer` 不再清掉成功状态文字。
- **总览不谎报**：Mini Uptime 卡片在没有启用监控或全部 pending 时显示「没有启用的监控 / N 项等待首次探测」与 idle 色调，不再显示「全部正常」。
- **多语言漏翻**：一批三元/兜底字符串（`Text(cond ? "…" : var)` 等会被推断成 `String`）改为 `L10n.t`，覆盖告警规则、自动化、进程调度、诊断、更新、快捷退出、工具箱、音频控制、外部改动、隔离属性、确认弹窗。
- **文档**：`docs/notes.md` 从 2011 行精简到当前状态 + 环境 + 实测证据 + 设计决策，2026-11-16 起的逐日实施记录移入 `docs/notes-history.md`。

### 测试

- `scripts/test-app-log-store.swift` 新增 15 项断言（追加/读回/裁剪/坏行/重写/清空/权限），并入 `scripts/run-all-tests.sh`。
- `scripts/test-mini-uptime-web.swift` 增加 wasRunning 持久化、`restoreAfterLaunch`、启动中停止竞态与独立 UserDefaults suite。
- 验证：`xcodebuild -configuration Debug` 通过、`check-l10n.py` 0 缺译/0 多余、全量回归通过（见提交时的实际输出）。

### 自动诊断与修复（开发者工具 → 诊断与修复）

- 纯规则在 `Core/DevToolsDiagnostics.swift`，采集与执行在 `Core/DevToolsDiagnostics+Service.swift`，进程树在 `Core/DevProcessTree.swift` 与 `DevProcessTree+Live.swift`。诊断只读：不写配置、不改权限、不启停服务；修复只在用户确认清单后执行，且确认弹窗可逐项勾选。
- 检查项：核心目录与服务目录权限（0755）、服务根目录缺失（如静态站点根目录）、PostgreSQL 数据目录权限过宽（组或其他用户有权限就报）、已安装主程序缺少执行权限或找不到、命令软链接缺失/失效、`~/.zshrc` 托管区块缺失或过期、服务配置能否生成、配置文件与当前设置不一致或被手动改过（配置漂移）、上次崩溃原因（从日志归类：端口占用 / 权限 / 证书 / 配置语法 / 未知）、服务端口占用（未运行的服务也检查其配置端口）、运行中但端口没在监听（TCP 探测）、残留的开发者服务进程（不在当前服务状态里、可执行文件位于 DevTools 软件包目录，按进程树分组）、属于 root 或当前用户不可写的服务遗留文件（pid / 日志 / 配置）、HTTPS 站点证书可用性、`/etc/hosts` 缺失站点域名、域名未解析到回环地址、特权助手缺失。
- 修复动作（`DevRepairKind`）按固定顺序排列：目录修复 → PostgreSQL 权限 → 可执行权限 → 清理阻塞启动的遗留文件 → 命令行软链接 → zsh 托管区块 → 站点证书（自动模式缺证书会补签）→ 重建服务配置（含漂移）→ 结束占用端口进程 → 结束残留服务进程 → 启动受影响服务 → 重启异常服务 → 同步 hosts。
- 确认弹窗每项带复选框，默认全选，可「全选 / 全不选」或逐项取消；确认按钮显示已选数量，0 项时禁用；执行层只收到勾选的 `[DevRepairAction]` 子集，未勾选动作不会执行。
- 端口占用进程：lsof 只列出持有监听套接字的 worker，普通权限的 `proc_pidinfo` 又读不到 root 的 master。`DevProcessTree.liveNodes()` 根据 worker 的 parentPID 补一个 master 占位节点（名字与路径沿用 worker），`killTargets` 再反查出整组同族进程、子进程排在父进程前；结束流程先用 SIGTERM，5 秒后交给特权助手 SIGKILL。强杀后重新查端口，若 master 在退出前又拉起新 worker 就继续第二轮，直到端口空出来或连续没有进展。
- 残留进程修复同样按快照结束整棵树，并在每一轮后重新抓进程表，收尾 master 被杀前拉起的新 worker；`matchingServiceID` 把残留进程对回已安装且未运行的服务，修完会列出「启动受影响的服务」。
- nginx 权限失败（`open() ".../runtime/nginx/<版本>/nginx.pid" failed (13: Permission denied)`）根因是 root 启动过的服务留下 root 所有的 pid 文件；清理动作在用户可写的目录里直接删除该文件（unlink 由目录权限决定，不需要 root），清理后与启动服务列为两项，可单独执行。
- 手动类配置错误（缺特权助手、站点没选 PHP 版本、手动配置无效）不给修复按钮，只给具体处理提示，避免点了修复只能得到同一条失败。
- 修复结果逐条显示并写入运行日志；执行完自动再诊断一遍刷新问题清单，上次修复结果保留对照。
- 测试 `scripts/test-devtools-diagnostics.swift`（107 项断言）覆盖原因分类、修复清单与顺序、root 遗留文件清理、残留进程、配置漂移、新动作顺序、确认弹窗逐项勾选、手动问题不给修复、hosts 与助手缺失场景；`scripts/test-devtools-process-tree.swift`（9 项断言）覆盖 worker 反查 master、孤儿 worker、受保护进程排除、descendants 与 roots 计算。

## 2026-12-25 · 更新渠道、软件包改版、一键部署、签名管理与 TrustMe

版本仍为 1.18.2（build 32），发布冻结中：只提交与推送 main，不打 tag、不发 release。

### 更新渠道

- `Core/UpdateChannel.swift`：`UpdateChannel`（stable / prerelease / nightly）与 `UpdateNightly` 纯逻辑；旧 `skipPrereleaseUpdates` 布尔值自动迁移（true → stable，false → prerelease），新键 `com.skyc8266.deepsleep.updateChannel`。
- nightly 取数：`GET /repos/Mofan2020/DeepSleep/actions/workflows/release.yml/runs?branch=main&status=success&event=push`，取最新运行号，与 `lastInstalledNightlyRunNumber` 比较；同号不重复安装。
- nightly 下载：`https://nightly.link/Mofan2020/DeepSleep/workflows/release.yml/main/DeepSleep-nightly.zip`。nightly.link 只索引 `push` 触发的成功运行，因此 `.github/workflows/release.yml` 增加 `push.branches=[main]`，并在 build job 中对 `refs/heads/main` 额外上传 artifact `DeepSleep-nightly`（内容同 `build/release/`：`DeepSleep.zip` 与 `DeepSleep.zip.sha256`）。
- 下载后流程：外层 artifact zip 用 ditto 解包，找内层 `DeepSleep.zip` 与 `DeepSleep.zip.sha256`；先校验 sha256，再解压内层、校验 bundle id 与 codesign 结构、清 quarantine。nightly 不做「版本号等于 Release tag」校验（显示名为 `nightly #N (短 SHA)`），签名与包结构校验保留。
- 正式 / 预发布渠道沿用 Releases API，`includePrerelease` 由渠道决定；检查释放后成功后仍记录 `lastInstalledNightlyRunNumber` 仅在安装落地时写入（`markInstallPending`）。

### 软件包与目录

- 软件包页拆到 `Views/DevToolsPackagesView.swift`：左侧搜索 + 分类筛选 + 分组列表（状态点、运行中 / 已安装 / 有更新），右侧详情（状态胶囊、已安装实例启停/重启/配置/日志/卸载、可用版本列表与安装进度/取消/错误/构建日志）。操作仍调用原 `DevToolsService` 的安装、线路测速、启停等路径，不新增第二套下载器。
- 新增 `DevToolKind`：git（源码编译）、composer（raw 单文件，依赖 php）、imagemagick（prebuilt，arm64）、sqlite（prebuilt zip）、wpCli（raw 单文件，依赖 php）；分类新增 `.cli`「命令行工具」，`displayOrder` 末尾为 `.cli, .llm`。`devtools-catalog.json` 追加 5 条模板（22 种工具）。
- `DevToolsCatalogUpdater` 增加对应刷新：git（kernel.org 列表页）、composer（getcomposer.org/versions + sha256sum）、ImageMagick（GitHub Releases，macOS arm64 资产）、SQLite（sqlite.org/download.html 的 `sqlite-tools-osx-arm64`）、WP-CLI（GitHub Releases 的 `wp-cli-<ver>.phar`）。git 模板为 sourceBuild（直接 make，关闭 gettext/Tcl/Perl/Python，依赖 Xcode SDK 里的 libcurl/expat）。

### 一键部署与 Hexo

- `Core/DevDeployService.swift`（@MainActor，单例 + 可注入 service/paths/credentialStore）与 `Views/DevDeployView.swift`；侧边栏新增 `.devDeploy`「部署」，原开发者分组拆为「开发者」4 项 +「部署与数据」3 项。
- WordPress：检查并自动启动已安装的 PHP / MySQL / Web 服务器 → 下载 `wordpress.org/latest.zip` → 解压并展平 `wordpress/` → 用 mysql 客户端（Unix socket，root 密码取 `DevDatabaseKeychainStore`）建库、建 `wp_xxx` 用户并授权 → 写 `wp-config.php`（随机 8 个 salt）→ `service.addSite` 为 `.php` 站点（rewrite `wordpress`）；凭据只在结果区显示并支持选中复制。
- Typecho：下载 GitHub latest `typecho.zip`，展平后建 `.php` 站点，安装向导留给站内页面。
- Hexo：`Core/HexoProject.swift` 纯逻辑（`package.json` 的 dependencies/devDependencies 含 hexo 且有 `_config.yml/_config.yaml`；顶层解析 title/theme/url；slug 规范化）。`DevDeployService` 记录存 `hexo-sites.json`（ISO8601、sortedKeys）；`npx --yes hexo generate` 在项目目录运行（PATH 注入 Node 的 bin）；预览把 `public/` 挂成静态站点（记录 siteID、复用同站点）；Git 推送依次 add -A → commit → 检查 remote → push origin <branch>，没有 remote 时报错且不假装成功。
- 所有部署动作通过 `DevToolsService` 的 `addSite/updateSite/start`，不绕开站点模型；部署互斥（busy 时拒绝并发）。

### 签名管理与 TrustMe

- `Core/SignatureService.swift` + `Views/SignatureView.swift`：`codeSign` 工具改为 `SignatureManagementView`（分段：代码签名复用 `CodeSignView`、签名身份、文档签名、邮件签名、验签）。
- 身份：`SecItemCopyMatching(kSecClassIdentity)` 枚举钥匙串身份；`SecPKCS12Import` 导入 .p12/.pfx。签名：`CMSEncoder`（SHA-256、可 detached）；文档签名写 `.p7s`/`.p7m`；邮件生成 multipart/signed 的 .eml（CRLF、base64 签名段）；验签用 `CMSDecoder` + `SecTrustEvaluateWithError`，错误只用 Security 框架返回码/文案。
- `Core/TrustMeModels.swift`（纯逻辑：服务名前缀精确匹配、目标证书 CN 判断、ACL 归属统计）+ `Core/TrustMeService.swift` + `Views/TrustMeView.swift`。工具箱新增 `ToolboxTool.trustMe`，侧边栏条目仅在工具箱进入。
- TrustMe 证书：先读当前应用自身代码签名链里的证书（正式构建同时带 CN=Skyc8266 与签发它的 Deep Sleep Local CA，即便本地 CA 不在钥匙串），再枚举钥匙串里 CN=Skyc8266 的身份证书、CN 含 Deep Sleep Local CA 的证书，以及 `CertificateService.shared.authorities` 的 CA；按 PEM 去重。信任状态由 `CertificateTrustManager.status` 与证书中心记录的写入域取并集（非 root 读不到 admin 域名册）。加入/移除信任复用 `CertificateTrustManager.add/remove`（admin 域由系统弹管理员授权）。
- TrustMe 钥匙串：只读 `kSecReturnAttributes` + 条目引用取 ACL 元数据（`SecKeychainItemCopyAccess` → `SecAccessCopyACLList` → `SecACLCopyContents` → `SecTrustedApplicationCopyData`），与 `SecTrustedApplicationCreateFromPath(nil)` 的当前应用数据比较；扫描路径不请求 `kSecReturnData`，不会弹窗。一键授权只对未授权条目串行执行 `SecItemCopyMatching(kSecReturnData)`，用户取消（-128）立即停止，结束后重扫 ACL 以实际状态核对结果。

### 验证

- `xcodegen generate` + `xcodebuild -configuration Debug -derivedDataPath … CODE_SIGNING_ALLOWED=NO build` → BUILD SUCCEEDED。
- `bash scripts/run-all-tests.sh` 新增 `update-channel`（27 项）、`hexo-project`（19 项）、`trustme-policy`（22 项）、`trustme-service`（8 项，真实钥匙串只读 ACL 扫描），`devtools-catalog-refresh` 扩到 76 项（覆盖 5 类新工具的刷新解析），`devtools-catalog` 改为 22 种工具并更新分类顺序；全量 5304 项断言通过、0 个脚本失败。
- `python3 scripts/check-l10n.py`：缺译 0、占位符不匹配 0、未真正翻译 0、多余旧 key 0；`python3 scripts/check-docs.py` 全部一致。
- 真实接口探测：推送 main 后 push 触发的 release 工作流 run `51785521124`（run_number 58，head `6df94dc`）成功；`actions/workflows/release.yml/runs?branch=main&status=success&event=push` 返回该运行，产物同时包含 `DeepSleep-release` 与 `DeepSleep-nightly`（各 8.8 MB）。nightly.link 的 workflow/branch URL 以 GET 返回 8.4 MB zip（内含 `DeepSleep.zip` 与 `DeepSleep.zip.sha256`，sha256 与内层 zip 实测一致）；nightly.link 对 HEAD 请求回 404，探测或校验必须用 GET。wordpress.org/latest.zip（含 `wordpress/` 根）与 typecho.zip（根目录平铺）结构已解包确认。
- 未验证（需要人工点击或真实凭据）：签名管理用真实身份签文档/邮件并验签（会弹钥匙串授权）、TrustMe 加入系统信任与一键授权弹窗（不能无人值守触发）、WordPress/Typecho 在本机开发者工具环境里的端到端部署（会写用户 devtools 数据与启动服务）、夜间构建推送后的实际行动版本下载安装。

## 2026-12-25 晚 · TrustMe 补齐私钥授权、部署卡片化与目录扩充、Cloudflare Tunnel 页面

### TrustMe 修正

- 钥匙串扫描新增 CN=Skyc8266 的代码签名身份私钥：`kSecClassIdentity` → `SecIdentityCopyPrivateKey`，按「证书 DER + 私钥 label + applicationLabel」算 id 摘要（同名重复证书会去重），虚拟 service 是 `com.skyc8266.deepsleep.signing-identity`，在列表里显示为「代码签名身份私钥」。此前只扫 generic password 的 `com.skyc8266.deepsleep.*`，所以 `com.skyc8266.deepsleep.certificate` 与身份私钥的授权都没被这项工具处理到。
- ACL 归属判断从「字节完全相等」改为路径等价匹配：去掉末尾 NUL、解析符号链接，并允许 app 包路径与包内可执行文件路径互为前缀；授权后系统新写进 ACL 的自身数据（`recordKnownSelfBlobs`）会存进 UserDefaults `com.skyc8266.deepsleep.trustMe.knownSelfBlobs`，重扫仍认作已授权，修掉「点了始终允许但重扫还是待确认」。
- 一键授权对身份私钥做一次最小签名（RSA PKCS#1 v1.5 / ECDSA，其他类型退回 `SecKeyCopyExternalRepresentation`）触发系统授权框；generic password 条目仍走 `kSecReturnData`。扫描路径仍不碰密文，本机真实钥匙串扫描测试（10 项）没有弹窗，且确认 3 条不重复的 Skyc8266 身份私钥进入列表。
- `DispatchQueue.async` 在 CI 的较新 Swift 工具链上把闭包参数解析成 `DispatchWorkItem` 构造并报错（本地旧版 Xcode 不报），这两个桥接调用先显式构造 `DispatchWorkItem(block:)` 再 `async(execute:)`，不依赖编译器重载选择。

### 一键部署卡片化

- 新增 `Core/DeployCatalog.swift`：10 张卡片——WordPress、Typecho、phpMyAdmin、DokuWiki、Grav、Pico、Drupal、Nextcloud、自定义 PHP 站点、Hexo；每张带分类、说明、依赖、下载来源、marker 文件、安装入口与默认域名。Grav/Pico 从 GitHub latest Release 资产名解析，其余用官方固定地址。
- 通用部署流程在 `DevDeployService.deploy(app:name:domain:)`：检查并自动启动依赖 → 下载（GitHub API 解析资产）→ zip 用 ditto、tar.gz 用 tar 解压 → 展平顶层目录 → 校验 marker → 建库建用户（WordPress/Drupal/Nextcloud）→ phpMyAdmin 写 config.inc.php（cookie 登录、随机 blowfish、端口取 MySQL 配置）→ 自定义站点写起始 index.php → 建普通 DevSite。部署记录 `DeployedAppRecord` 存 `deployed-apps.json`（数据库凭据、入口、提示），全部复用现有 `DevToolsService` 站点与启停。
- 部署后配置：`updateDeploymentRecord` 可改站点名称、域名、访问协议（HTTP / HTTPS / 两者），经 `service.updateSite` 同步到普通站点并更新访问地址；页面提供打开站点、打开安装入口、复制数据库凭据、打开站点目录、跳到「网站」页继续配置，以及只删记录不删站点的移除操作。
- `Views/DevDeployView.swift` 重写：顶部依赖胶囊 + 分类筛选 + 搜索 + 卡片网格，点卡片开 760×640 详情面板（说明、运行环境、部署表单、已部署站点卡片）；Hexo 详情里保留接入已有项目（NSOpenPanel）、选父目录新建、生成、生成并预览、Git 推送、移除记录与命令输出。

### Cloudflare Tunnel（内网穿透）

- 新增 `Core/CloudflareTunnel.swift`（子域名/根域名规范化与校验、hostname 拼接、`ingress` YAML 生成、`cloudflared tunnel list --output json` 解析）与 `Core/CloudflareTunnelService.swift`（`tunnel login` 登录授权、`tunnel list/create`、配置写 `DevTools/cloudflared/config.yml`、`tunnel route dns` 建路由、启停服务；`installCloudflared()` 从软件目录装最新版）。
- 新增 `Views/CloudflareTunnelView.swift`，侧边栏「部署与数据」组新增 `.devTunnel`「内网穿透」（该组现为 4 项）：左侧工具列表 + 右侧面板，包含「登录授权 / 已登录」、刷新按钮、Cloudflare 根域名、本地域名下拉（取自站点列表）、子域名输入与完整域名预览、映射表格（删除）、底部状态胶囊（未安装 / 已停止 / 运行中）、帮助按钮和安装 / 登录授权 / 停止 / 保存并启动（或重启）主按钮。
- cloudflared 的 `DevToolsLaunchPlans`：存在 `cloudflared/config.yml` 时改用 `tunnel --no-autoupdate --config <config> run`，否则退回旧快速隧道 / 令牌模式；软件包页与服务页里 Cloudflared 的「配置」按钮改为打开内网穿透页面，不再打开通用配置弹窗。
- 架构校验：已解包核对 DokuWiki（顶层 `dokuwiki-<日期>/`，含 `install.php`、`doku.php`）与 Pico（根目录直接含 `index.php`、`content/`、`config/`）；phpMyAdmin 5.2.3 全语言包与 Drupal latest tar.gz 的下载地址 HEAD 返回 200；WordPress/Typecho 结构上一节已核对。

### 验证

- `xcodebuild -configuration Debug` BUILD SUCCEEDED。
- `bash scripts/run-all-tests.sh`：5393 项断言通过、0 个脚本失败（新增 `deploy-catalog` 41 项、`cloudflare-tunnel` 39 项；`trustme-policy` 29 项、`trustme-service` 10 项）。
- `python3 scripts/check-l10n.py`：缺译 0、占位符 0、空值 0、未真正翻译 0、多余旧 key 0（新增 185 条中英，删掉 35 条旧部署/Hexo 文案）。
- 未验证（需人工点击或真实部署）：TrustMe「一键授权」的系统弹窗流程与系统信任管理员框、Cloudflare 登录浏览器授权与真实隧道启动/升级 DNS、Grav/Drupal/Nextcloud 实际下载解压与安装向导、部署后修改 HTTPS 协议触发本地 CA 签发、Google/Cloudflare 网络连通性。

## 2026-12-26 · 照片管理工具

### 功能与规则

- `Core/PhotoImportModels.swift`（纯逻辑）：媒体类型用 `UTType` 判断（`.image` → 照片，`.movie` / `.video` → 视频），不做扩展名白名单；文件指纹 = 路径 + 大小 + 修改时间（Unix `TimeInterval`）+ inode，同路径被替换或改写会被认作新文件。`PhotoImportCandidateTracker` 要求同一指纹连续两次扫描一致且距第一次看到已过 `settleSeconds`（默认 1 秒），避免导入拷贝到一半的文件。
- 账本 `PhotoImportArchive.ledger` 按路径存指纹与状态：`existing`（开始监听前已有，不导入）、`imported`、`kept`、`failed`。用户点「开始监听」时对当前文件夹做一次基线，全部记为 `existing`；启动恢复监听时不重做基线，应用关闭期间放入的文件会在恢复后导入。导入失败也记账本（不会反复重试同一个坏文件）；已处理条目超过 500 条时只裁非 `existing` 的旧条目，基线条目不裁（裁掉会被重新当新文件导入）。
- `Core/PhotoImportPersistence.swift`：`~/Library/Application Support/DeepSleep/photo-import.json`（`DEEPSLEEP_PHOTOIMPORT_DIR` 可改目录），原子写；坏文件先复制一份 `*.broken-<原因>-<时间戳>` 再返回 nil。日期用 `.secondsSince1970` 编解码 —— ISO8601 会丢亚秒精度，重启后指纹对不上会让所有旧文件被重新导入一遍。
- `Core/PhotoImportService.swift`：`FSEventStream`（目录树级、`kFSEventStreamCreateFlagFileEvents`）监听一切变动，0.35 秒去抖后递归扫描整棵目录树；扫描跳过隐藏文件 / 隐藏目录、包目录内部与符号链接。导入走 `PHPhotoLibrary` 的 `.addOnly` 权限与 `PHAssetCreationRequest`（`.photo` / `.video`，`shouldMoveFile = false`），写入系统「照片」默认图库、不建相簿、不保留文件夹结构。导入成功后按 `moveToTrash`（默认开）用 `FileManager.trashItem` 把源文件移到废纸篓并记账本；移入废纸篓失败时文件保留、仍记为已导入并显示原因。照片图库未授权时不消费文件、不改账本，授权后由扫描补上。所有结果通过 `onLog` 写运行日志，`AppDelegate` 启动时恢复上次监听（`watchingWasActive`）。
- `Views/PhotoManagerView.swift`：顶部「数据丢失警告与免责声明」卡片（静默导入、不保留文件夹结构、清空废纸篓不可恢复、建议复制而非移动原文件、按现状提供不承担损失）；监听文件夹区显示路径、文件夹可读 / 可写与照片图库权限胶囊、权限错误文案、开始 / 停止 / 立即扫描；导入后处理区是移入废纸篓开关（只影响之后导入成功的文件）；最近记录列出文件名、结果、大小、时间并可清空。
- 接线：`ToolboxTool.photoManager`（系统工具分组）、`SidebarItem.photoManager`、`ContentView` 详情路由与返回工具箱、工具箱卡片（监听中 / 未监听、已导入数量）；`Info.plist` 新增 `NSPhotoLibraryAddUsageDescription`；`PlistKnowledge` 补对应条目；新增 71 条中英译文。
- 测试用注入：导入器、权限提供者 / 请求器、废纸篓处理、`fileWatchingEnabled` 都可替换 —— 测试不写真照片库、不动真实废纸篓与用户配置。

### 验证

- `xcodegen generate` + `xcodebuild -configuration Debug -derivedDataPath /tmp/DeepSleepDD CODE_SIGNING_ALLOWED=NO build` → BUILD SUCCEEDED。
- `swiftc` 直接编译运行 `scripts/test-photo-import-policy.swift`（63 项断言）与 `scripts/test-photo-import-service.swift`（67 项断言），全绿；已加入 `scripts/run-all-tests.sh`（`photo-import-policy` / `photo-import-service`）。覆盖：类型判定、指纹比较、稳定性计时、账本裁剪、存档往返（含亚秒精度）、递归扫描跳过隐藏/包/符号链接、访问权限、基线跳过、嵌套目录导入、移入废纸篓 / 保留源文件、失败记账与不重试、重启恢复、权限拒绝后授权补导入、不存在文件夹拒绝。
- `test-toolbox-layout`、`test-toolbox-gate` 通过；`python3 scripts/check-l10n.py` 缺译 0 / 占位符 0 / 空值 0 / 未真正翻译 0 / 多余 key 0；`python3 scripts/check-docs.py` 全部一致。
- 未验证（需真实授权与人工操作）：真实照片图库的导入授权弹窗与实际导入结果、FSEvents 在真实文件夹上的实时触发、通过 NSOpenPanel 选择真实文件夹并移入系统废纸篓的完整流程、系统「照片」对 RAW / Live Photo 等特殊格式的处理。
- CI（Xcode 26.6）构建失败位置在 `TrustMeService.requestIdentityKeyAccess` 的 `withCheckedContinuation` 闭包：编译器报 `failed to produce diagnostic for expression`（本地 Xcode 27.3 / Swift 6.4.4 不报）。修法是把 continuation 闭包里的 `DispatchWorkItem` 与 SecKey 表达式拆成 `performIdentityKeyProbe` / `identityKeyProbeStatus`（与 `requestReadData` 同样处理），并给 `PhotoImportService` 里的两个 `withCheckedContinuation` 显式标注 continuation 类型。重跑后错误收敛到同一函数里的 `error?.takeRetainedValue() as NSError?` 一行（Xcode 26.6 对 Unmanaged 转 NSError 的可选桥接触发编译器崩溃）；改成 `cfError as NSError` 又报 `'CFError' is not convertible to 'NSError'`，最终直接用 `CFErrorGetCode(cfError)`，不做桥接。本地编译与 `trustme-service`（10 项）通过；CI 结果待重跑确认。


## 2026-12-27 · 钥匙串集中条目、权限检查、照片多文件夹与工具页扩充

### 钥匙串集中与 TrustMe 授权

- 新增 `Core/KeychainVault.swift`：所有需要保密的凭据（DDNS、证书私钥、数据库密码、AI 保活 Key、SMTP 密码）统一存放进钥匙串单一条目（service `com.skyc8266.deepsleep.vault`，account `vault`，值为 key → Data 的 JSON）。`DDNSCredentials`、`CertificateKeychain`、`DevDatabaseAccounts`、`KeepAliveKeychain`、`EmailChannel` 改为走 `KeychainVault.shared`；旧版独立 service 仍能被 `VaultKey` 的 legacy 映射读到，首次读取某个 key 时按 key 惰性并入集中条目并删除旧条目（不在加载时批量读取，避免连续弹多个授权框）。`setData(nil)` 在没有集中条目时会清掉对应旧条目，避免删除凭据后下次读取又复活。
- `TrustMeService` 扫描仍只读属性与旧式 ACL 元数据（不读密文、不弹窗）；旧式无关判断保留，非旧式条目以「实际读取成功过」的持久化 `verifiedItems` 为准。点「一键授权」对未授权普通条目实际读一次数据、对代码签名身份私钥做一次最小签名探测；读取成功后把旧条目并入集中条目，取消（-128 / authFailed / interactionNotAllowed）立即停止后续授权。`TrustMeModels` 的 `TrustMeKeychainItem` 改为保存 `authorized: Bool`，不再把 ACL 推断结果当成可读结论。
- `scripts/test-trustme-service.swift` 改为只测纯逻辑（命名空间筛选、目标证书、ACL 综合、`VaultKey` 规则、权限清单文案），不访问真实钥匙串、不读取 TCC 状态，避免测试触发系统授权弹窗；`test-keychain-auth-behavior.swift` 继续默认跳过（需 `DS_KEYCHAIN_AUTH_TEST=1`，运行前要告知用户）。

### 系统权限检查

- 新增 `Core/SystemPermissionChecks.swift`：`PermissionID` 覆盖系统音频录制、屏幕与系统音频录制、完全磁盘访问、照片图库写入、麦克风、相机、辅助功能、输入监控以及桌面 / 文稿 / 下载文件夹；无需弹窗的项目（屏幕录制预检、辅助功能、输入监控、照片/麦克风/相机状态、通过尝试打开受 TCC 保护的 TCC.db 判断完全磁盘访问）在一次检查中读取，文件夹访问只在点「检查文件夹访问」时读取对应目录，音频录制状态没有 API 可读，由 `AudioControlManager.permission` 持久化到 `SystemPermissionDefaults.audioTapPermissionKey`（`com.skyc8266.deepsleep.audioTapPermission`）后读取。
- `TrustMeView` 增加「系统权限检查」卡片：列出每项权限的状态与说明，提供重新检查、检查文件夹访问、单项请求授权（照片、屏幕录制、输入监控、辅助功能、文件夹）与打开系统设置入口。

### 照片管理：多文件夹与分页

- `PhotoImportArchive` 版本升到 2，新增 `folderPaths: [String]`，旧存档只有 `folderPath` 时解码为单元素列表，编码时仍写出第一个路径作为 `folderPath` 兼容旧版；`recordsPageSize = 20`。
- `PhotoImportService` 支持同时监听多个文件夹（`startWatching(folderPath:)` 追加并只给新文件夹做基线，不清空已有账本与记录；`removeFolder(path:)` 移除单个文件夹，剩余文件夹继续监听；`stopWatching` 保留列表）；`PhotoImportService` 遍历所有 `folderPaths` 扫描并汇总新指纹。
- `PhotoManagerView` 的文件夹区改为列表（逐文件夹显示可读 / 可写与权限问题、可移除），`NSOpenPanel` 支持多选；导入记录按每页 20 条分页并显示页码与总数，清空记录时回到第一页。

### 开发者工具页面与源码依赖

- 移除 `DevToolsOverviewView` 与侧边栏 `.devOverview`；原「开发者工具」总览里的设置入口移到软件包页标题旁齿轮，打开 `DevToolsSettingsSheet`。侧边栏「开发者」组为软件包、服务、网站、服务日志、端口与进程、运行环境；「部署与数据」组为部署、内网穿透、数据库管理、数据与目录、诊断与修复。
- 新增 `Views/DevToolsExtraViews.swift`：服务日志（列出服务日志与源码构建日志并只读查看）、端口与进程（列出已配置端口并查询占用进程，可查询任意端口）、运行环境（已安装包路径、PHP 扩展、bin 入口）、数据与目录（统计各开发者目录占用并可在访达打开）。
- `DevToolsSourceBuilder.requirementStates(for:toolchainAvailable:)` 将源码编译依赖标成已安装 / 未安装 / 自动下载 / 检测中；软件包概要与下载线路面板都使用这套状态，未安装时提示 Xcode 命令行工具未安装并给出 `xcode-select --install`。Xcode 命令行工具是否可用由 `toolchainInstalled()` 检查 `xcode-select -p`、`/usr/bin/make`、`/usr/bin/clang`。

### 证书详情与签名管理

- 新增 `Core/CertificateInspector.swift`（读取 `SecCertificateCopyValues` 与 `SecCertificateCopyKey` 解析主体、签发者、序列号、版本、有效期、签名算法、公钥、密钥用途、扩展密钥用途、SAN、基本约束、主题/颁发者密钥标识、SHA-256 与 SHA-1）与 `Views/CertificateDetailSheet.swift`（分组展示并逐项复制）。
- 证书中心每个 CA 与证书都有「详细信息」入口，概览增加已过期 / 即将过期计数；签名管理的身份列表与选择器显示组织、邮箱、序列号前缀与 SHA-256 前缀，并提供证书详细信息面板。

### nightly 自动更新

- `UpdateManager` 新增 `pendingNightlyRunKey`：安装前只记录待安装的运行号，只有安装结果 success 才写入已安装运行号；`installedNightlyRunNumber()` 同时参考集中记录与 Info.plist 的 `DSNightlyRunNumber`（`scripts/build-release.sh` 在 `GITHUB_RUN_NUMBER` 存在时注入）。
- 自动检查间隔按渠道计算：nightly 30 分钟一次，其他渠道 24 小时；切换渠道清除 `lastCheckKey` 让新渠道立即检查；`SleepController` 启动后除首次检查外每 15 分钟调用一次 `autoCheckIfDue()`（由 `checkInterval` 决定是否真正发请求）。

### 验证

- `xcodegen generate` + `xcodebuild -configuration Debug -derivedDataPath /tmp/DeepSleepDD CODE_SIGNING_ALLOWED=NO build` → BUILD SUCCEEDED。
- `bash scripts/run-all-tests.sh` 全量 5558 项断言通过、0 个脚本失败（含新增的 `photo-import-policy` 多文件夹存档与分页常量断言、`photo-import-service` 多文件夹并行监听与移除文件夹后继续监听断言；`trustme-service` 26 项纯逻辑；`devtools-port-termination`、`ddns`、`ddns-service` 均通过）。
- `python3 scripts/check-l10n.py`：缺译 0、占位符不匹配 0、空值 0、未真正翻译 0；`python3 scripts/check-docs.py` 全部一致。本轮新增文案已补中英译文；历史移除页面留下 32 条未使用旧 key（检查退出码仍为 0）。
- CI：main 推送后 release 工作流 run `52100526553`（head `e7a4b53`）build 成功。
- 未验证（需真实授权或人工操作）：TrustMe 点「一键授权」后的系统弹窗与钥匙串合并、系统权限检查读取真实 TCC 状态与跳转系统设置、真实照片图库多文件夹监听与分页界面交互、源码编译依赖缺失时的实际安装流程、nightly 自动更新在真实更新流程里的下载安装。


## 2026-12-28 · TrustMe 实际读取钥匙串内容 + 自动检查与一次性开始授权

- 钥匙串状态不再以 ACL 推断为准：`TrustMeService.refreshKeychain()` 改为 `async`，对集中条目实际执行 `SecItemCopyMatching(kSecReturnData)` 读取内容（`KeychainVault.readRaw`），能读出并解码合法 JSON 才算可读取；读不到才标记待授权。`verifiedItems` 仅作为「过去实际读成功过」的提示决定是否自动探测，不再直接决定授权状态；ACL 信息仅用来避免对明确未授权的集中条目在扫描阶段触发 SecurityServer 阻塞。旧版独立条目在自动扫描时只列出、不读密文（避免打开页面连续弹多个旧 ACL 授权框），留给「开始授权」读取并合并。`KeychainVault.absorbLegacyItem(service:account:data:)` 支持直接使用已读出的内容，避免旧条目迁移时二次读取。
- 身份私钥也在 `scanSigningIdentities()` 中实际做一次可选签名探测（ACL 允许/已授权过时），不再只看 ACL 文本。
- TrustMe 打开页面自动完成全部检查：`refreshAll()` 为 async，依次检查证书信任、`refreshKeychain()`（实际读取内容）、`checkFolderPermissions()`（桌面/文稿/下载）。窗口 scenePhase 回到 active 时自动重跑；移除证书卡片刷新按钮、钥匙串重扫/一键授权按钮、权限区重新检查/检查文件夹访问按钮与单项请求按钮。
- 新增全局「开始授权」按钮（只在本页检测到钥匙串待授权或可由系统弹窗授予的权限未授权时显示）：`authorizeAll()` 对未授权钥匙串条目逐个实际读取（集中条目优先，旧条目读成功后带着数据并入 vault；身份私钥做签名探测；用户取消立即停止后续），读成功但内容无法解析/合并失败会如实报错；随后 `requestAllPermissions()` 一次性请求照片追加、屏幕录制、输入监控、辅助功能与三个文件夹权限。文件夹访问一次检查三个目录，结果写入 `folderPermissionStates`；完全磁盘访问与系统音频录制没有可调用 API，麦克风、相机当前功能不使用且未配置用途说明，这四项保留「打开系统设置」按钮并在结果中提示需手动开启。`PermissionID.canRequestFromApp` 标明哪些权限能由应用请求。
- 授权报告改为按「项」统计并汇总权限/钥匙串结果；`authorizeAll` 在全部可自动项完成后仍会列出需要手动开启的项目数量。
- 测试 `scripts/test-trustme-service.swift` 仍不访问真实钥匙串，仅增加 `PermissionID.canRequestFromApp` 断言（共 28 项通过）。
- 验证：`xcodegen generate` + `xcodebuild -configuration Debug ... CODE_SIGNING_ALLOWED=NO build` 通过；`check-l10n.py` 缺译 0 / 占位符 0 / 空值 0 / 未真正翻译 0；`trustme-service` 28 项通过。未在真实钥匙串上运行自动读取或「开始授权」：实际系统授权弹窗、真实钥匙串内容读取、迁移与 TCC 弹窗需人工在 App 内验证。

## 2026-12-30 · 审阅问题修复：叶证书信任、侧边栏与页签、照片管理开始监听

### 证书信任

- `CertificateTrustManager.add` 之前对任何证书都传 `nil` 信任设置。`nil` 只对自签根有效（按 TrustRoot 解释），CA 签发的叶证书 `SecTrustSettingsSetTrustSettings` 返回 errSecParam (-50)，TrustMe 的「加入系统信任」对叶证书必然失败。现在 `trustSettings(for:)` 对非自签证书传 `kSecTrustSettingsResult = kSecTrustSettingsResultTrustAsRoot` 的设置字典，自签根沿用 `nil`；`isSelfSigned` 用 `SecCertificateCopyNormalizedSubjectSequence` 与 `SecCertificateCopyNormalizedIssuerSequence` 比较。`scripts/test-certificate-trust.swift` 用引擎生成的 CA 与叶证书验证两种形状（不写系统信任设置）。
- `TrustMeService.refreshKeychain()` 以前在列出条目成功后把 `lastError` 一律置 nil；`authorizeAll()` 里用户取消时设下的取消提示会被紧接着的 `refreshKeychain()` 清掉，界面只闪一下。现在只清自己设置过的「列出钥匙串条目失败」文案（`keychainListingError`），其它操作留下的 `lastError` 保留。

### 侧边栏

- 开发者 11 个子页面不再占侧边栏条目，收进新的 `DevToolsHubView`（顶部页签切换）；侧边栏「工具」组两项：工具箱、开发者工具（`SidebarItem.devTools`）。侧边栏分组从 8 组 28 项减到 6 组 18 项。选中任何开发者子页面时侧边栏高亮「开发者工具」一行（`sidebarSelection` 绑定把子页面映射成 `.devTools`），`PageRouter` 跳转仍落到具体子页面。`DevDeployView` 改成自带 `ScrollView`（聚合页不再在外面包滚动视图）。
- 底部状态区从最多 4 行压成一行：睡眠状态 + 完全禁止睡眠 / 服务器模式 / 完全控制图标（文案放悬浮提示）+ 地球图标语言菜单；整块加 `.bar` 材质底，列表滚到下面的条目不会透出来和状态字叠在一起。
- 默认窗口从 1000×700 改为 1080×860，能放下整个侧边栏；窗口更小时侧边栏可以滚动，底部状态区不透明、不会压字或被窗口底裁掉。

### 照片管理

- `PhotoImportService.resumeWatching()`：停止监听后按现有 `folderPaths` 重新开始监听（不重做基线，沿用账本，扫一遍停止期间放入的文件；文件夹不可用或照片权限缺失时写 `lastError`）。`PhotoManagerView` 在未监听且已有文件夹时显示「开始监听」按钮。
- 文件夹行移除、扫描 / 停止监听、记录分页改成图标按钮 + 悬浮提示；文件夹可用时不再重复显示「可读 可写」（「可读写」胶囊已说明），不可用时才展开。

### 其它界面与清理

- TrustMeView 证书行的两枚长文本按钮改为盾牌 / 人像图标按钮（实心 + 绿色表示已信任，`.help` 说明加入或移除哪个信任域）；证书卡与权限卡标题栏加刷新 / 检查文件夹图标按钮；权限行的「打开系统设置」改齿轮图标。
- 总览工具栏的编辑布局 / 恢复默认布局、工具箱的恢复默认顺序改为纯图标 + 悬浮提示；工具箱卡片描述加 `.help` 显示被两行截断的全文，空态文案改成「点右上角的恢复按钮」。
- 过期注释：`SystemPermissionChecks.swift` 文件夹访问改为页面打开时自动检查；`DDNSCredentials.swift`、`DevDatabaseAccounts.swift` 改为集中条目 KeychainVault 的说法；删掉 `DevDatabaseKeychainStore.baseQuery`（已无人使用）。

### 验证

- `xcodegen generate`（新增 DevToolsHubView.swift 进工程）+ `xcodebuild -configuration Debug -derivedDataPath /tmp/DeepSleepFixDD CODE_SIGNING_ALLOWED=NO build` → BUILD SUCCEEDED。
- `bash scripts/run-all-tests.sh`：5571 项断言通过、0 个脚本失败（新增 `certificate-trust` 6 项；`photo-import-service` 由 67 项增到 87 项，含开始监听的恢复与不重做基线断言）。
- `python3 scripts/check-l10n.py` 缺译 0 / 占位符 0 / 空值 0 / 未真正翻译 0（多余旧 key 57，退出 0）；`python3 scripts/check-docs.py` 全部一致。
- 未验证：新侧边栏与底部状态行在真实窗口各尺寸（1080×860 / 1440×869 / 1000×700）下的实际显示、TrustMe 页在叶证书加入信任成功后状态是否刷新为已信任、照片管理「开始监听」按钮的真实点击（需要打开 GUI 窗口，不能自动进行）。`TrustAsRoot` 设置字典对叶证书返回 0、`nil` 返回 -50 由审查阶段的临时证书探针实测。

## 2026-12-31 · MCP 服务、软件包目录自动刷新与更多工具、开发者工具界面

### MCP 服务（新）

- 结构：`deepsleep-mcp` 是独立命令行目标（`DeepSleepMCP/`，`project.yml` 里 `type: tool`），由 `Embed MCP Server` 构建阶段拷进 `Deep Sleep.app/Contents/MacOS/deepsleep-mcp`。它走 stdio 的 newline-delimited JSON-RPC 2.0（`initialize` / `ping` / `tools/list` / `tools/call`；stdout 只写 JSON-RPC，诊断日志走 stderr 且要 `DEEPSLEEP_MCP_DEBUG`），自己不碰应用状态，把工具调用通过本地 Unix socket `~/Library/Application Support/DeepSleep/control.sock` 转给应用。应用没在运行时自动用 `open -g` 拉起，最多等 20 秒。
- 应用侧：`ControlServer` 监听 control.sock（0600、`getpeereid` 校验 uid、每连接一帧请求一帧响应、worker 队列负责 socket 读写，handler 派到主线程执行）；`ControlRouter` 是 `@MainActor` 的方法路由，错误码 `invalid_params` / `unsupported` / `needs_user_presence` / `failed` / `unknown_method`。需要管理员密码、Touch ID 或在界面点按钮的操作（安装助手、开关完全控制/服务器模式、钥匙串授权、Cloudflare 登录、全部信任）返回 `needs_user_presence`，并在 message 写清去哪个页面操作；不静默假装成功。请求进来先 `await SleepController.shared.ensureReady()`，与 URL/CLI 同一套安全阀。
- 方法：288 个，按领域拆在 `ControlSystemHandlers` / `ControlAutomationHandlers` / `ControlMonitorHandlers` / `ControlToolboxHandlers` / `ControlUtilityHandlers` / `ControlCertificateHandlers` / `ControlDevToolsHandlers` / `ControlDevToolsSiteHandlers` / `ControlDDNSUptimeHandlers`（含照片管理）。工具箱卡片排序、窗口布局这类纯界面偏好没有对应方法（用户明确排除）。
- MCP 工具清单 `DeepSleepMCP/ControlCatalog.swift` 由 `scripts/gen-control-catalog.py` 从 handler 源码的 `register("…")` 生成（标题按动词+领域词拼），改 handler 后重新跑脚本；`scripts/test-control-catalog.swift` 比对 handler 注册名与清单名字一一对应。
- 接入：`MCPAgentInstaller`（`DeepSleep/Core/MCPAgentInstaller.swift`）支持 12 个 agent，顺序 Hermes Agent（YAML，`$HERMES_HOME` 或 `~/.hermes/config.yaml`）、OpenClaw（JSON5，`~/.openclaw/openclaw.json`，先剥注释与尾逗号再按 JSON 解析，写回标准 JSON）、Claude Code、Claude Desktop、Cursor、Windsurf、Codex CLI（TOML `[mcp_servers.deepsleep]`）、Gemini CLI、VS Code（`servers`）、Cline、Zed（`context_servers`）、opencode（`mcp`，type local、command 为数组）。安装只合并 `deepsleep` 一条并保留其它键，重复安装幂等；卸载只删这一条；`manualConfigJSON` / `manualSnippet(for:)` 给手动复制。界面在 `DeepSleep/Views/MCPView.swift`，侧边栏「工具」组新增「MCP 服务」（`.mcp`）。
- 已知边界：OpenClaw 的 JSON5 只剥注释和尾逗号，**未加引号的键不支持**（解析失败会报「配置文件不是有效的 JSON」并不写入）；Hermes YAML 按行在 `mcp_servers` 下插 2 空格条目，复杂锚点/流式写法不在支持范围。

### 软件包目录：更多工具 + 自动刷新

- `DevToolKind` 新增 deno、bun、pnpm、gh、ripgrep、fd、bat、zoxide、fzf（共 31 种），全部是 CLI（`hasService == false`，无默认端口，不需要配置 schema）；`DevToolsModels` / `DevToolsSpecs` / `DevToolsLaunchPlans` 的 switch 全部补齐；`DevToolsCatalogUpdater.refreshKind` 给每个加了 GitHub Releases 刷新（`refreshGitHubPattern` 新增 `stripPrefix` 以支持 bun 的 `bun-v` 标签，ripgrep 用 `stripV: false`）。
- `Resources/devtools-catalog.json` 给 9 个新工具各放一条模板（版本、文件名、大小、sha256、官方 + 三个 gh-proxy 地址，取自各自最新 release）。首次自动刷新后由上游接管。
- 自动获取 + 手动刷新：`DevToolsSettings.autoRefreshCatalog`（默认开）与 `autoRefreshCatalogIntervalHours = 24`；`DevToolsService.refreshCatalogIfStale(now:)` 在开关打开且（从未刷新过或距上次刷新超过 24 小时）时调用 `refreshCatalog()`，由 AppDelegate 启动任务与 `DevToolsPackagesView.onAppear` 触发；上次刷新时间启动时从用户目录 `catalog.json` 的 `generatedAt` 读回。关掉开关后只有「刷新版本目录」按钮会刷新。设置页新增开关与说明文案。

### 开发者工具界面

- `DevToolsHubView` 页签栏加左侧「开发者工具」标题与分隔线，选中态改「accent 14% 填充 + 28% 描边」，切换加 0.16s 动画与 `.accessibilityAddTraits(.isSelected)`。
- 三处行尾操作从文本按钮改为纯图标按钮（`.borderless` + `.help` 作悬浮提示与辅助功能标签）：软件包已安装行与「服务」页的启动/停止/重启/配置/日志/内网穿透、卸载；网站行的文件（folder）/ 在浏览器打开（safari，新文案）/ 编辑（pencil）/ 删除（trash）。

### 验证

- `xcodegen generate` + `xcodebuild -configuration Debug -derivedDataPath /tmp/DeepSleepFixDD CODE_SIGNING_ALLOWED=NO build` → BUILD SUCCEEDED；`Deep Sleep.app/Contents/MacOS/deepsleep-mcp` 已嵌入。
- `bash scripts/run-all-tests.sh`：5645 项断言通过、0 个脚本失败（新增 `control-catalog` 11、`control-server` 13、`mcp-agent-installer` 50；`devtools-catalog` 的 22 固定数改为 `DevToolKind.allCases.count`）。
- `python3 scripts/check-l10n.py` 缺译 0 / 占位符 0 / 空值 0 / 未真正翻译 0（新补 111 条：handler 报错文案、MCP 页、自动刷新开关、9 个新工具说明等）；`python3 scripts/check-docs.py` 全部一致。
- 未验证：真实 agent 读入并调用 `deepsleep-mcp`（本机没有 OpenClaw/Cursor 等客户端，只有 Claude Code 与 opencode 的配置文件存在），`deepsleep-mcp` 在真实编辑器会话中的握手与工具调用；被 `needs_user_presence` 挡住的操作在界面上完成后的表现；新图标按钮在真实窗口里的观感与悬浮提示。以上需要打开应用或真实 agent 客户端手动验证。

## 2026-12-31 · nightly 版本号 vNYYYYMMDD_X、每日构建修复与 2.0.0 正式版

### nightly 版本号规则

- 稳定版与预发布版仍用 `vX.Y.Z`（如 `v3.1.5`）；nightly 用 `vNYYYYMMDD_X`，例如 `vN20261231_4` 是 2026-12-31（UTC）当天第 4 个 nightly 构建。应用包里的 `CFBundleShortVersionString` 写不带 v 的原始形式 `NYYYYMMDD_X`，界面与日志显示 `vNYYYYMMDD_X`；`UpdateNightly.parse` 两种都接受。
- 当天序号定义：同一 UTC 日里 `branch=main&event=push` 的 release.yml 运行按运行 id 升序，本次运行的位次（只数 id 不大于自己的运行）。只看自己之前的运行，结果不随查询时刻变化，并行触发的构建也不会撞号。
- Actions 侧（release.yml「计算 nightly 版本号」步骤，只在 main 分支 push 时执行）：从 `GET /actions/runs/<run_id>` 取 `created_at` 的 UTC 日期（按运行创建时间算，构建排队跨过 UTC 零点仍归创建那天），再用 `.../workflows/release.yml/runs?branch=main&event=push&created=YYYY-MM-DD` 取当天全部运行 id 数出序号，写入 `DEEPSLEEP_NIGHTLY_VERSION` 与步骤输出。`workflow_dispatch` 不分配 nightly 版本号，也不上传 `DeepSleep-nightly` artifact。
- `scripts/build-release.sh`：有 `DEEPSLEEP_NIGHTLY_VERSION` 时把它作为 `MARKETING_VERSION` 传给 xcodebuild（覆盖 project.yml，源码里不需要每次改 nightly 版本），校验产物版本一致后给 Info.plist 写 `DSNightlyBaseVersion`（= project.yml 的 MARKETING_VERSION，用于从 nightly 切回正式版渠道时比较）；不再注入旧的 `DSNightlyRunNumber`。tag 构建与本地构建不设这个变量，仍用 project.yml 的版本号。
- 应用侧（`Core/UpdateChannel.swift` 的 `UpdateNightly`）：`NightlyVersion`（day + sequence，Comparable）、`parse`、`version(runID:utcDayKey:sameDayRunIDs:)`、`utcDate(fromCreatedAt:)`、`isNewer(version:installed:)`。`UpdateManager.checkNightly` 取最近一次成功的 main push 运行，再取它创建当天的全部运行，算出最新 nightly 版本号，与 bundle 里的当前版本比较；当前版本不是 nightly 写法时（没装过 nightly，或还在普通版本上）视为可装。`ReleaseInfo.nightlyVersion` 校验下载包里的 CFBundleShortVersionString 与算出的版本一致。
- 从 nightly 切回正式版 / 预发布版：`UpdateFlow.action(afterNightlyCheck:releaseVersion:)` 用 `DSNightlyBaseVersion` 比较，正式版高于或等于基准都提供安装（等于基准 = 当天的 nightly 回到同版本正式版），低于基准不降级。旧 nightly（1.18.2 + `DSNightlyRunNumber`）没有 `DSNightlyBaseVersion`，回退用当前版本号比较不了时按 `action(afterCheck:)` 处理，切换到 nightly 渠道会直接装最新 nightly 换成新版本号。

### 每日构建更新失败的原因与修复

- 原因 1：`checkNightly` 与正式版下载分支在开始下载前都 `retryCount = 0`，下载失败后 `handleFailure` 的退避表 `[5s, 30s, 5min]` 永远停在第一档，于是 5 秒重试一次、无限循环。日志实测 nightly.link 连续返回 HTTP 500 时每 5 秒重试十几次。修法：`checkForUpdates(automaticallyInstall:isRetry:)` 只在全新一轮检查（`isRetry == false`）重置 `retryCount`，退避重试递归传 `isRetry: true`；成功路径照常清零。
- 原因 2：nightly.link 的 workflow/branch 地址返回「当前最新一次成功构建」，与查询到的 run 可能错位（查询后又有新构建），缓存未就绪时也会返回 500。修法：主下载地址改为按运行 id 的 `.../actions/runs/<run_id>/DeepSleep-nightly.zip`，失败时退回 workflow/branch 备用地址；下载包仍校验内部版本号等于算出的 nightly 版本，新旧包不会弄混。
- 原因 3：正在运行 nightly 版本（版本号 N…）时切到正式版渠道，`SemanticVersion.isUpgrade` 解析不了 nightly 版本号，永远判成无更新。按上面 `action(afterNightlyCheck:releaseVersion:)` 与 `DSNightlyBaseVersion` 修复。

### 2.0.0 正式版

- Apple Developer Program 签名计划取消，沿用现有自签证书签名链路（仓库 Secrets 不变）；解除 12 月起的发布冻结，版本号升到 2.0.0（build 33），README、release-notes.md、本文件与 docs/release.md 同步更新。
- `scripts/test-update-channel.swift` 重写为 nightly 版本规则（61 项）；`scripts/test-update-flow.swift` 增加切回正式版的四条判定；Debug 构建通过；本地以 `DEEPSLEEP_NIGHTLY_VERSION=N20261231_9` 跑 `scripts/build-release.sh`，产物 Info.plist 确认 `CFBundleShortVersionString=N20261231_9`、`DSNightlyBaseVersion=2.0.0`（本机钥匙串的自签证书没导入 CA，签名步骤在本地失败，签名由 CI 的临时钥匙串完成）；`bash scripts/run-all-tests.sh` 5683 项断言全过、0 个脚本失败；`check-l10n.py`、`check-docs.py` 一致。`scripts/test-check-docs.py` 的 awk 提取改成不跨单引号匹配，否则 nightly 步骤里新增的 `awk -v id=` 会被当成发布说明那段 awk。
- GitHub Actions 实测：main 推送（commit 8563f52，run 52982262681）的「计算 nightly 版本号」得到 N20261231_4（当天第 4 个 main push 构建），构建日志确认 `nightly 版本：N20261231_4`、`==> 版本 N20261231_4`、`nightly 版本：vN20261231_4（不创建 Release）`，run 成功并上传 `DeepSleep-nightly` artifact。
- 踩坑：workflow 与 build-release.sh 的 shell 里，`$VAR` 紧贴中文全角标点（如 `$VERSION（`）时 GNU bash 会把多字节字符并进变量名，`set -u` 下报 `unbound variable`；统一写 `${VAR}`。这处让前两次 main 构建在最后一行 echo 失败（产物与签名都已完成，run 失败）。
- 未验证：用 `gh run download` 或 nightly.link 下载这次 artifact 解包核对 Info.plist（本机到 GitHub artifact 存储的下载只有 ~10KB/s，几次都在中途断开）；应用在真实 nightly 渠道下自动发现并安装新版的完整链路（需要一台装着 nightly 的机器等下一次构建）。v2.0.0 Release 的资产已下载核对：sha256 与 `DeepSleep.zip.sha256` 一致，CFBundleShortVersionString=2.0.0、build 33，app 内含 `deepsleep-mcp`；release 已从 prerelease 翻为正式版并用 `--latest` 标为 Latest。

## 2027-01-01 · 更新检查只亮红点、诊断沿用生效端口、助手 SIGPIPE 与进程接管、端口设置合并

### 自动更新不再自动下载

- `UpdateFlow.action(afterCheck:)` / `action(afterNightlyCheck:)` 发现新版本返回 `.available(version:)`（原 `.download` 改名）；`UpdateManager.checkForUpdates` / `checkNightly` 只记录 `pendingRelease` 并进入 `.available`，不再调用 `downloadAndPrepare`。
- 更新页显示「下载更新」按钮（`downloadAvailableUpdate()`）；下载失败停在 `.failed` 并保留 `pendingRelease`，按钮变成「重试下载」。下载校验通过后仍按「装之前先问我一句」决定停在 `.ready` 还是直接安装。
- 侧边栏「更新」行：`UpdateManager.hasAvailableUpdate` 为真（有已发现未装上的版本）时在行尾显示 7pt 红色圆点；`ContentView.sidebarRow(_:)` 负责渲染，替代原来的 `Label(...).tag(item)` 行。
- 文案：自动检查说明改为「发现新版本时不会自动下载，只在左侧『更新』旁显示一个红点」；新增/删除对应中英翻译条目。

### 误报诊断：端口 8083 未监听 / 配置文件不一致

- 根因：`DevToolsService.planForwarding` 每次都会探测候选内部端口是否被占用；诊断在 nginx 已运行（worker 正监听 8080）时重新计算，把自己监听的 8080 当成占用，顺延到 8083，于是生成配置与磁盘上的 8080 不一致（报配置漂移），又去探测从未监听过的 8083（报「显示运行中但端口没有在监听」）。
- 修复：`planForwarding` 读取 `portForwards[installation.id]` 中已生效的规则，`DevToolsPortPlanner.reusableInternalPort` 直接沿用已分配且未被其它服务占用的内部端口，跳过占用探测；配置对比与端口存活检查都用这份结果。`performRegenerateConfigs` 重启后 `stop` 会清空 `portForwards`，下一次 `start` 重新分配。
- 测试：`scripts/test-devtools-sites.swift` 增加 4 条 `reusableInternalPort` 断言。

### nginx 直接监听 80/443：助手被 SIGPIPE 杀死 + 进程接管

- 日志证据：旧助手在直接启动 nginx 后因 `SIGPIPE` 退出（launchd 记 `exited due to SIGPIPE | sent by com.skyc8266.deepsleep.helper`），新助手内存里没有这个进程，查询返回「没有这个进程」→ 应用记为意外退出（-1），旧 root nginx 仍占着 80/443，下一次启动报端口被占用。
- 修复 1：助手入口与信号安装处都 `signal(SIGPIPE, SIG_IGN)`；`UnixSocket.sendFrame` 对写 socket 设置 `SO_NOSIGPIPE`，客户端超时关闭连接不再杀死助手。
- 修复 2：`PrivilegedServerManager` 把运行中的 id/pid/可执行文件/标签以 root-only JSON 写到 `/var/run/com.skyc8266.deepsleep.privilegedservers.json`；助手重启时在 `restorePersisted()` 里用 `proc_pidpath` + `kill(pid, 0)` 校验 PID 与可执行文件，接管仍在运行的进程（`status` 继续返回运行中、`stop` 用 SIGTERM→SIGKILL）。`stop` 与 `status` 都支持接管条目（`Entry.process == nil`）。
- 测试：Debug 构建通过；SIGPIPE/接管逻辑属于 root 助手运行时，尚未在真实安装的助手上复测（需要重新安装助手并由用户实测直接监听）。

### 端口转发设置合并

- 删除全局 `DevToolsSettings.helperPortForwardEnabled` 开关（`DevToolsView` 的「使用特权助手转发 80/443 端口」一行、`DevToolsModels` 字段与编解码、`ControlDevToolsHandlers` 的 `helper_port_forward_enabled` 参数）；旧存档里残留的该键解码时忽略。
- 保留唯一入口：nginx 配置里的「端口监听方式」（`listenMode`：助手转发 / 直接监听 80/443）。`planForwarding` 的低端口转发只要求助手已安装，不再读取这个被删的全局开关。删除两条旧文案及其翻译。

### 验证

- `xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep -configuration Debug -derivedDataPath /tmp/DeepSleepFixDD CODE_SIGNING_ALLOWED=NO build`：BUILD SUCCEEDED（含 DeepSleepHelper target）。
- `bash scripts/run-all-tests.sh`：5687 项断言通过，0 个脚本失败。
- `python3 scripts/check-l10n.py`：缺译 0、占位符 0、空值 0、未真正翻译 0（多余旧 key 58，退出 0）；`python3 scripts/check-docs.py` 全部一致。
- 未验证：真实窗口里的侧边栏红点与「下载更新」按钮、实际下载更新流程（不连网自动测试只覆盖纯逻辑）；已安装的特权助手需要重新安装/更新后才能带上 SIGPIPE 与进程接管修复，直接监听 80/443 的真实启动与助手重启后的接管需要用户在真机上复测。
- 2027-01-01 将版本号升到 2.0.1（build 34），README 两份、release-notes.md（v2.0.1 - Beta）与 docs/release.md 同步，打 tag v2.0.1 发布预发布；正式版待用户实测确认。

## 2027-01-02 · 活动页、独立 CLI、软件包目录合并、SDM 与 PHP 源码编译

### 界面与 CLI

- 总览改为卡片级栅格：外层 `LazyVGrid` 按可用宽度 ≥1000 分两列，卡片内部的保持项网格按卡片宽度 ≥900 分四列（`DashboardView.swift`），避免全屏时单张卡片横向过宽。
- 侧边栏「维护」组新增「活动」页（`ActivityView.swift`）：外部活动、服务日志（开发者工具日志）、应用运行日志合在三个页签里；侧边栏「维护」组保持 4 项，旧路由 `.external` / `.log` / `.devLogs` 仍然映射到对应页签；`.devLogs` 从开发者工具子页面移除。
- 更新页底部新增赞助卡片与二维码（`DonationQRCode.swift`，地址 `https://ifdian.net/a/skyc8266`，`DS.Metric.donationQRCodeSize` 128）。
- 新增独立命令行工具 `DeepSleepCLI/`，产物 `Contents/MacOS/deepsleep`：面向人的命令 60+ 个，覆盖控制目录 288 个方法里的 178 个；`methods`、`describe`、`call` 覆盖其余全部方法。复用 `ControlProtocol` 与 `DeepSleepMCP/ControlCatalog.swift`，方法数随控制路由同步；全局选项 `--json`、`--app`、`--timeout`、`--no-launch`。

### 软件包目录与 SDM

- 根因：用户目录 `~/Library/Application Support/DeepSleep/DevTools/catalog.json` 是旧版写出的 17 种工具目录，原 `DevToolsCatalog.loadBundled()` 一旦读到用户目录就整份替代打包目录，导致新增工具无版本、无法安装。改为 `mergedEntries(user:bundled:)`：以打包目录的全部工具为准补齐缺失种类，同种优先用户刷新过的版本，用户条目空版本时回退打包条目。
- 新增 acme.sh 软件包（GitHub tag 源码包，3.1.8，CLI 工具不常驻服务）；打包目录扩到 32 种。
- 新增 `SDMDownloadService`：直连 SuperDownloadManager 后端本机 HTTP API（127.0.0.1:7958，Bearer token 来自 `api.token`），后端未运行时拉起已安装的 `sdmd`，不依赖 PATH 上的 `sdm`。`DevToolsDownloader` 默认先走 SDM，连续失败两次才回退内置下载器；SDM 结果与内置下载共用大小、SHA-256 / MD5 校验；下载任务完成后从 SDM 列表移除，失败或取消时连同文件清理。不提供使用 SDM 的开关。
- 验证：真实本机 SDM 服务下载本地 HTTP 服务上的文件，字节数一致；`scripts/test-devtools-download.swift` 53 项通过（含 SDM 优先、两次失败回退、校验失败计数、SDM 不可用直接走内置）。

### PHP

- PHP 预编译包从 static-php.dev `common` 构建切到 `bulk` 构建（含 sodium、pdo_pgsql 等；六个包的 `sizeBytes` 按 HEAD 重新写入）；`DevTools/bin/php` 改为包装脚本，固定 `-c` 指向 DeepSleep 自己的 php.ini（服务生成的配置优先，否则安装目录 `etc/php.ini`）并清空 `PHP_INI_SCAN_DIR`，不再读取宿主 `/usr/local/etc/php/php.ini`；默认 php.ini 不含 `session.sid_length` / `session.sid_bits_per_character`。
- PHP 8.5.8 增加 `sourceBuild` 目录项：从 php.net 源码编译 CLI 与 FPM。`DevPHPExtensions` 提供 18 个可选扩展（sodium、openssl、curl、mbstring、pdo_mysql、pdo_pgsql、mysqli、sqlite3、pdo_sqlite、fileinfo、bcmath、exif、ftp、pcntl、sockets、gd、zip、intl）；`DevToolsSourceBuilder` 按选择生成 configure 参数，并自动编译 zlib、OpenSSL、libsodium、Oniguruma、libcurl、libpq、libpng、libjpeg-turbo、FreeType、libzip、ICU 与 CMake（CMake 是 macOS 上构建 libjpeg-turbo/libzip 的工具）等静态依赖；系统自带头文件用于 libxml2、iconv、sqlite3；`LDFLAGS` 带 CoreFoundation / SystemConfiguration / Security 供静态 libcurl 链接。界面路线选择弹窗里提供扩展勾选，控制接口 `devtools_install` 支持 `extensions` 字符串数组。PHP 版本目录刷新时也附带 `sourceBuild` 选项。
- 补充（同一轮后续）：pdo_pgsql、gd、zip、intl 已全部纳入自定义扩展，源码编译不再有缺失项。pdo_pgsql 自动带 OpenSSL 并用 `NO_GENERATED_HEADERS=1` 只生成 libpq 所需头文件，绕开 PostgreSQL 完整构建对 bison 3 的依赖；gd 自动编译 libpng、libjpeg-turbo、FreeType（libjpeg-turbo 用 CMake 静态构建）；zip 自动编译 libzip（CommonCrypto 加密，CMake 静态构建）；intl 自动编译 ICU 78.1 静态库（`ICU_LIBS` 含 `-licuio`，`PKG_CONFIG=/usr/bin/true` 仅用于让 configure 的 ICU 版本探测选到 C++17）。`sdkPath()` 改用 `xcrun --sdk macosx --show-sdk-path`，避免默认 SDK 路径缺少 unicode 头文件。
- 验证：`scripts/test-devtools-source-php.swift` 33 项通过；`run-all-tests.sh` 5808 项断言全通过；用完整默认 18 个扩展的 configure 参数与依赖环境在 `/tmp` 实际编译出 `php` 与 `php-fpm`，18 个扩展全部 `extension_loaded` 为 true，`gd_info()` 含 PNG/JPEG/FreeType 支持，ZipArchive 可创建并读回文件，`IntlDateFormatter` 可用，PDO 驱动含 pgsql 与 mysql，`otool -L` 只剩系统库与系统框架。

### 验证与未验证

- `xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep -configuration Debug CODE_SIGNING_ALLOWED=NO build`：BUILD SUCCEEDED。
- 全量 `bash scripts/run-all-tests.sh`：5797 项断言通过，0 个脚本失败；`check-l10n.py` 缺译 0；`check-docs.py` 全部一致。
- 未验证：真实界面里活动页三个页签、PHP 扩展选择弹窗、二维码显示；PHP 源码编译走完整安装器（含 SDM 下载源码包）与 FPM 服务启动；预编译 bulk 包替换后在已安装环境里的重新安装与 `php --ini` 实际输出。测试期间 `spc doctor` 在 Homebrew 安装了 pkgconf 与 re2c（最终实现未使用 spc）。

## 2027-01-02 · nightly 更新卡在 100%

- 根因：`UpdateManager.fetch` 用 `URLSession.AsyncBytes` 逐字节循环，10 MB 包下载被逐字节 async 开销拖到数分钟；进度通过独立 `Task` 派发到主线程，下载结束切到校验或就绪后，迟到的 100% 回调把 `phase` 覆盖回 `.downloading(progress: 1.0)` 并停住。主下载地址抛 `URLError` 时原 `catch` 只捕获 `UpdateError`，备用地址不会触发。
- 改动：`fetch` 改用 `URLSessionDownloadTask` + `URLSessionDownloadDelegate` 桥接 async，下载进度由 delegate 回调；`UpdateFlow.acceptedDownloadProgress` 只接受同一版本且仍处于 downloading 阶段的进度，`applyDownloadProgress` 用它挡住迟到回调；主地址除取消外的任何错误都回退备用地址。
- 验证：真实请求 nightly.link 下载 10,541,034 字节，38.1 秒、228 次进度回调、末值 1.0；`test-update-flow` 新增 3 项；`run-all-tests.sh` 5811 项断言通过、0 脚本失败；`check-l10n.py` 缺译 0；`check-docs.py` 一致；Debug 构建成功。

## 2027-01-02 · 软件包源码编译、诊断合并与自动化升级

### 软件包目录与源码编译

- 目录从 32 种 / 142 个版本扩到 32 种 / 272 个版本；所有版本、所有种类都带 `sourceBuild` 选项，其中 229 个版本同时有预编译（或 pythonVenv）方案。`DevToolsCatalog.mergedEntries` 改为按版本取并集并补回缺失的源码方案，旧用户目录不会把版本列表缩回去。
- `DevToolsSourceBuilder.plan` 为全部 32 种软件包生成源码编译计划（Go 类用 `go build`，Rust 类用 `cargo build --release`，CMake 类用自动编译的 CMake，Node/Python/PostgreSQL/Redis/dnsmasq/Git 等走 configure/make，Bun 走 zig，pnpm 用 npm，Composer/WP-CLI/acme.sh 复制源码并生成包装脚本，PHP 走已有 plan）；依赖工具链按种类在相关性要求里列出（Go、Rust、Node.js、Python 3、Zig、PHP、.NET SDK），找不到时标未安装。
- `DevBuildCommand` 新增 `workingDirectory`，安装器执行命令时按它解析相对可执行文件与工作目录；`plan` 与 `DevToolsInstaller`/`DevToolsService`/`devtools_install` 控制接口支持 `sourceArguments` / `source_arguments` 自定义编译参数；PHP 里不带 `-` 的词自动展开为 `--enable-<名称>`。
- PHP 扩展从 18 扩到 25：新增 pgsql、soap、calendar、shmop、sysvmsg、sysvsem、sysvshm；pgsql 与 pdo_pgsql 一样自动带 libpq 与 OpenSSL，soap 使用系统 libxml2。
- UI：卸载软件包前弹 `confirmationDialog` 确认；线路/源码编译弹窗整体放进 `ScrollView`，底部按钮固定；PHP 扩展列表不再套内层限高滚动，新增「自定义编译参数」输入框。
- 测试：`test-devtools-catalog` 增加「版本总数 ≥ 200」与「每个版本都有源码编译」断言，更新 Node/MLX 方法断言；`test-devtools-source-php` 扩到 25 项；`test-devtools-catalog-refresh` 的 mlx 合并上限期望改为 4。

### 侧边栏与诊断

- 侧边栏保持每组最多 4 项：系统组加入「活动」（4 项）；维护组为「诊断与修复、备份、更新、卸载」；开发者工具子页面去掉「端口与进程」与「诊断与修复」。
- 删除 `DevPortsView` 与 `.devPorts` 枚举/路由；工具箱移除 `ToolboxTool.deviceDiagnostics`（旧持久化布局解码时自动丢弃）；新增 `DiagnosticsHubView` 分段切换设备诊断与开发者工具诊断。

### 自动化

- `RuleTrigger` 新增 batteryBelow(percent:)、lowPowerMode(enabled:)、externalDisplay(connected:)、frontmostApp(bundleIdentifier:displayName:)、cpuLoadAbove(percent:)；CPU 负载用 1 分钟 load average 除以活动核心数折算，电池电量用 IOPS 读取（无电池返回 nil、规则不成立）。
- `AutomationRule` 新增可选动作字段 actionNotify、actionSleepNow、actionOpenURL、actionScheduledCommandID、actionDevToolServiceID、actionDevToolServiceOperation（均为可选，老存档可解码）；引擎在「未满足→满足」边沿执行：发系统通知、调用 ScheduledCommand.runNow（异步启动进程，不阻塞主线程）、启动/停止 DevToolsService 安装实例、调用 SleepController.sleepNow、打开 URL/应用路径；原有邮件与智能调度动作保留。
- 规则编辑器改为菜单式条件选择并整体可滚动，动作区可勾选保持项、邮件、智能调度与一次性动作；允许只配置一次性动作而不选保持状态；新增 4 个模板（外接显示器保持常亮、低电量提醒、高负载调整优先级、接入电源阻止磁盘休眠）。弹出选服务/定时命令的下拉框在列表为空时给出提示。
- 补齐 69 条中英文案（`check-l10n.py` 缺译 0）。

### 验证与未验证

- `xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep -configuration Debug CODE_SIGNING_ALLOWED=NO build`：BUILD SUCCEEDED。
- `bash scripts/run-all-tests.sh`：5819 项断言通过，0 个脚本失败；`python3 scripts/check-l10n.py` 缺译 0、占位符 0；`python3 scripts/check-docs.py` 一致。
- 未验证：界面里卸载确认框、可滚动源码编译弹窗、诊断分段的实际点击；32 种软件包里仅 PHP 18 扩展编译做过真实完整编译，新增 7 个 PHP 扩展与其它 27 种源码 plan 未逐一真实编译（需本机工具链且耗时很长）；自动化新触发器与动作在真机上的端到端触发（系统通知、立即睡眠、服务启停、定时命令、打开链接）未逐项点击验证。
