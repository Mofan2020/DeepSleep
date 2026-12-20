# 开发记录

> 当前状态、实测证据与设计决策在本文件；v1.2.0 ~ v1.12.0 的逐版实施记录搬到了
> [notes-history.md](notes-history.md)，要查当时的取舍去那儿翻。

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

## 音频控制：不过滤自己 + 按进程分行（2026-11-16）

用户提了两件事。

### 自己的音频不给管

DeepSleep 自己就在音频图里：它跑 IOProc、建聚合设备。用户要是在列表里看到
DeepSleep 自己，拖一下滑块就把自己的声音调没了；更要命的是别的应用（播放器）
接的是那个聚合设备，DeepSleep 一调就把它们的音量也带下去。

所以 `mergeByBundleID` 直接把 `com.skyc8266.deepsleep` 和
`com.skyc8266.deepsleep.helper` 过滤掉：不列，也不给调。

过滤放在**分组之前**。放在之后过滤也行，但那样引擎会先给 DeepSleep 建出来
再拆掉，中间有一段声音是错的状态。

### 显示名要带进程名

原来的显示名是 bundleID 的最后一段，两个毛病：

1. **名字不对**。`com.skyc8266.skycmedia` 的最后一段是 `skycmedia`（小写），
   用户眼里那个 app 叫 `SkycMedia`。现在改成读 app bundle 的 Info.plist
   （CFBundleDisplayName，没有就用 CFBundleName），查不到才退回 bundleID 末段。
2. **分不出进程**。WebView 的 GPU 进程跟主进程是同一个 bundleID，合成一行
   用户根本不知道响的是哪个。

现在的格式：

- 应用自己播放 → `SkycMedia`
- 应用下的别的进程播放 → `SkycMedia/GPU`

### 分组键从 bundleID 变成 bundleID + 进程名

同 bundleID 的进程不再一律合成一行：进程名相同才合成（浏览器的多个同类型
标签页），进程名不同就分开列。

**存储键没变**：`uniqueKey` 还是 bundleID。同一个 app 的所有进程共享一份音量
设置，用户拖一次滑块整个 app 都变。变的只有 `id`（UI 用的唯一标识），加了
进程名进去，两行才分得开。

### 进程名取可执行文件名，不是 CoreAudio 的属性

`kAudioProcessPropertyName` 对 WebView 的子进程报的是**宿主 app 的名字**，
正好把要区分的信息抹掉。改用 `proc_pidpath` 取可执行文件名的最后一段 ——
那才是 "GPU"。

`NSRunningApplication.localizedName` 也不能用，理由一样。

### 拖一行要更新所有行

`updateAppVolume` 原来只更新 `firstIndex(where:)` 匹配到的那一行。现在一个 app
有几行，拖一行另一行不动，用户会以为只有一半生效了。改成遍历所有同
`uniqueKey` 的行。

### 命令行匹配

`--audio set <应用> <音量>` 认三种写法：bundleID、完整显示名（`SkycMedia/GPU`）、
只写 app 名（`SkycMedia`）。最后那个是给用户的 —— 要调 GPU 进程不必先记住带
斜杠的写法。

### 验证

- `scripts/test-audio-control.swift`：67 项全过
- 当时的变异脚本：11 种坏实现全被抓住（新增 5 条：
  不过滤自己、子进程不分行、显示名不带进程名、不查 app 显示名、命令行不认
  app 名）（该脚本 2026-11-26 随变异测试一起移出）
- `xcodebuild` 整个 App 编译通过

### 没验证的部分

- 真机上的显示效果：WebView app（SkycMedia）出声时到底显示几行、"GPU" 这个
  进程名在真机上取不取得到
- 过滤掉自己之后，DeepSleep 的 IOProc 链路还正常（自己不出声了，别人接聚合
  设备的声音会不会掉）

### 顺手修的：check-docs 负向测试的用例失效了

全量测试跑出来一条红：`check-docs 负向测试` 里有两条失败，而且是**基线就
失败**（stash 掉本轮改动重跑一样红），跟这次改动无关。

原因是那两条用例的假设过时了：workflow 早改成用 awk 从累积的
`release-notes.md` 里截出本版那一段写到 `/tmp/release-body.md`，
`body_path` 指那个临时文件。用例还在找旧的
`if [ ! -f release-notes.md ]` 那段，找不到就报「用例本身失效」。

**失效的用例等于那两条规则没守着。** 所以按现在的写法重写：

- 「直接把累积的 release-notes.md 当 body」→ `check-docs.py` 第 5 条会拦
- 「body_path 指向不存在的文件」→ 第 4 条会拦

第一条的关键词断言也调了：原来盯 "body_path"，但 `check-docs.py` 报的是
「workflow 直接把累积的 release-notes.md 当 release body」，里面没有那个
词。关键词要跟报错文案对得上，不然用例红了而拦截其实是生效的。

## NPU 使用率：macOS 没有公开这个数（2026-11-20）

### 结论

Apple Silicon 的 NPU（ANE）**有使用率，但 macOS 不把它暴露给应用**。
活动监视器在 M 系列上没有 ANE 那一栏（Intel Mac 的 T2 才有）。所以
DeepSleep 这一格如实显示「不可用」。

### 之前写错了什么

原来的代码和文案说「整棵 IORegistry 里没有 ANE 设备节点」。这是错的。
实测（macOS 27.3 / M2，Mac14,7）：

- `IOANEDevice` / `AppleANE` / `AppleANEDevice` —— 三个类名**一个都没命中**，
  但这不代表硬件不在，只是类名不叫这个
- 真正在树里的：`ANEClientHints`（属性是空的）、`H11ANEIn`（节点名 `H11ANE`，
  17 项属性）、`H1xANELoadBalancer`（节点名 `ANEDriverRoot`，11 项属性）、
  DeviceTree 里的 `ane`（compatible = `ane,t8020`）

所以「找不到节点」和「找到节点但没计数器」是两回事，界面上的说法要分开。
现在 `aneClassNames` 里列了真实的类名，找不到才报「这台机器没有 NPU 硬件」，
找到但没有使用率计数器就报「系统没有公开 NPU 使用率」。

### 查过的路，都不通

IOReport 的 `ANS2` 组一共 167 个通道，逐个看过，没有一个叫 utilization：

- `ANS2/IOP State`（9 状态：unused / Off / Sleep / Quiesce / Wait Vr /
  Vers OK / Ready / Pwr Dwn / Running）—— 电源状态机。空闲时 `Running`
  的 duty 恒为 1.0，负载下也是 1.0，量的是通电与否，不是忙碌度
- `ANS2/Power`（8 通道）—— `Duty cycle`（channel id `RTDutyCl`）的 v0 恒为 0
- `ANS2/Performance/Thread time`（32 个 ANE 固件线程：Null、Cmd、DataXfer、
  PreNand、PostNand、aspcore、SVC、IRQ …）—— duty 之和恰好 1.0000，读法是对的，
  但**空闲时在 0.16~0.5 乱跳，负载下同样乱跳**。均值对照还显示负载下
  `Null` 线程占比反而更高（0.40 → 0.70）、`Cmd` 更低（0.17 → 0.07）：
  推理交给 ANE 硬件后，固件自己的 CPU 反而闲下来。这个通道量的是
  固件 CPU 忙碌度，跟算力占用不是一回事
- `ANS2/BW Monitor`（8 个 AMC 带宽计数器：Raid Write / Raid Read /
  AES F2H / AES H2F / VLane Write / VLane Read / P0 DLink Write /
  P0 DLink Read）—— 单位是 128 KiB 一格（unit 0x0900820000000000：
  数量 9 = 数据量，刻度 cardinal 0x08 = 4 KiB 页 × IEC 指数 0x20 = 32）。
  这个**确实随 ANE 活动变化**（见下），但它是数据搬运流量，
  不是算力占用 —— 同样的算力、不同数据复用率，带宽差很远

### 唯一能测出区别的：AMC 带宽（但没采用）

用 CoreML 造了个 3x3 卷积模型（`coremlcompiler` 编出 `model.espresso.net`，
espresso 就是 ANE 编译器产物），Swift 循环推理把 ANE 打满。负载确实落在
ANE 上：`RTSlpCnt` 从 4 涨到 7、`RTWakeCnt` 从 4 涨到 5，ANE 在反复进出活跃。

AMC 带宽对照（单位：格/秒）：

| 通道 | 空闲 | 负载 |
|---|---|---|
| AES F2H | 925696 / 212992 | 10747904 / 27283456 |
| VLane Write | 575296 / 37600 | 2367520 / 1826976 |
| P0 DLink Write | 15137120 / 1500928 | 76759200 / 115034560 |
| P0 DLink Read | 0 | 1684224 / 858624 |

`P0 DLink Write` 涨了约 7.7 倍。**但没有采用**：它是流量不是占用率，
转成百分比需要一个「满载基准」，而基准随芯片代际和散热状态浮动，
报出来的数只能是估算。

### IOReport 的 API 契约（踩过的坑）

`/usr/lib/libIOReport.dylib` 没有公开头文件，签名是试出来的：

- `IOReportCopyChannelsInGroup(group, subGroup, 0, 0, 0)` —— **5 个参数**。
  传 2 个拿不到通道
- `IOReportStateGetCount` / `GetNameForIndex` / `GetResidency` / `GetCurrent` /
  `GetDutyCycle(el, index, duration)` 只吃**字典**元素。喂非字典会崩在
  `getChannelType` → `objectForKey:` 里
- `IOReportStateGetDutyCycle` 第三个参数是时长，传 0 / 1ms / 1s 结果相同；
  取 1e9 时各状态 duty 之和恰好 1.0000
- **必须** `IOReportCreateSubscription` + 两次 `IOReportCreateSamples` +
  `IOReportCreateSamplesDelta` 求差，拿到的才是 delta 通道元素。在全量通道表上
  直接调 `StateGet*` 只会返回 INT64_MIN
- 通道元素字典里的 `RawElements` 是 CFData，每 64 字节一个 `IOReportElement`：
  `provider_id` / `channel_id` / `channel_type` / `timestamp` / 4 个 uint64。
  state 格式（`report_format == 2`）时每 4 个 uint64 是一个状态的四元组：
  `state_id` / `intransitions` / `upticks` / `last_intransition`
- `LegendChannel` 里的元素**不是 CF 对象**，是裸结构体指针。用 CF API 读会
  打出乱七八糟的 type id

`powermetrics` 报的是 `ANE %u SW active residency`，但它要 root，而且靠
`IODeviceTree:/arm-io/ane%u` 这个路径 —— 本机 M2 上这个路径**不存在**
（DT 里的节点名就叫 `ane`），它在 M2 上大概率也报不出 ANE。

### 没验证的部分

- `ANS2` 这个组名在 M1 / M3 / M4 上是否一样，没在别的机型上试过
- `IOReport` 的通道表在 macOS 26 与 27 之间是否有差异，只在 27.3 上验过
- `powermetrics` 在 M2 上到底能不能报出 ANE，没法验（要 root，本机 sudo
  需要交互输入密码）

### 探针留在哪

`~/.hermes/cache/scratch/npu-probe/probe10.c` 到 `probe32.c`：IOReport 通道
枚举、duty cycle 读法、AMC 带宽对照、ANE 节点扫描。scratch 目录 24 小时
不碰会被清掉，这些是一次性验证工具，不是仓库资产。

## 2026-11-26 · 变异测试移出测试流程

变异测试（把实现改坏看测试会不会红）已从 `scripts/run-all-tests.sh` 里移出，
相关脚本一并删掉：音频控制与跨重启恢复两个变异脚本、`scripts/mutation/`
下的旧实现副本。

### 为什么移出

**维护成本高。** 变异点按字面片段替换 —— 脚本里写死一段源码片段，改源码的人
改完实现还得回来同步更新脚本。源码一改，变异脚本就哑掉，报出来的是「变异点
没找到」，看着像测试坏了，其实是量具坏了。

**收益有限。** 变异测试证明的是「测试不是摆设」，不是「需求被覆盖」。前者已经
由普通测试兜住了，后者它证明不了 —— 它只在已有的断言里做对照，需求本身漏了
它一样绿。

**在 DeepSleep 里没有第一个发现过产品 bug。** 所有产品 bug 都是普通测试或者
真机手动测发现的。变异测试拦下的全是「断言写得太松」这一类，属于测试自己的
质量问题。

### 保留的部分

普通测试全部保留：`scripts/test-*.swift` / `scripts/test-*.sh` 一行没动，
`scripts/test-external-command.swift` 这个新旧实现对照的差分测试也留着 ——
它是正常测试，跟变异测试是两回事。`scripts/run-all-tests.sh` 里的
`build_and_run "external-command"` 一行照旧跑。


## 2026-11-28 · 智能进程调度、plist 编辑器、监控洞察、多语言

### 智能进程调度

三层规则，优先级从高到低：用户规则、内置安全规则、智能调度规则。同层内
按「具体性」取胜（bundle id > 可执行路径 > 进程名），避免一条泛化的进程名
规则盖掉精确规则。

**三层之上还有一层硬边界**，不在三层里，任何规则都改不了它：`ProcessGuard`
的保护名单、系统路径前缀、`pid <= 1`。分层管的是「偏好」，硬边界管的是
「能不能碰」，两者分开写才不会让「参数可调」变成「可以把 launchd 降权」。

裁决与执行分家：`Shared/ProcessScheduling.swift` 只吃快照和规则，输出
`pid -> 目标 nice`；真正 `setpriority` 在特权助手里。助手**不信任调用方
的裁决**，收到 `pid=value` 之后用自己的快照重算一遍保护名单 —— 应用侧算错
或调用方伪造，都挡在执行点。

降权幅度按**基准值**算：基准 = 该进程第一次被调度改动前的 nice。按「当前值」
算永远不触发（自动调度每轮只降一档，怎么都比当前深不了多少），而真正要防的是
反复降权后进程几乎拿不到 CPU。基准存在 `ProcessScheduler` 里，进程退出后清掉
（pid 会复用，留着旧基准会让新进程凭空多出额度）。

批量改 nice 走 `setProcessNiceBatch`，一次往返。逐个 pid 发请求的话，每次都要
重新抓进程快照（3~5 秒），十几条就是几十秒，界面看着像卡死。

自动化可以触发一轮调度：规则从「未满足」变「满足」那个边沿上跑一次，不是
每次求值都跑。求值五秒一次，每轮都抓快照会把机器拖住；而「条件持续成立」
不等于「要反复调整」。调度总开关关着时自动化不越过它。

### Plist 编辑器

三个区一起给：结构（树）、含义（键解释）、当前值。只给其中一件都不够 ——
一个 launchd plist 展开成 XML 上百行，`KeepAlive`、`ThrottleInterval` 光看
名字猜不出行为。

编辑只到叶子节点：字符串、数字、布尔、数组元素。结构增删只开放「顶层键」，
因为深层的类型改动风险高、收益低。

写回顺序：备份到 `<原路径>.deepsleep.bak`，同目录临时文件，`rename` 原子替换，
回读校验，不一致就回滚原文件。`rename` 在同一卷内是原子的，不会留下半截文件。

改 `.app` 内的 `Info.plist` 会破坏代码签名，macOS 会拒绝启动那个 app。界面
默认只读，必须明确确认才写。这是**不可绕过**的，不是提示一下就算。

读不到的文件（`/Library/LaunchDaemons` 下 `-rw------- root`）走助手代读，路径
白名单只放 `/Library/LaunchDaemons/` 与 `/Library/LaunchAgents/`，并且先
`standardizedFileURL` 再 `resolvingSymlinksInPath`，两级都要落在白名单里，
防止 `..` 与符号链接把这条命令变成「以 root 读任意文件」。写之前助手自己再验
一遍：内容能解析成 plist 字典，launchd 作业必须有非空 `Label`；写坏了服务起
不来，而用户不会立刻发现。

### 系统监控洞察

洞察吃「历史采样 + 当前快照」，不读系统状态，给定输入给同样输出，所以判据能
单测。三类措辞分开：事实、趋势、建议。没东西可说时**不出这张卡** —— 一张永远
在的空卡会训练用户忽略它，真出问题时也不会看。

判据里两处容易写错，都有用例钉着：

- 内存泄漏看的是「有没有向下掉过」，不是「波动幅度」。单调上涨的序列波动幅度
  本身就大（40 涨到 70，幅度 30），拿幅度当判据会把真泄漏排除掉。
- 持续满载看最近十次采样里的比例，不是看当前这一秒 —— 用户打开页面的那一秒
  正好是峰值的情况很常见。

### 多语言

两条查表路，读同一张 `DeepSleep/Resources/en.lproj/Localizable.strings`：

1. SwiftUI 字面量（`Text("中文")`、`Label`、`Button`、`.navigationTitle`、
   `TextField` 占位符……）编译成 `LocalizedStringKey`，按 environment 的
   locale 查表。实测在同一二进制里改 `.environment(\.locale, …)`，渲染结果
   跟着变，所以几千处调用点一行都不用改。
2. 计算出来的字符串（`var title: String { return "…" }`、错误描述、
   三元表达式的两个分支）查不到表，走 `L10n.t` / `L10n.f`。

切换语言时 `ContentView` 上同时做两件事：`environment(\.locale)` 让字面量换表，
`.id(language)` 强制重建视图树让 `L10n.t` 重新求值（它不读 environment，
少了这一步还是旧语言的字符串）。

key 就是中文原文，带参数的写 `{0}`。不给每条起英文名，是因为几千条文案各起
一个名字就要额外维护「名字 → 原文」的对照表，而那张表迟早和代码对不上。
缺译时回落中文原文，界面上看到的是人话，不是 key。

四类字符串**不参与翻译**，理由各不相同：

- 日志（`logLine` / `appendLog` / `NSLog` / `print`）：助手与本地日志保持中文，
  排查时更好读。
- 多行字符串：邮件正文与生成的 shell 脚本，改了排版会坏。
- 枚举 rawValue：`case x = "中文"` 必须是字面量，包成函数调用编译不过。
- 四处比较型字面量（`!= "未装过"`、`hasPrefix("失败")`、`!= "正常"`）：那是
  判据不是文案，翻译后业务判断会随语言漂移。这几处在显示端单独包 `L10n.t`。

`en.lproj/Localizable.strings` 用 XML plist 而不是手写文本格式：手写要自己
处理 `\"`、`\n`、`\\`，中文引号一多就容易写出半截转义，编译能过、运行时那一条
静默查不到。

`scripts/check-l10n.py` 是这道一致性的守卫：源码里每条中文 key 都要有译文、
`{n}` 个数要对得上、不许空值、不许留源码已删除的旧 key。改了一句中文文案
而没同步译文时不会报错，只会安静地显示中文，所以只能靠比对发现。

测试脚手架跟着改了一处：`run-all-tests.sh` 里 `build_and_run` 系列现在统一
前置 `Shared/L10n.swift`。用例逐文件编译，漏了这个源文件就是二十多个
`cannot find 'L10n' in scope` 一起红。

### 代码签名换成自签名证书

原来用 ad-hoc（`-`）。ad-hoc 的 designated requirement 是 cdhash，也就是
「这个 App 是哪个 App」每次构建答案都不同。钥匙串里「本程序始终允许」这类
授权按签名身份匹配，于是每次升级，AI 保活存的 API Key 都要重新授权一次。

改用本机 ServBay 用户证书（`CN=Skyc8266`，EKU 是 Code Signing）。签出来的
requirement 是：

    identifier "com.skyc8266.deepsleep" and certificate root = H"64c6a9a9…"

bundle id 与证书指纹都不随构建变化，授权得以延续。

**这把签名放在 `scripts/sign-app.sh` 里，由 `build-release.sh` 在打包前调用，
而不是写进 Xcode 的构建设置。** Xcode 的证书校验只接受 Apple 签发或自签根的
身份，ServBay 用户 CA 的中间证书签发的叶子证书会被判成
`Signing certificate is invalid ... not valid for code signing`；同一张证书
用 `codesign --sign` 是能签的（实测签完 `--verify --strict --deep` 通过）。
所以 Xcode 继续用 ad-hoc 构建，固定身份只作用在发布产物上 —— 那把签名要解决的
问题只对「发出去的那个包」有意义，本地 Debug 不需要。

签名脚本的三条硬要求：先签内嵌的特权助手再签外层（外层封印会记录助手哈希，
反过来做立刻失效）；签完必须 `--verify --strict --deep`；校验证书 subject 与
requirement 里不含 cdhash。任何一条不过就失败退出，**不静默退回 ad-hoc** ——
静默退回的产物看起来完全正常，问题要等用户升完级才冒出来。

`CODE_SIGN_IDENTITY` 之所以不能写证书名字：登录钥匙串里有三个同名条目
（只有一个带可用私钥），写名字时 `codesign` 报 `ambiguous`。脚本按
`find-identity -v -p codesigning` 的输出取那个可用身份。

两个环境依赖的旧测试一并修了：`wol-neighbor-table` 原来靠「本机没装助手」
制造失败场景，装了助手的机器上必红，改成用 `forceHelperUnavailableForTesting`
测试钩子强制走那条分支。

**`zh-Hans.lproj` 必须是存在的空文件。** bundle 里只有 `en.lproj` 时，中文
环境下 SwiftUI 会拿 en 当兜底，界面整个变英文 —— 实测：同一个二进制，只有
en.lproj 时 zh-Hans 也渲染英文；加一个空字典的 `zh-Hans.lproj` 之后，查不到的
中文 key 回落成 key 本身（也就是原文）。这个文件的内容是空的，它的作用只是
「声明这个 app 有中文」。

**构建后 `.lproj` 里的文件不一定是自己写进去的那一版。** Xcode 的
`CopyStringsFile` 会把 `.strings` 转成 UTF-16，但 **XML 声明仍写着
`encoding="UTF-8"`**。macOS 的 `PropertyListSerialization` 与 bundle 查表按
BOM 判编码，读出来是对的（实测构建产物里 `en.lproj` 查「进程优先级」得到
`Process Priority`）；但 python 的 `plistlib` 会直接报
`encoding specified in XML declaration is incorrect`。所以：

- 校验脚本一律读**源码侧**的 `DeepSleep/Resources/*.lproj`，不读构建产物。
- 别把成对校验写成「读产物、读源码，两边比」—— 产物那侧会被这条差异卡住。
- 中文目录写成**恒等映射**而不是空文件：纯 ASCII 的空 XML 在复制时同样会被
  转成 UTF-16，凭空多出一个坏文件；带中文内容时按 UTF-8 处理，声明与实际一致。

## 2026-12-05 · 批量超分队列、chmod / 代码签名工具、更新安装流程

### 批量超分：队列与自动并发

单张超分扩成批量，加了队列。三个决定值得记：

**并发数由算法决定，不是按核数。** 神经网络超分的输出边长上限 8192，
一张的输出缓冲就是 256 MB，加上源图与 VideoToolbox 的中间缓冲，
一个任务能吃掉几百 MB —— 8 GB 机器上同时跑两个就开始换页，比串行更慢。
所以它固定 1 路。三种插值是纯 CPU 计算，按核数的一半给，封顶 4 ——
再多也挤不出更多 CPU，只会让内存里的图片缓冲互相挤。用户可以在界面上改，
改过之后就不再跟随算法；点「自动」交还给算法。

**输出文件名在排队时就定下来。** 一批图里可能有两张同名（来自不同目录）。
如果等算完再拼文件名，后一个会把前一个覆盖掉，而列表上两张都显示「已完成」，
用户拿到的是被覆盖的那张。所以入队时按完整路径查重并加 `-2`、`-3` 序号。
注意比对的是**完整路径**：不同目录的同名图本来就该各自输出，不该被序号挤开。

**取消的语义是「结果丢弃，不写盘」。** 底层计算不感知取消（CoreImage /
VideoToolbox 的调用没有中断点），所以取消一个正在跑的任务只能是「等它算完，
但不要结果」。这与单张超分页原来的取消语义一致 —— 不假装已经算完。

### chmod 工具

读权限用 `FileManager.attributesOfItem(.posixPermissions)`，写用
`setAttributes([.posixPermissions:])`，**不解析 `ls -l` 或 `stat` 的输出**：
那两个的输出格式随系统语言和版本变化，正则只在一半机器上成立，
另一半静默拿到错值。

提权只在真正需要时发生：先直接改，只有在权限不足
（`NSFileWriteNoPermissionError` / POSIX `EACCES` / `EPERM`）时才用
`osascript … with administrator privileges` 跑一次 `/bin/chmod`，
改完仍然用 `FileManager` 回读校验 —— 命令的退出码不算证据。
这样用户自己的文件（脚本、下载目录）根本不弹密码框。

撤销靠**改之前先读旧值**：每一步记成 `(路径, 旧值, 新值, 是否提权)`，
逐条改回去。旧值不读就无从撤销，而「改完再想办法恢复」在这类操作上不成立。

### 代码签名工具

验证走 Security.framework（`SecStaticCodeCheckValidityWithErrors` +
`SecCodeCopySigningInformation`），**不解析 `codesign -d` 的输出**：
签名状态、证书链、entitlements、designated requirement 都是结构化字段，
自己解析文本等于把一份已经有了的结构化数据重新降级成字符串。

签名只能用 `/usr/bin/codesign` —— 没有公开 API 能对任意 bundle 用指定身份
签名。命令输出只在失败时当错误信息给人看，签完立刻用 inspect 重新取状态，
不用退出码推断结果。

**签 .app 必须从里往外。** 外层 bundle 的封印记录了里面每个文件的哈希，
先签外层再改内层，外层立刻失效。所以顺序是「最深的先签 → 逐层向外 →
最后签 bundle 本身」，签完用 `codesign --verify --deep --strict` 收尾。
主程序**不单独签**：对它单独跑 codesign 时，codesign 发现它在 bundle 里，
会按整个外层 bundle 来签，等于外层封印提前生成，后面再签内层全废
（实测报 `nested code is modified or invalid`）。

身份列表用 `SecItemCopyMatching(kSecClassIdentity)` 拿，指纹是证书 DER 的
SHA-1（40 位十六进制）—— 用指纹而不是名字，是因为钥匙串里可能有同名条目，
写名字时 codesign 报 `ambiguous`（这条在 `sign-app.sh` 里已经踩过一次）。
`SecPolicyCreateCodeSigningPolicy` 在公开 SDK 里不存在，用
`SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil)` 建同一个策略。

### 更新安装流程：装完应用没回来

用户报的现象是「点了安装，安装成功，但界面一直显示正在安装，
不知道该做什么，建议装完自动重启」。

根因有两个，都不是界面文案的问题：

**一、提权路径下的 `open` 打不开用户看得见的地方。** 装在 /Applications
时目标目录当前用户不可写，更新器脚本是通过 `osascript … with administrator
privileges` **以 root 跑起来的**。root 没有图形会话，脚本里的
`/usr/bin/open "$TARGET"` 到不了用户眼前 —— 更新装完了，应用却没回来，
用户只能自己再点一次图标。

v1.17 试过在脚本里套 `launchctl asuser <uid> open`，**真机上仍然不行**。
系统日志里那一行是 `LAUNCH: Asking CSUI to launch 0 items`（一个都没起来），
而 stderr 被 `2>/dev/null` 吞掉，界面上只表现为「装完了但应用没回来」。

现在的做法是把「重开」从 root 上下文里整个拿出来：应用在退出前以
**普通用户身份**派生一个看门狗（`UpdateFlow.relaunchWatcherScript`），
它等应用退出、等结果文件出现（代表替换完成），然后自己 `open`。
同一用户在同一会话里 `open`，不涉及跨会话那套东西。打不开时把 `open`
的输出写进 `Application Support/DeepSleep/relaunch-error.txt`，
下次启动读出来显示 —— 静默失败正是上一次最难查的地方。

还有一条：**僵尸进程**。应用退出后到被 launchd 回收之间，PID 还在、
`kill -0` 仍然成功。看门狗只认 `kill -0` 就会白等 60 秒然后放弃，
表现又回到「说了会重开却没重开」。所以它额外看一眼 `ps -o stat=` 里的 `Z`。

**二、装完就不再有下文。** 之前 `phase` 停在 `.installing`，应用退出后就
没有然后了。现在新增 `.relaunching` 阶段：说清「哪一版即将装好、
应用会退出并自动重新打开」，同时把这句话放进横幅（关掉所有窗口也看得见）。
重启后上一轮的结果会写进结果文件，`UpdateView` 的「上一次更新」那行照旧显示。

顺带修的两处（都是守卫脚本抓出来的旧账，不是这次新写的）：

- **`应用` 的英文译文是 `Apps`。** 这个 key 在 `Components.swift`、
  `NiceView`、`PlistView`、`PowerSettingsView` 里的每一处都是「应用」按钮
  （Apply），不是「应用」这个词。英文界面下那四个按钮一直写着 Apps。
- **`CodeSignService` 里 `"Contents/MacOS/\\(name)"` 写成了字面量。**
  双反斜杠在 Swift 里是「一个反斜杠加括号」，不是插值 —— 主程序路径会变成
  字面上带 `\(name)` 的字符串，永远匹配不到真实文件，于是主程序被当成普通
  内层单独签，正好触发上面说的「外层封印提前生成」。
  `check-docs.py` 的「转义插值」那条检查抓到了它。

### 本地 Xcode 比 CI 新：本地能编过不代表 CI 能编过

v1.17.0 第一次推 tag 时 CI 编译没过：

```
CodeSignService.swift:369:27: error: cannot convert value of type
'CFError?' to type 'NSError?' in coercion
```

`(cfError as NSError?)` 在本机（Xcode 27.2 / SDK 27.2）能编过，
CI 的 macos-26 runner 上是 Xcode 26，编不过。**这不是代码写错了，
是工具链比 CI 新** —— 本地只证明「新工具链接受」，不证明「CI 那套接受」。

教训落在具体写法上：这类 CF→NS 的强制转换不要用。改成
`SecStaticCodeCheckValidity`（不带错误出参）+ `SecCopyErrorMessageString`，
两个都是十来年没变过签名的 C 接口。而且换过之后**说明反而更准**：
未签名时系统给「code object is not signed at all」，CFError 那条路给的是
笼统的「The operation couldn't be completed. (OSStatus error -67062.)」。

`SecStaticCodeCheckValidityWithErrors` 的第四个参数带「调用方负责释放」的
标注，Swift 导入成 `Unmanaged<CFError>?`；这个导入形状在两个 Xcode 版本上
不一致 —— 用不上就别用。

**tag 的处理**：这次 tag 推上去时 CI 构建就红了，一个资产都没生成，
也没有 release 建出来，所以按规矩删掉远端 tag、删本地、重新打，
指向修好之后的提交。已经发过 release 的 tag 不能这么做。

### 没验证的部分

- **chmod 的真实提权路径**：会弹系统密码框，不适合自动跑。验证的是同一段
  引号转义代码经 `do shell script` 执行成功（路径含空格、单双引号、反斜杠
  都试过），以及触发提权的错误码判断。真正点「好」那一下要人做。
- **用受信任证书签 .app**：本机 16 张身份里只有证书链不受信任的自签证书，
  测试走的是 ad-hoc 与自签两条路。真实 Developer ID 路径参数拼装相同，
  但没有实跑。
- **界面的实际观感**：新工具的排版只用 typecheck 与源码守卫验过，没有开
  窗口看。需要人眼确认布局。

## 2026-12-12 · Mini Uptime（工具箱新工具）

站点可用性监控：HTTP/TCP/Ping/DNS 四类探测、IPv4/IPv6、本机 WebUI、常驻循环。
分五阶段做（U1 模型、U2 探测与循环、U3 双栈 HTTP 服务、U4 状态页面、U5 管理页），
每阶段的记录追加在本节下面。

### U1 模型与纯规则

`DeepSleep/Core/MiniUptimeModels.swift`：探测类型、地址族、配置、校验、目标解析、
状态机、有上限的历史、重试策略、运行时聚合。整个文件不做 I/O，测试直接构造数据。

几处有意为之、改之前先看测试：

- **失败阈值与恢复阈值是两件事。** `failureThreshold` 决定什么时候报故障，
  `recoveryThreshold` 决定什么时候宣布恢复。恢复阈值大于 1 时不因为抖一次就宣布好了，
  否则下一轮又挂，用户收到的是一串来回跳的通知。
- **`pending` 不是 `down`。** 刚添加的监控第一次探测失败时，连续失败没到阈值就保持
  `pending`，不然「添加完立刻看到红」，而实际只是还没测几次。
- **阈值脏数据按 1 处理。** 配置从磁盘读回来，0 或负数不该让状态机卡在原地不动。
- **历史有上限。** `defaultCapacity = 120`，硬上限 600，超出丢最旧的；解码时也按容量
  裁一遍（旧存档可能比现在的上限长）。常驻监控一天就是几千条，不封顶一直涨内存。
- **目标解析只有一处。** IPv6 字面量的方括号在 `MiniUptimeTargetParser` 里拆掉、
  拼 URL 时加回去。三个地方各拆一遍的话，`http://[::1]:8080/health` 必有一处漏。
- **输入校验两层。** `MiniUptimeValidator` 挡明显不合法的（空白、`;`、引号、反引号），
  `MiniUptimeTargetParser.normalizedHost` 用白名单解析主机名；子进程永远只吃参数数组，
  不经过 shell。

`scripts/test-mini-uptime-models.swift`（登记为回归里的 `mini-uptime-models`）：
90 条断言，覆盖 IPv4/IPv6 配置、无效间隔、成功到故障、故障恢复、重试边界、
历史容量上限、旧存档缺字段的解码。

顺手改了 `scripts/add-l10n.py`：加 `--zh`，新增 key 同时写进 `zh-Hans.lproj`。
只有 en 表时中文环境会拿 en 当兜底、整界面变英文，两张表必须同时有这几条。

### U2 探测、循环与持久化

文件：`DeepSleep/Core/MiniUptimeService.swift`（探测 + 调度 + 服务）、
`DeepSleep/Core/MiniUptimePersistence.swift`（一个 JSON 文件）、
`scripts/test-mini-uptime-service.swift`。

**四类探测**：HTTP 走 URLSession（关缓存、关 cookie、超时按配置），
TCP 走 `NWConnection`，Ping 调 `ping` / `ping6` 子进程，DNS 调 `dig`。
子进程一律绝对路径 + 参数数组，走项目已有的 `ExternalCommand`
（临时文件收输出、超时用专用串行队列），不另写一套管道。

两个踩过的命令行坑，写进测试守住了：

- **`ping6` 的 `-W` 不是超时**。macOS 上它是「Node Information 查询」开关，
  传 `ping6 -c 1 -W 1000 ::1` 会把 `1000` 当主机名，报
  `nodename nor servname provided, or not known`。ping6 只传 `-c 1` 与主机，
  超时交给命令层 kill。IPv4 的 `ping -W` 才是毫秒超时，两者写法不同。
- **`dig` 对 NXDOMAIN 也返回退出码 0**。判据只能是「有没有答案行」，
  看退出码会把「域名不存在」记成成功。

**地址族**：字面地址直接用；写了域名又选「仅 IPv4 / 仅 IPv6」时，
先用 `getaddrinfo` 解析成对应族的字面地址再连（URLSession / NWConnection
自己解析时不做族限定，选 v6 却连上 v4 地址会让结果和用户的理解对不上）。

**重试在一轮之内**。失败按 `base × 次数` 退避，最多 5 次；
一轮只记一条历史 —— 把每次重试都记成一条会让成功率看起来比实际更差。
「这一轮到底通不通」才是历史要回答的。

**探测串行**。一轮里逐条探，不并发开连接：条数是个位数，
最坏一轮 = 条数 × 超时，行为容易解释，也不会在用户机器上突然开几十个 socket。
条数上去之后再说。

**循环生命周期**：`MiniUptimeService` 是 `@MainActor` 的 `ObservableObject`，
循环是它自己管的 `Task`，**页面关掉不停**（只有 `stop()` 和应用退出才停），
这一点与 `MonitoringView` 的页面采样刻意不同。`start()` 幂等。

**落盘**：`Data.write(options: .atomic)`（先写临时文件再换名），
读不出来时先复制一份 `*.broken-<原因>-<时间戳>` 再返回空 —— 否则第一次保存
就把用户的监控列表覆盖没了。写盘节流 10 秒，配置改动立刻写。
`DEEPSLEEP_MINIUPTIME_DIR` 可以把默认目录整体挪走，测试用它和临时目录
两层隔离，绝不碰用户真实配置。

**Info.plist 加了 ATS 例外**（`NSAllowsArbitraryLoads`）：监控要测用户自己填的
http 地址，内网设备和老站点大量没有 TLS，ATS 默认只放行 https 会让这类监控
永远失败在策略上。回环地址本身不受 ATS 限制，这条只为非回环的明文地址开。
这是本工具的功能前提，不是顺手放松安全边界。

**测试**（`mini-uptime-service`，`run-all-tests.sh` 里登记）：
本进程内起 IPv4 / IPv6 两个回环监听器，真跑 HTTP 与 TCP 探测；
真的对 `127.0.0.1` 打一次 ping；端口没人监听要失败并带原因；
重试次数与等待秒数、失败阈值、暂停与停用、历史裁到上限、落盘失败报错、
坏存档留现场副本、循环启停（重复启动不会多开一条、停止后不再有新探测），全部断言。

### U3 双栈本机 HTTP 服务

文件：`DeepSleep/Core/MiniUptimeWebServer.swift`、`scripts/test-mini-uptime-web.swift`。

两个 `NWListener`，一个绑 `127.0.0.1`、一个绑 `::1`，端口相同。端点：

| 路径 | 内容 |
| --- | --- |
| `/healthz`、`/health` | 服务自身状态：`ok/stopped`、两个栈各自绑没绑上、端口、已响应请求数 |
| `/api/status` | 监控状态 JSON：汇总计数 + 每条的名字、目标、状态、延迟、成功率、最近结果序列 |
| `/` | 状态页面（U4 落地，本阶段先回一行文本） |

**两个栈各自验证，不许降级。** 只绑 IPv4 时，浏览器在优先 IPv6 的机器上会先试
`::1`、失败、回退 —— 用户看到的是「有时打不开」。所以两个监听器都得在；
只要有一个起不来（端口被占、IPv6 回环被系统关掉），**整体失败**并把原因写进
`state.error`，界面上直接显示。悄悄只留一个栈等于把故障伪装成正常。

**只读**：只接受 `GET` / `HEAD`，其余一律 405 并带 `Allow: GET, HEAD`。
没有写入型路由，监听地址只有回环。请求头最多 8 KB，超了回 400 并断开。
用户输入（监控名、目标）只出现在响应体里，且经过 JSON 转义。

两个 Network.framework 的坑，测试与注释都留了：

- **`start(queue:)` 的队列必须是串行队列**，并发队列会让监听器在 `.failed` 里报
  `EINVAL (22)`，看起来像端口参数不对。
- **`newConnectionHandler` 必须在 `start` 之前挂上**，否则同样报 `EINVAL (22)`。

**端口冲突**用真监听器占位来测：占住 `127.0.0.1:端口` 再让服务去绑，
断言 `isRunning == false`、两个栈都没绑上、错误里点明端口被占用、不给本机地址。
另外 405 / 404 / HEAD 无正文、JSON 里名字带引号与 `\r\n` 不打断响应，都有断言。

**测试**（`mini-uptime-web`）：请求解析 6 条、路由 9 条、载荷投影 14 条、
JSON 渲染 14 条、双栈真连（IPv4 与 IPv6 各走健康检查与状态端点，外加 404/405/HEAD）、
端口冲突 5 条。

### U4 WebUI 状态页面

`/` 现在返回真正的 HTML：标题、更新时刻、四类计数（正常 / 故障 / 等待首次探测 / 已暂停）、
每条监控的卡片（名字、状态徽标、目标、延迟、间隔、成功率、最近一次、最近结果竖条）、
空状态说明、页脚（只读声明 + 本机地址）。深色模式走 `prefers-color-scheme`，
刷新用 `<meta http-equiv="refresh" content="15">`，没有 JS、没有表单、没有按钮。

三处刻意的写法：

- **页面里的固定文案先算好再插值。** 直接写在 `"""…"""` 里的话，
  `check-l10n.py` 的词法扫描会跳过整段多行字符串，那些 key 就永远轮不到「缺译」检查
  （只剩渲染测试能抓）。把 `let titleText = t("Mini Uptime 状态")` 这类语句提到
  多行字符串外面，两条守卫就都看得见了。
- **状态文字按页面语言翻，不读 `monitor.statusText`。** 那个字段跟随应用界面语言；
  浏览器语言和应用语言不一致时，英文页面会冒出一行中文。状态是枚举，
  映射到 key 再翻最稳。
- **用户填的东西一律 HTML 转义。** 监控名、目标都可能带尖括号引号。
  测试里用 `<script>alert(1)</script>` 当名字，断言页面上只剩 `&lt;script&gt;`，
  而且整页没有 `<script`。

**英文渲染是真表测的**：测试用 `PropertyListSerialization` 读源码里的
`en.lproj/Localizable.strings`，拿它当翻译器渲染英文页面，再断言页面里没有汉字。
缺一条译文就会在英文页面上冒中文 —— 这是「代码里写了新文案、表里忘了加」的唯一抓手
（`check-l10n.py` 也能查，但两条守卫查的路径不同，都留着）。

**验证**：`check-l10n.py` 缺译 0、多余 key 0；`check-docs.py` 全一致；
全量回归里 `mini-uptime-web` 93 条断言全过（含中英页面、空状态、转义）；
`xcodegen generate && xcodebuild … Debug build` 得到 `** BUILD SUCCEEDED **`。
另外把两页渲染结果写到文件，用 Python 的 `html.parser` 过了一遍标签配对：
未闭合标签 0、多余结束标签 0、`<script>` 0、`<form>` 0。

**没验证**：浏览器里的实际观感（排版、深色模式、窄窗口折行）。按项目约定不在本机
自动开窗口，这一项要人眼确认。

### U5 SwiftUI 管理页

文件：`DeepSleep/Views/MiniUptimeView.swift`（含编辑表单 `MiniUptimeEditorView` 与
通知封装 `MiniUptimeNotifier`）。

页面三块：

- **概览**：运行状态（监控中 / 已暂停 / 已停止）、上一次检查时刻、监控条数、
  写盘失败之类的内部错误；右上角「暂停监控 / 继续监控」与「添加监控」。
- **监控**：每行是一条监控 —— 名字、状态徽标、类型、启停开关、目标（选中可复制）、
  延迟 / 成功率 / 最近一次、失败原因（故障时红字）、最近 24 次结果的竖条、
  以及「立即检测 / 编辑 / 删除」。删除走项目既有的二次确认（`TlDeleteRequest`）。
- **本机 WebUI**：状态、已响应请求数、IPv4 与 IPv6 地址（复制、用默认浏览器打开）、
  启动 / 停止，以及监听失败时的原因。只剩一个栈时不显示地址 —— 那句话写在卡片里。

几条约定：

- **`body` 里没有任何 I/O。** 按钮点下去只是 `await` 服务的异步方法
  （`probeNow(id:)`），探测本身在服务的异步调用里跑；`body` 只读 `@Published` 的
  内存状态。「立即检测」运行期间按钮换成转圈并禁用，避免连点。
- **`.task` 只做幂等启动。** `service.start()` 已经在跑就什么都不做；
  页面消失**不停**循环（需求是离开页面继续监控）。WebUI 同理。
- **状态转故障的通知挂在服务回调上**（`onTransitionToDown`），只在转变那一次发一条，
  故障持续期间不重复发。通知不弹授权框（授权是应用启动时统一申请的）。
- 所有数字与文案走 `L10n`，新增 35 条英文译文（另有 11 条原本就在表里）。

**验证**：`check-l10n.py` 缺译 0、多余 key 0；`check-docs.py` 全一致；
全量回归 2916 条断言全过（含 U1~U4 的三组 Mini Uptime 用例）；
`xcodegen generate && xcodebuild … Debug build` 得到 `** BUILD SUCCEEDED **`，
编译告警 0；另外从构建产物的 `Contents/Resources/en.lproj/Localizable.strings` 里
读回了新键，确认资源真的进了包。

**没验证**：页面在真实窗口里的排版与观感（按项目约定不在本机自动开窗口）。
**接线不在本阶段**：`ContentView` / `ToolboxLayout` / `ToolboxView` 的注册由父代理统一做，
本阶段没有改那三个文件。

## 2026-12-12 · 问题导向诊断（工具箱诊断页）

在现有「设备诊断」上加「选一个症状，只看相关结论」。全量采集与判定一行没动：
聚焦层只从已有报告里挑条目，不复制采集命令、不新造阈值。

### D1 症状映射与结论聚合

文件：`DeepSleep/Core/DiagnosticFocus.swift`（`DiagnosticSymptom` /
`DiagnosticItemSelector` / `DiagnosticFocusVerdict` / `DiagnosticFocusResult` / `DiagnosticFocus`）。

八种症状对应到现有条目 id，映射写在 `DiagnosticFocus.selectors(for:)` 里，逐条注了出处
（`hw.* storage.* sw.* sec.* proc.*` 在 `Shared/DiagnosticModel.swift`，`dg.*` 在
`DeepSleep/Core/DiagnosticsExtras.swift`，`dg2.*` 在 `DeepSleep/Core/DiagnosticsExtras2.swift`）。
只有 `storage.volume` 用前缀匹配 —— 它是按卷序号生成的 id（`storage.volume.0`、
`storage.volume.1`），卷数每台机器不同。

四条定下来的规则：

- **id 必须真实存在，而且要有机制保证。** 映射写错一个字在编译期看不出来，运行时只表现为
  「这个症状永远查不到东西」。`scripts/test-diagnostic-focus.swift` 用 `#filePath` 定位仓库根，
  回读那三个源文件，抽出现实产出的 id（`id: "…"` / `unavailable("…"` /
  `unavailableItem("…"` 三种写法），再逐条核对选择器。猜一个不存在的 id 当场红。
  抽取本身也有抽查断言（`hw.memory_usage`、`proc.load`、`dg2.dns`、`storage.volume` 等），
  防止「一条都没抽到、于是全部靠空集合通过」。
- **「读不到」按值的写法判定。** 采集层与两个扩展层统一把读不到的条目写成
  `无法读取（原因）`、严重度留在 info（三处 `unavailable` 构造）。聚焦层按前缀
  `无法读取` 分出不可读条目，**它们不参与「有没有问题」的统计**：读不到的 info 表示
  「不知道」，不表示「正常」。防御性用例还挡了一种错法 —— 即便哪天不可读条目带上了
  `critical`，也不能算成问题。
- **结论四态，不拿「正常」兜底。**
  `problems(highest:criticalCount:warningCount:unreadableCount:)`（挑出来的条目里有问题，
  标题取最高严重度）、`normal(checkedCount:)`（全部可读到且都正常）、
  `incomplete(checkedCount:unreadableCount:)`（能读到的都正常，但还有读不到的 → 标题是
  「无法完整判断」）、`undetermined(reason:)`（没有相关条目，或相关条目全部读不到 →
  「无法判断」）。`isHealthy` 只有 `normal` 为真；`isConclusive` 在 `incomplete` /
  `undetermined` 为假，界面据此不许出现「正常」字样。
- **聚焦报告的摘要不复用 `DiagnosticReport.summaryText(for:)`。** 那句话零问题就写
  「共检查 N 项，全部正常」—— 而这里零问题也可能是「没查到」或「只查到一部分」。
  摘要按结论单独写（`DiagnosticFocus.summaryText`）。

其余两条：建议只从问题项取，按去掉首尾空白后的文本去重、保持首次出现顺序；
聚焦报告只做减法 —— 分组与组内顺序、条目内容（严重度 / 建议 / 详情）、生成时间全部沿用。
聚焦不改原报告。

新增 29 条文案（8 个症状名、8 句范围说明、结论与摘要的 13 条模板）。其中 `无法读取`
这四条字本身也进了译文表：它是源码里真实存在的中文字面量，`check-l10n.py` 要求进表，
而判定用的是原文前缀、不走翻译。

**验证**：`bash scripts/run-all-tests.sh` 退出码 0，断言通过 3074，脚本失败 0，
其中 `diagnostic-focus` 153 项（含用真实 id 造的目录报告：每个症状至少命中一条）；
`python3 scripts/check-docs.py` 退出码 0。

**没做的事**：不改采集层，所以「针对性排查」目前仍是一次全量采集再过滤，不节省采集时间
（计划里这条是默认答案，要省时间得单独拆选择性采集）；本阶段没有界面入口，`DiagnosticsView`
在 D3 接。

### D2 聚焦执行协调器

文件：`DeepSleep/Core/DiagnosticFocusRunner.swift`（`DiagnosticFocusReportProvider` /
`DiagnosticFocusRunOutcome` / `DiagnosticFocusRunner`）。

协调器是**无状态**的：`run(symptom:provider:)` 要一次报告、做一次聚焦、返回一种 outcome。
报告提供器是注入的协议，生产环境由页面把 `DeviceDiagnostics.collectReport()` 包一层传进来
（`DiagnosticsView.swift` 里的 `LiveDiagnosticReportProvider`）。`DiagnosticFocusRunner.swift`
故意不引用采集层 —— 一引用，测试就得把 `DeviceDiagnostics` 与它的一串依赖
（特权助手客户端、`ExternalCommand`、`ThermalMonitor`…）全部编进来。

四种互斥状态，任何一条都不允许被界面当成「正常」：

- `.completed(result)`：采到了报告并做完了聚焦。结论在 `result.verdict` 里，
  只有它可能是正常。
- `.emptyReport`：采集成功但一条都没有。这不是「机器一切正常」，是「什么都没查到」。
- `.failed(reason)`：采集失败，`reason` 已包含底层错误描述（`L10n.f("采集诊断报告失败：{0}", …)`）。
- `.cancelled`：运行被取消。`problemText` 为 nil —— 取消不该在界面上变成一条红字报错。

两条顺序上的规矩：开跑前先看 `Task.isCancelled`（已取消就不启动采集，省掉几十条命令）；
等采集回来之后再检查一次（取消掉的结果没人要）。`catch CancellationError` 归到取消，
其它错误在任务已取消时也归到取消 —— 否则用户取消会显示成「采集失败」。

`emptyReport` 与「报告有内容但没有相关条目」是两件事：后者仍是 `.completed`，
结论由 D1 给 `undetermined`（采集是好的，只是这个症状没有对应检查项）。

**验证**：`bash scripts/run-all-tests.sh` 退出码 0，断言通过 3116，脚本失败 0，
其中 `diagnostic-focus-runner` 42 项（假提供器数调用次数：一次运行 = 1 次，两次运行 = 2 次，
开跑前取消 = 0 次；抛错 / `CancellationError` / 空报告 / 只有空分组 / 无相关条目 / 部分读不到
逐条断言状态与文案）；`python3 scripts/check-docs.py` 退出码 0。

### D3 选择问题的诊断界面

文件：`DeepSleep/Views/DiagnosticsView.swift`、两份 `Localizable.strings`。

页面从上到下：原来的全量结论卡（重新检测 / 复制报告全文 / 显示正常项，一行没改）→
新的「针对性排查」卡（问题下拉、开始针对性排查、取消排查、返回全量报告）→ 正文。

- **没选结果时**正文还是全量报告，与从前完全一致。
- **有聚焦结果时**进入「聚焦模式」：正文换成筛选后的分组，底部再放一个「返回全量报告」。
  头部那张卡显示的一直是全量结论 —— 它回答的是「这台机器整体怎么样」，
  聚焦卡回答的是「你选的这个问题怎么样」，两件事不混。
- 下拉下面是所选症状的范围说明（`DiagnosticSymptom.scopeNote`），
  选「内存紧张」时能提前知道会看交换空间与进程排行。
- 运行中：按钮换成禁用、出现取消与「正在采集本机状态，并筛选相关的检查项……」。
  取消走 `Task.cancel()`，结果落成 `.cancelled`，只显示一行灰字「已取消这次排查。」。

**聚焦分组卡**（`focusedSectionCard`）与全量报告的 `sectionCard` 有两处刻意的不同：

1. **读不到项单独一组、默认展开。** 全量报告里它们混在「正常项」后面、要点开折叠才看得见。
   在聚焦模式里那是错的 —— 这几项恰恰是「没能判断」的部分，藏起来等于把
   「不知道」当成「没事」。
2. **副标题不写「全部正常」**，按「N 项需要处理 · N 项无法读取 · N 项正常」分开计数
   （为 0 的那一段不出现）。

**行本身也改了**：`DiagnosticItemRow` 新增 `isUnreadable`（默认 false，全量报告不受影响）。
读不到的行原来右侧按严重度印「正常」，现在印「无法读取」、图标换成 `questionmark.circle` ——
它旁边明明写着「无法读取（原因）」，右边却说「正常」，那种自相矛盾必须消掉。

**建议去重之后单独列一遍**：聚焦结论下面按 `result.suggestions` 列出处理建议并带条数，
原报告里同一句建议常挂在一组条目上，不列一遍会就在每一行里各出现一次。

**一次采集，两处一起刷新。** `LiveDiagnosticReportProvider` 在调用
`DeviceDiagnostics.collectReport()` 之后把报告留一份，`runFocus` 拿它同时更新 `report`
与存档。不这么做的话，聚焦用的是新报告、页面顶部与「返回全量报告」还是上一次的旧报告，
两边对不上，而且顶部会写着旧的「检测完成于」。

新增 17 条文案（卡片标题与说明、按钮、运行中、结论补充、分组副标题、空结果标题），
中英两张表同步。

**验证**：`python3 scripts/check-l10n.py` 缺译 0、占位符不匹配 0、未真正翻译 0、
多余 key 0（源码 key 2506｜译文 2575）；`python3 scripts/check-docs.py` 全部一致；
`bash scripts/run-all-tests.sh` 退出码 0（3116 项，含两个诊断聚焦用例）；
`xcodegen generate && xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep -configuration Debug build`
得到 `** BUILD SUCCEEDED **`，本阶段涉及的文件零警告
（`Shared/PlistDocument.swift:133` 那条 `Any` 非 Sendable 的 Swift 6 警告是既有的，与本阶段无关）。

**没验证**：真实窗口里的排版与观感 —— 下拉与三个按钮在同一行，窗口窄的时候会不会挤成两行
没看过；深色模式下的配色也没人眼确认。按项目约定不在本机自动开窗口，这一项要人眼过一遍。

**接线不在本阶段**：`ToolboxLayout` / `ContentView` / `ToolboxView` 一个字没动，
诊断页仍挂在原有的 `deviceDiagnostics` 入口，聚焦模式是页面内部的一个状态。

## 2026-12-12 · 图形化网络工具（工具箱新工具）

工具页分三步：N1 纯命令构造与解析 → N2 可取消的执行服务 → N3 页面。本段记录 N1。

### N1 命令构造与输出解析

文件：`DeepSleep/Core/NetworkToolCommand.swift`、`scripts/test-network-tool-command.swift`。

**这一层不启动进程。** 输入校验、executable + arguments 构造、摘要解析全是纯函数，
所以测试用固定样本，不依赖公网，也不依赖本机装的是哪个版本的工具。

- **命令**：`whois <目标>`；`dig +timeout=3 +tries=1 [@服务器] <A|AAAA|MX|TXT|NS> <域名>`；
  `ping -n -c 4 <目标>`，IPv6 字面量自动改用 `ping6`。`-n` 是不做反向解析。
- **PATH 解析**：先按环境变量 PATH 的顺序，再用 `/usr/bin:/bin:/usr/sbin:/sbin` 补齐；
  相对目录（`.`、`bin`）一律忽略 —— 那会把「当前目录下的同名文件」变成可执行对象。
  找不到命令返回 `commandNotFound`，文案说明这台机器上没有该命令。
- **校验**：域名按标签校验（单标签 ≤63、总长 ≤253，字母数字连字符下划线），
  额外拒绝以 `-` 开头的目标：不经过 shell 不代表参数安全，
  `ping -c 4 -n.example.com` 会被工具自己当成选项。DNS 服务器只接受 IP 字面量；
  DNS 查询只接受域名（对 IP 查 A 记录没有意义）。
- **摘要**：Whois 按「第一个冒号 + 键名字符集」认字段，不写死任何注册局模板；
  dig 按 ANSWER SECTION 结构解析（TTL 必须是数字、类必须是 IN/CH/HS），
  NXDOMAIN 与「没有答案」分别给一句话结论；ping 按「逗号分隔的数字 + `a/b/c/d` 四元组」
  解析统计与往返时间，统计行缺失时退回数回应行与超时行。原始输出完整保留，摘要只是附加的一层。

**为什么摘要要单独测**：解析错是静默错误。原始输出还在，界面上看不出摘要少了一行
或者状态读错了。`std-dev`（ping6 的写法）与 `stddev`（ping 的写法）、
`nan` 这种非数字的第四段，正是只有固定样本才会撞到的形状 —— 本轮测试确实抓到三处
（IPv6 往返行、超时行的 `icmp_seq` 没有等号、DNS 主机名校验放过了 IP 字面量）。

**CRLF 的坑（真机自查抓到，晚于 N3 提交）**：Swift 里 `"\r\n"` 是**一个** Character
（扩展字形簇），`split(separator: "\n")` 切不开 CRLF 文本 —— 整份 whois 输出会变成
一个字段，value 里带着后面所有行，而界面上只表现为「摘要少了一大半」。真实 whois
输出从 macOS 工具出来就是 CRLF。三个解析器现在统一先归一化换行再切行，
测试里有 whois / dig / ping 各一条 CRLF 样本。

**验证**：`bash scripts/run-all-tests.sh` 退出码 0，`network-tool-command` 142 项通过
（N1 完成时 137 项，CRLF 修正补了 5 项）；
`python3 scripts/check-docs.py` 退出码 0。中英两张表同步新增 16 条文案。

**没做**：N1 不执行任何命令，真实运行在 N2；本机工具路径（`/usr/bin/whois`、
`/usr/bin/dig`、`/sbin/ping`、`/sbin/ping6`）只由测试断言存在，页面上没有任何探针。

### N2 可取消的命令执行服务

文件：`DeepSleep/Core/ExternalCommand.swift`（扩展）、`DeepSleep/Core/NetworkToolService.swift`（新）、
`scripts/test-network-tools.swift`（新）、`scripts/test-external-command.swift`（补取消用例）。

**`ExternalCommand` 的取消**：`withTaskCancellationHandler` 在 Task 取消时
`terminate` 子进程，0.5 秒宽限后 SIGKILL。取消**不在回调里立即返回**，
而是等 `terminationHandler` 回调之后才恢复等待方 —— 所以 `run` 返回
`cancelled == true` 时进程确实已经退出，不是只把进度条藏起来。
`cancelled`、`timedOut`、`launchFailure`、退出码各是独立字段，互不覆盖。
Task 在启动前已被取消时一个进程都不起；恰好在启动瞬间取消时
`attach(process:)` 补一次 terminate。结果新增 `processIdentifier`，
测试拿它 `kill(pid, 0)` 探测进程是否真的没了（不是靠耗时推断）。

既有行为一个没动：临时文件捕获 stdout/stderr、专用串行队列做超时、
不经过 shell、`succeeded` 的语义（现在是「没超时、没取消、没启动失败」）。
`LsofService`、WOL、Mini Uptime 仍然走同一条 `run`，全量回归全部通过。

**`NetworkToolService` 的六种结局**：succeeded / cancelled / timedOut /
unavailable / launchFailed / exited。`unavailable` 是「进程根本没启动」
（校验没过或命令缺失），测试断言执行器调用次数为 0。原始输出与摘要都保留，
非零退出码也照样带回 stdout/stderr。执行器是注入的，所以参数转交、失败映射、
取消传播都能在不连网的前提下断言。

**验证**：`bash scripts/run-all-tests.sh` 退出码 0，断言通过 3325，脚本失败 0；
其中 `network-tools` 54 项、`network-tool-command` 142 项、`external-command` 29 项
（取消用例用 PID 文件 + `kill(pid, 0)` 确认子进程退出，启动前取消确认没有起进程）。
服务层用本机回环 `127.0.0.1` / `::1` 真跑 ping / ping6，并在 0.4 秒后取消
20 包的查询验证提前返回与进程退出，不连公网。`python3 scripts/check-docs.py`、
`python3 scripts/check-l10n.py` 均退出码 0（新增 5 条文案，中英同步）。

**没做**：whois / dig 的真实执行没有进自动化（会连公网），只断言参数构造与解析；
真实 whois / dig 的结果留给 N3 页面由人点一次确认。

### N3 网络工具页面

文件：`DeepSleep/Views/NetworkToolsView.swift`（新）、两份 `Localizable.strings`。

页面结构：顶部一张卡（标题、说明、Whois / DNS 查询 / Ping 三选一的分段控件）
→ 当前工具的表单卡。

- **三个工具各一份状态**：运行中、结果、校验错误互不影响，切标签不串。
- **校验在启动子进程前**：点「查询」先用 N1 的构造器校验；不通过只显示一行
  内联提示，一个 Task 都不起，正在跑的同类查询也一并停掉。
- **新查询取消同类旧查询**：每次查询带一个 runID，旧 Task 的迟到结果按 runID
  丢弃；旧子进程由 `ExternalCommand` 真正终止。取消按钮走 `Task.cancel()`。
- **结果三块**：状态行（成功 / 取消 / 超时 / 不可用 / 启动失败 / 非零退出码
  各有颜色与图标）→ 摘要（逐条字段，可选中复制）→ 原始输出（等宽、可滚动、
  可复制）。命令行本身也显示（executable + arguments），用户能看清跑了什么。
- Ping 固定 4 包；IPv6 地址（含 zone）自动用 ping6。离开页面时取消所有在跑的查询。
- 不弹窗：错误与状态都是内联文字。

**真机自查（页面之外、同一条服务链路）**：`whois example.com` 返回 IANA 记录
（`domain=EXAMPLE.COM`、`organisation=Internet Assigned Numbers Authority`）——
example.com 是 IANA 保留域名，referral 不再往下走；`whois github.com` 会跟到
Verisign，132 行、能取到 `Registrar: MarkMonitor Inc.`。`dig A example.com` 摘要为
`状态=NOERROR`、`DNS 服务器=8.8.8.8#53(8.8.8.8)`、两条 A 记录。

新增 19 条界面文案（工具名、表单占位符、状态与按钮），中英两张表同步。

**验证**：`python3 scripts/check-l10n.py` 缺译 0｜占位符 0｜空值 0｜未真正翻译 0｜
多余 0（源码 key 2544｜译文 2613）；`python3 scripts/check-docs.py` 全部一致；
`bash scripts/run-all-tests.sh` 退出码 0（断言通过 3325，含 `network-tool-command`
142 项、`network-tools` 54 项）；`xcodegen generate && xcodebuild -project DeepSleep.xcodeproj
-scheme DeepSleep -configuration Debug build` 得到 `** BUILD SUCCEEDED **`，新文件零警告。

**没验证**：真实窗口里的排版与观感 —— 三个标签切换、窄窗口下 DNS 那一行会不会挤成
两行、深色模式配色都没开窗口看过，按项目约定要人眼过一遍。页面上也没有手动点过
真实 whois / dig（自动化只测参数与解析）。

**接线不在本阶段**：`ToolboxLayout` / `ContentView` / `ToolboxView` 一个字没动，
`NetworkToolsView` 等父代理挂进工具箱。

## 2026-12-12 · 进程调度：ProBalance 式持续负载与空闲恢复

### P1 持续负载裁决

文件：`Shared/ProcessScheduling.swift`、`DeepSleep/Core/ProcessScheduler.swift`、
`scripts/test-process-scheduling.swift`。

**触发与恢复都改成连续采样。** 引擎输入不再是一组标量指标，而是
`loadHistory: [LoadObservation]`（旧的在前、最近的在后）。每条观测里的 CPU /
内存 / 负载均值是 Optional：读不到就不填 0 —— 0 在判据里就是「机器很闲」，
会把「看不见」伪装成「没有负载」。

判据（都在 `SchedulingEngine` 里，常量可读）：

- 触发：最近 `sustainedSamplesRequired = 3` 条观测全部越线才降权。单条尖峰、
  两轮越线、记录不足三条，都不动作。
- 恢复：最近 `releaseSamplesRequired = 3` 条观测里，所有**当前生效的 CPU 侧
  条件**都不成立，才把自动层改过的进程恢复到基准值。
- 恢复只看 CPU 与负载均值。nice 影响的是 CPU 调度，内存占用高不是扣着不恢复
  的理由；否则内存长期偏高的机器上，被降权的进程永远回不到基准。内存条件仍
  照常触发降权，两者互不干扰。
- 指标为 nil 时既不触发也不恢复。
- 没有数值回差（比如「阈值乘 0.9 才算释放」）：时间窗本身就是滞回，而且恢复
  永远回到基准值，不会累积偏移。数值回差只会多一个说不清来源的魔数。

**单轮预算由三层共用。** `limitProcessesPerRound` 不再只是安全层自己一份：
安全层、智能层、空闲恢复合计最多改这么多个进程。用户规则不占预算 ——
用户明确写下的规则不是「自动调度顺手做的事」。

**用户规则命中即认领。** 认领的条件是规则命中，不是「这一轮需要动作」。用户写
「nice 5 就够」而进程当前就是 5 时，安全规则不能继续把它推到 8，否则分层只是
摆设。

**空闲恢复的边界**：

- 只恢复 `automaticallyAdjustedPIDs` 里的进程（安全规则 / 智能调度改过的）。
  用户规则改过的进程不在自动恢复范围；手动「恢复被调整的进程」仍恢复全部。
- 恢复不受前台保护限制：保护的是「不要降前台应用的优先级」，恢复是把优先级
  还回去，两件事不是一回事。
- 恢复目标 = `baselines[pid]`，也就是第一次改动前的 nice，不是「当前值往回退
  一档」。
- 恢复同样走硬边界：`ProcessGuard.niceRefusalReason` 拒绝的进程（pid <= 1、
  保护名单、系统路径前缀）不会被恢复。
- 恢复也占单轮预算。
- 内存条件仍在成立时不恢复「当前内存榜首」：那个进程可能只是已经停在降幅上限，
  这一轮才没有再次被降；恢复它下一轮又会被降，来回锯齿。别的进程照常恢复。

**运行时的历史维护**（`ProcessScheduler`）：

- 每轮评估追加一条观测，最多留 9 条（引擎最多看 3 条）。
- 调度停用、以及两次评估间隔超过 `max(300 秒, 3 × 评估间隔)` 时清空历史。
  睡眠唤醒后拿几小时前的样本凑「连续」会凭空触发降权。
- 基准值只在助手回执 `applied:<pid>` 里出现时记录。旧代码给整批决定都记，
  被助手拒绝或已退出的进程也会得到一条基准，`limitLoweringDepth` 于是按一个
  并不存在的改动算额度。
- 恢复成功（回执里有 `applied:<pid>`）后清掉该 pid 的基准与自动标记。

**测试**（`scripts/test-process-scheduling.swift`，67 项断言）：

- 持续判据：单条尖峰、两轮越线、记录不足三条都不动作；三条越线才降权；
- 内存与负载均值同样按连续采样判定；
- 降幅上限仍相对基准；单轮上限在安全层与智能层之间共享；
- 用户规则压过安全规则，命中即认领；
- 空闲恢复：两轮空闲不恢复、窗口里有高值不恢复、CPU 还忙时走降权、用户规则
  认领的进程不恢复、只有自动层改过的才恢复、恢复受单轮预算约束、内存条件仍在
  时不恢复内存榜首、pid 1 的基准也恢复不了；
- 指标未知时不触发也不恢复；
- 硬边界：pid <= 1、保护名单（进程名与 bundle id）、系统路径前缀（`/usr/sbin/`
  等）、非当前用户；安全规则绕不过路径前缀。

**没做 / 未验证**：真机长跑（降权 → 空闲 → 恢复的完整回路）没跑过 —— 要真的
让一个进程吃满 CPU 再看 nice 回来，按项目约定由星手动确认。界面文案（安全规则
说明、能力对照、I/O 优先级与 CPU 亲和性不支持的解释）放在 P2。

### P2 规则说明与能力对照

文件：`DeepSleep/Views/ProcessSchedulingView.swift`、两份 `Localizable.strings`。

页面加了两张说明卡，位置在运行状态之后、用户规则之前：

- **能力对照（对齐 Process Lasso）**：七行，每行一个状态标签（可用 / 有限支持 /
  macOS 不支持）加一句原因。I/O 优先级与 CPU 亲和性标成「macOS 不支持」，只写
  原因，不给开关。每进程优先级标成「有限支持」：调整的是 nice，不是 Windows 的
  priority class，也不承诺线程级或实时优先级。
- **调度规则怎么生效**：基准值、单轮上限、恢复、助手复核四段。说明降权幅度按
  第一次改动前的 nice 算、单轮名额由安全层 / 智能层 / 自动恢复共用、手动恢复
  覆盖全部而自动恢复只碰自动层改过的进程、执行前助手用自己的快照重算保护名单。

同页文案同步改了三处，与新判据对齐：顶部说明点明这是 nice 调整而非 Windows
优先级类复制；安全规则卡副标题写「阈值是触发线，要连续 3 轮越线才动作」；
智能规则卡副标题写「触发与恢复都要求连续多轮成立」。`SafetyRule` 与
`SmartSchedulingPolicy` 的解释文本也改成带轮次参数（`{0}`）的说法，数字来自
`SchedulingEngine` 的常量，不在文案里另写一份。

新增 36 条文案，删除 8 条旧 key（被替换的说明文本）。两张表都同步。
能力对照里那条「连续 N 轮」的文案用 `{0}`、`{1}` 两个占位符而不是重复 `{0}`：
`L10n.f` 按占位符**出现次数**与参数个数比对，写两次 `{0}` 只传一个参数会让
英文查表直接回落成中文（`scripts/check-l10n.py` 只看占位符集合是否一致，抓不到
这一点）。

**没验证**：真实窗口里的排版与深色模式观感 —— 能力对照是新加的长文本卡，
窄窗口下标签与标题会不会挤成两行、七行会不会显得太长，都需要人眼过一遍；
按项目约定不在本机自动开窗口。

## 2026-12-12 · 1.18.0 发布反馈修复

1.18.0 的 prerelease 发出去后，星逐条过了界面文案与两个交互缺口，14 条一次改完。

### WebUI 端口与 IPv6 开关

原来端口写死 8787、双栈必须都绑上：端口被占时用户没有任何出路，
网络里禁用 IPv6 的机器也起不来。现在：

- 端口与 IPv6 开关存在 UserDefaults（`miniuptime.web.preferredPort` /
  `miniuptime.web.ipv6Enabled`），默认 8787 + 开 IPv6。
- `start(port:ipv6:)` 两个参数都可选：传 nil 用用户设置，传值给测试用。
  关掉 IPv6 时只绑 127.0.0.1，`ipv6Bound` 为 false，界面上的 IPv6 地址行随之消失。
- 改端口或开关后如果服务正在跑，`restart()` 自动按新设置重开。
  `restart()` 里等了 100ms 再 start：上一个启动任务可能还在 bind，
  `isStarting` 没放下时 start 会被 guard 直接挡掉，表现是「改了没反应」。
- `localAddress` 不再要求 `ipv6Bound`：IPv6 关掉时 IPv4 地址照样可用，
  原来那条 guard 会让地址行在单栈模式下整个消失。

### 文案删减

13 条都是「用户不需要看的解释」：能力对照整卡、调度规则怎么生效整卡、
各页面的副标题、快速退出的「演练一次」按钮。判断标准是**这句话有没有
帮用户做决定**——讲实现细节（POSIX nice 与 Windows 优先级类的区别）、
讲历史（为什么这样设计）、讲系统内部行为（活动监视器读同一份状态）
都不算，删。

「自动降权单次最大降权幅度」原来的说明把「单次」「最多」「反复降权」
混在一句里，改成按顺序讲：每次最多降几档 → 从基准值算 → 到上限就停。

### 洞察

补了三类判据（都进 `test-system-insights.swift`）：

- 网络高速传输：当前下载 ≥10 MB/s 或上传 ≥5 MB/s。只有当前值没有历史，
  所以措辞是事实不是趋势。
- 温度持续上升：近 10 条里后 5 条平均比前 5 条高 5°C。单次读数高不报。
- 刚开机说明：持续满载且 uptime < 300 秒时，依据里补一句「系统建索引
  与启动项也会占用 CPU」，避免把开机初期的正常负载当成问题。

`String(format:)` 里的中文模板改走 `L10n.t`：check-l10n 会把这类字面量
算成 key，不包 L10n 时英文界面仍显示中文，而守卫只查表里有没有这条。

**没验证**：真实窗口里的排版（新加的端口输入框与 IPv6 开关在窄窗口下
会不会换行）需要人眼过一遍。

## 2026-12-12 · 1.18.2 · 音频顿挫与 WebUI 系统状态

### 症状与根因：播放音频隔几秒断一下

播放中的音频每隔几秒顿一下、视频本身正常。根因是刷新循环里两处「每当条件不稳就拆掉引擎重建」的路径，每次重建都有一到几百毫秒的可听断点：

1. **pid tap 的重建判据拿数组比对象列表。** `engineNeedsRebuild` 对没有 bundleID 的 tap 比较 `objects != currentObjects`。对象列表来自 HAL 的 `kAudioHardwarePropertyProcessObjectList`，每次刷新返回的顺序不保证一致，于是每 2 秒的刷新都判「目标变了」→ 重建引擎（拆 tap 与聚合设备再建）→ 每 2 秒一次断点。修法：`mergeByBundleID` 输出 `g.objects.sorted()`，判据改成 `Set(objects) != Set(currentObjects)`。
2. **默认输出设备查一次失败就把所有引擎全拆。** `currentOutputDeviceUID()` 在 coreaudiod 忙、设备切换瞬间会返回 nil，原逻辑立刻 `teardownEngines()`，下一轮刷新又重建，同样周期断音。修法：连续 3 轮查不到才拆（`AudioControlSupport.shouldTeardownForDeviceUnavailable`），查不到的这几轮保留链路。

测试：`test-audio-control` 77 项通过，新增 9 项（对象顺序无关、集合变化、设备变化、bundleID tap 不按对象比、合并排序、顺序不同输入一致、3 轮容错）。

真机听感（长音频连续播放数分钟无断点）未验证 —— 需要用户实测。

### WebUI：实时系统状态与文案删减

- 删掉页面页脚「只读页面，数据来自这台电脑上的 Deep Sleep。」与地址行。
- 新增「系统状态」区块：CPU、内存、温度、下载、上传、负载，各取到才显示，一项都没有整段不出。数据源由应用层通过 `MiniUptimeWebServer.liveStatusSource` 注入（`SystemMetricsCollector.shared.sample` + `ThermalMonitor.shared.hottestCelsius`）；渲染器不引用系统监控类型，测试单独编译不依赖 `Shared/SystemMetrics.swift`。
- 设置页删掉「按间隔探测站点与端口…」的副标题。
- 添加监控编辑器重做：名称/类型/目标三项常驻，端口只在 TCP/HTTP 出现、路径只在 HTTP 出现；地址族、间隔、超时、重试、阈值、通知收进「高级设置」折叠区；目标字段下面按类型给一行「怎么填」的提示。

## 2026-12-16 · Mini Uptime 增强（未改版本号、未发布）

Mini Uptime 新增四项能力（版本号与 release 未动）。发布冻结：v2 升级确认结束前，不打发布 tag，也不发任何 release（含 prerelease）。

- **维护事件**：`MiniUptimeMaintenanceEvent`（标题、说明、起止时间、可选的监控范围；空范围 = 全部），
  随监控存档一起写盘（`MiniUptimeArchive.currentVersion = 2`，旧存档缺字段补空数组）。
  窗口内探测失败**不参与状态转换、不发故障通知**；历史样本标 `isMaintenance` 且失败记黄档；
  窗口结束后按真实结果继续判定。重叠时取开始时间最晚的一条；管理页可发布 / 编辑 / 删除。
- **三档色块**：`MiniUptimeSample.outcome` 在落样本时算好：成功绿；未达故障阈值的失败、
  恢复阈值未到的成功、维护窗口内的失败记黄（warning）；达到阈值判故障记红（failure）。
  旧存档没有档位时按成败补。
- **悬停详情**：WebUI 色块外层 `.bar-wrap` 带 `data-tip`，纯 CSS `:hover::after` 展示
  时间 · 状态 · 延迟 + 说明，不引入 JS；SwiftUI 色块用 `.help()` 给同样内容。
  WebUI 继续只读、无表单无脚本。
- **域名与证书有效期**：新增 `DeepSleep/Core/MiniUptimeExpiry.swift`。
  域名走 RDAP（`https://rdap.org/domain/<host>` 解析 `events` 里的 `expiration`），
  只对非 IP 主机名查；证书走一次 HTTPS 握手的 server trust challenge 取叶子证书，
  用 `SecCertificateCopyNotValidAfterDate` 取到期日，只对 HTTPS 监控查（IP 的 HTTPS 也查）。
  30 天内到期标黄、已过期标红、有效标绿、未查到灰。服务在 `tickDue` 里按需刷新，
  同一项 24 小时最多查一次；测试注入 provider，默认服务的 provider 才连网络。
- **持久化**：`MiniUptimeMonitor.expiry`、`MaintenanceEvents` 进存档，旧数据缺字段兜底；
  `expiry` 刷新失败也记 `checkedAt`，避免每轮循环反复打网络。

**验证**：`scripts/run-all-tests.sh` 全量 3531 条断言通过
（其中 mini-uptime-models 128、new mini-uptime-expiry 38、mini-uptime-service 102、
mini-uptime-web 137）；`check-l10n.py` 0 缺译 / 0 未翻译 / 0 多余；`check-docs.py` 一致；
`xcodegen generate` + `xcodebuild Debug` 得到 `** BUILD SUCCEEDED **`。
另起临时脚本真连网络验过 `https://example.com/` 与 `https://github.com/` 的 RDAP 到期日与
TLS 证书到期日（输出非空、无 error）。

**没验证**：浏览器里实际悬停 tooltip 的排版/遮挡与 SwiftUI 新卡片的视觉效果需要人眼确认。

## 2026-12-16 · DDNS 工具与工具箱分组（未改版本号、未发布）

发布冻结继续有效：v2 升级确认结束前，不打发布 tag，也不发任何 release（含 prerelease）。

### DDNS

- 新增 `DeepSleep/Core/DDNS*.swift` 与 `DeepSleep/Views/DDNSView.swift`，工具页从工具箱进入（`SidebarItem.ddns` / `ToolboxTool.ddns`），应用启动时 `AppDelegate` 调 `DDNSService.shared.start()` 跑周期循环，不依赖用户打开页面。
- 四家服务商适配器：Cloudflare（Bearer API Token）、阿里云 DNS（AccessKey ID + Secret，RPC HMAC-SHA1 签名）、DNSPod（Token ID + Token，`dnsapi.cn` 表单接口，必须看 `status.code == "1"`）、DigitalOcean（Bearer API Token）。请求与解析都在 `DDNSProviders.swift`，统一走注入的 `DDNSHTTPClient`。
- 凭据安全：API Key 只存 macOS Keychain（service `com.skyc8266.deepsleep.ddns`，account = 账户 UUID，`kSecAttrAccessibleAfterFirstUnlock`，不同步 iCloud）；`DDNSAccount` / `DDNSArchive`（`ddns.json`）不含凭据；`DDNSCredential` 的 `description` / `debugDescription` 打码；服务商错误只带 HTTP 状态与服务商返回文本，不带请求头 / 请求体。测试断言存档 JSON 不含凭据明文。
- 条目列表：`refreshRecords` 对每个账户先列区域再列每个区域的记录，聚合进 `service.records` 用 `Table` 展示；某个账户失败时保留该账户上次的条目并把错误显示在账户行下。
- 规则：`zone`（根域名）+ `name`（相对主机记录，`@` 或子域名）+ IPv4 / IPv6 开关（至少开一个）+ TTL（60–86400 秒）+ 同步间隔（30–86400 秒）；同一账户同一主机只能有一条规则。公网 IP 走 `DDNSPublicIP.swift` 多来源回退并用 `inet_pton` 校验地址族；每批规则同族 IP 只查一次。同步时列区域记录：值或 TTL 不一致就更新，不存在就创建，一致不动；失败写进规则状态（`lastError`）且 `lastCheckedAt` 照常推进（避免每 15 秒重复打失败请求），手动「立即同步」不受间隔限制。默认循环 15 秒检查一次到期规则。
- 存档 `DDNSArchive` 单独文件 `ddns.json`（环境变量 `DEEPSLEEP_DDNS_DIR` 可挪目录），原子写 + 损坏复制 `*.broken-decode-*`；只存账户元数据、规则与最近状态。
- 凭据输入框按 provider 的字段表生成（`credentialFields`），编辑时留空表示保留已保存凭据；界面文案全部走 `L10n`，中英各新增 121 条。

### 工具箱分组

- `ToolboxCategory`（系统工具 / 网络与监控 / 优化与诊断 / AI 与自动化）与 `ToolboxTool.category` 定义在 `ToolboxLayout.swift`（不 import SwiftUI，测试直接编译真实源码）。
- `ToolboxLayout.groupedRest` 只把非置顶工具按类型分组，组序固定、组内保持 `rest` 顺序（不改变用户调整过的相对顺序）；`pinnedTools` 单独一组排在页面最前。`ToolboxView` 按 `pinnedTools` + `groupedRest` 画分区标题与卡片网格；置顶 / 取消置顶 / 重置排序逻辑未改。
- `DDNS` 归入「网络与监控」；`SidebarItem.ddns` 加入从工具箱进入后的返回按钮。

**验证**：`scripts/run-all-tests.sh` 中新增 `ddns`（175 条）与 `ddns-service`（109 条）通过；`toolbox-layout` 54 条（含新增分组断言）通过；最终全量 3826 条断言、脚本失败 0（首次全量时 `cpu-accounting` 出现过一次采样窗口无占用的时序波动，单独重跑与全量重跑均通过，与本次改动无关）。`check-l10n.py` 0 缺译 / 0 占位符不匹配 / 0 未翻译 / 0 多余；`check-docs.py` 一致；`xcodegen generate` + `xcodebuild Debug` 成功。
另用 `curl` 实测三个 IPv4 公网 IP 来源（api.ipify.org / ipv4.icanhazip.com / ident.me）均返回当前公网 IP；本机当前没有可用 IPv6 出口，IPv6 来源未实测。

**没验证**：四家 DNS 服务商的真实 API 调用没有用真实凭据测过（适配器按文档形状 + mock HTTP 测请求构造与解析；真实账户行为需用户用真实 API Key 验证）；IPv6 分支持续可用性、DDNS 页面在真机窗口里的排版与 Table 滚动观感需要人眼确认。

## 2026-12-16 · 官网与证书工具（未改版本号、未发布）

发布冻结继续有效：v2 升级确认结束前，不打发布 tag，也不发任何 release（含 prerelease）。

### 官网

- 新增 `website/`：`index.html` + `styles.css` + `app.js` + `assets/icon.png`、`assets/favicon.png`。纯静态、零依赖、零构建，直接用 `file://` 打开就能看（不依赖 servbay）。
- 配色取自应用图标的深色午夜蓝（`--bg:#060a15`、`--ice:#8dcbff`、`--violet:#b9a6ff`、`--green:#6ee7a8`）。应用窗口是 HTML/CSS 画的 mockup，不是截图：换文案与配色不用重新出图，窄屏也能重排。
- JS 只做三件事：填年份、导航滚动状态、IntersectionObserver 交错入场；`prefers-reduced-motion` 时关掉动画。
- 浏览器里按 1440×1000 与 375×780 两个宽度检查过：`scrollWidth == innerWidth`（无横向溢出）、无 JS 报错、各区块位置正常，375px 下首屏排版无重叠与截断。

### 证书工具

新增文件：`DeepSleep/Core/CertificateModels.swift`、`CertificateASN1.swift`、`X509Certificate.swift`、`CertificateKeychain.swift`、`CertificatePersistence.swift`、`CertificateTrust.swift`、`CertificateService.swift`、`DeepSleep/Views/CertificateView.swift`、`scripts/test-certificates.swift`、`scripts/test-certificate-service.swift`。工具页从工具箱进入（`SidebarItem.certificates` / `ToolboxTool.certificates`，归入「系统工具」组）。

- **不依赖 openssl 命令**：自写最小 DER 编码器与解析器（`ASN1.tlv` / `DERParser` / `PEM`），X.509 v3 证书自己构造，签名与验签走 Security 框架的 `SecKey`（RSA 2048/3072/4096 + SHA-256）。
- **用途与扩展**：电邮（EKU `1.3.6.1.5.5.7.3.4`，KeyUsage digitalSignature/nonRepudiation/keyEncipherment）、文档签名（EKU `…3.36`，KU digitalSignature/nonRepudiation）、代码签名（EKU `…3.3`，KU digitalSignature）、SSL/TLS（EKU `…3.1`，KU digitalSignature/keyEncipherment）。CA 为 basicConstraints `CA:TRUE` critical + pathlen 0，KeyUsage `keyCertSign, cRLSign` critical，带 SKI / AKI；叶子带 SAN（DNS 含通配符、IPv4/IPv6、邮箱）与 KeyUsage / EKU。
- **私钥只进钥匙串**：service `com.skyc8266.deepsleep.certificate`，account = 证书 / CA 的 UUID，`kSecAttrAccessibleAfterFirstUnlock`，不同步 iCloud。JSON 存档 `certificates.json` 只存元数据（主题、序列号、SKI、有效期、续期设置、信任记录），原子写，损坏时复制 `certificates.json.broken-decode-<ts>`，超过 8MB 跳过读取。
- **信任两档**：当前用户域直接调 `SecTrustSettingsSetTrustSettings(cert, .user, nil)`；系统级（所有用户）要 root，走助手新增的 `addTrustedCertificate` / `removeTrustedCertificate`（payload 是 DER 的 base64，只传公开证书）。自动模式先试系统级，助手不可用时退回当前用户域并在界面顶部说明原因。`protocolVersion` 不升：旧助手回 unknown command，应用侧自然降级。
- **信任状态显示取并集**：非 root 进程读不到 admin 域（实测 `SecTrustSettingsCopyTrustSettings` 对未信任证书返回 `-25300`，读不到系统级设置），所以存档里另记 `trustUserDomain` / `trustAdminDomain`，显示时与系统读数取并集。代价：用户在「系统设置」里手工移除后，界面仍可能显示信任。
- **有效期与续期**：有效期 1–7300 天，续期提前 0–3650 天且必须小于有效期；叶子证书有效期不能超过签发 CA 的剩余有效期。自动续期循环在应用启动就开始跑（`AppDelegate` 调 `CertificateService.shared.start()`，5 分钟一轮），到期判定是 `notAfter - now <= 续期提前天数`；CA 续期用**原私钥**重签并把已写入的信任重新写一遍；叶子续期时长取「设置的天数」与「CA 剩余天数」的较小值。
- **导出 / 备份 / 导入**：公开证书 PEM、证书 + PKCS#8 私钥、整份备份 JSON（含全部私钥，未加密，导出时明确提示，文件权限写成 0600）。导入支持 PEM / DER 证书 + 对应私钥（PKCS#1 或 PKCS#8），或直接导入备份 JSON；导入会校验 `CA:TRUE`、issuer 与 subject 一致、私钥与证书公钥匹配，备份导入会先验证全部私钥再落盘，失败不留半截记录。
- **校验规则**：CN 必填且 ≤64 字符，组织 / 部门 ≤64 字符，国家两位字母，邮箱格式，DNS 名称（拒绝单标签，允许通配符），IP 走 `inet_pton` 归一化。
- **界面**：概览卡（一键生成 CA 并信任 / 导入 / 刷新信任状态 / 导出全部备份）、自签 CA 列表（主题、SAN、序列号、SKI、到期、续期设置、信任标签；动作有签发、续期、编辑、信任增删、导出、删除）、已签发证书列表。编辑已签发证书只能改名称、有效期与续期设置，用途与主体不变（要改主体就删了重签）。界面文案全部走 `L10n`，中英各新增 193 条。

**验证**：`scripts/test-certificates.swift` 74 项（真实 Security 密钥，不联网、不写钥匙串）与 `scripts/test-certificate-service.swift` 129 项（假引擎 + 内存钥匙串 / 存档 / 信任）通过；全量 `scripts/run-all-tests.sh` 4011 条断言通过，脚本失败 1：`keepalive-backoff` 的「冷却期过后引擎恢复发送」计时断言在满负载下波动了一次，单独重跑 18 项全过（该脚本本身要跑 4 分钟，不在本次改动范围内）；`check-l10n.py` 0 缺译 / 0 占位符不匹配 / 0 未翻译 / 0 多余；`check-docs.py` 一致；`xcodegen generate` + `xcodebuild Debug` 成功。
互操作：用 `openssl req -x509` 生成的 CA（PKCS#8 私钥）能被 `inspectAuthority` 导入，用它签的叶子证书交给 `openssl verify -CAfile ca.crt leaf.pem` 输出 `leaf.pem: OK`。

**没验证**：系统级信任写入没有在 root 下真跑过 —— 助手那两条命令只验证到编译通过，本机没有 root 授权流程；证书在 Mail / Safari / curl 里的实际信任表现没有实测；证书页在真机窗口里的排版与交互需要人眼确认。

## 2026-12-18 · 开发者工具（软件包管理器，未改版本号、未发布）

发布冻结期间完成的后端与界面第一版：由 Deep Sleep 自己下载、安装和管理 17 种本地开发工具（PostgreSQL、MySQL、Mailpit、llama.cpp、MLX、Nginx、Caddy、Apache、cloudflared、frp、PHP、Node.js、Go、.NET、Python、Redis、dnsmasq），不依赖 Homebrew。

### 组成

- `DevToolsModels.swift`：工具种类、安装方式（预编译 / 源码编译 / Python 虚拟环境）、下载线路与候选 URL、配置字段、安装记录、站点、设置与存档结构。`DevInstallOption` / `DevInstallPart` 实现 `init(from:)` 用 `decodeIfPresent` 填默认值，内置目录可以省略 `extraParts`、`binaryHint` 等键。
- `DevToolsRoutes.swift` / `DevToolsDownloader.swift`：一条逻辑资源展开为官方 / 国内镜像 / GitHub 加速多候选；`DevRouteSelector` 先测速排序，失败换线并惩罚连续失败的线路。分块下载 4 连接 × 4MB，失败退回单流；下载后校验大小与 SHA-256（或 MD5），取消时清理半成品。
- `DevToolsArchive.swift`：tar.gz / tar.xz / tar.bz2 / zip 统一解压并归一化布局（剥唯一顶层目录、可执行文件收进 `bin/`）。单文件归档单独解到临时目录再合并进包目录，避免第二个归档看到已存在的 `bin/` 跳过归一化（PHP 的 `php-fpm` 曾因此落在包根目录）。
- `DevToolsPaths.swift` / `DevToolsPersistence.swift`：全部落在 `~/Library/Application Support/DeepSleep/DevTools/`（`packages/`、`data/`、`config/`、`logs/`、`build/`、`downloads/`、`bin/`、`sites/`），测试可用 `DEEPSLEEP_DEVTOOLS_DIR` 重定向。存档 0600，损坏时备份成 `.corrupt-<时间>` 再用默认值启动。
- `DevToolsSpecs.swift` / `DevToolsLaunchPlans.swift`：每种工具的配置字段（带校验）、初始化步骤（PostgreSQL `initdb`、MySQL `--initialize-insecure`）、可执行文件查找与启动计划（参数、环境、生成的配置文件、就绪判定）。Web 服务器（Nginx / Caddy / Apache）默认 HTTP 80、HTTPS 443，生成按站点分块的虚拟主机配置；PHP 作为 FastCGI 后端挂到站点上。
- `DevToolsConfig.swift` / `DevToolsProcess.swift` / `DevToolsSupervisor.swift`：字段校验与默认值合并；子进程参数数组不经 shell、stdout/stderr 合写日志、超时先 SIGTERM 再 SIGKILL；服务监督按端口就绪判定，优雅停止、意外退出回调并标记。
- `DevToolsSourceBuilder.swift` / `DevToolsInstaller.swift`：预编译包走「下载 → 解压 → 校验可执行文件 → 保存记录」；源码编译（Nginx / Apache / Redis / dnsmasq）先构建依赖（pcre2 10.50、zlib 1.3.1、openssl 3.5.10、apr 1.7.6、apr-util 1.6.6）再 `configure && make && make install`；MLX 基于已安装的 Python 建 venv 并用清华 PyPI 镜像安装 `mlx`、`mlx-lm`，失败退回官方 PyPI。安装先落 staging，成功才移入 `packages/`。
- `DevToolsCatalog.swift` + `Resources/devtools-catalog.json`：内置 17 种工具的最新三个版本（含文件名、大小、SHA-256/MD5、官方 / 国内镜像 / GitHub 加速地址）。`xcodegen` 资源列表里已加入这份 JSON。
- `DevToolsManagedBlocks.swift`：`/etc/hosts` 与 `~/.zshrc` 的托管区块纯函数（`# >>> DeepSleep DevTools >>>` 到 `# <<< DeepSleep DevTools <<<`），以及证书 / 私钥 PEM 拆分。
- `DevToolsService.swift`：`@MainActor ObservableObject`，管安装 / 卸载 / 启停 / 重启 / 配置保存与恢复默认 / 原始配置覆盖 / 日志读取 / 端口占用查询 / 站点增删改 / 证书签发 / hosts 同步 / zsh 区块 / 安装目录软链接 / 退出停止。
- 端口 80/443：Web 服务器以普通用户监听 `外部端口 + 8000`（80→8080、443→8443），`DevToolsService` 把 `外部=内部` 规则发给特权助手；`HelperCommand.setPortForwards` 在助手侧用 NWListener 在 127.0.0.1 监听外部端口并做四层转发，TLS 由后端终结，Host / SNI 原样透传。没有助手或关闭转发时，低端口启动会提示改端口或安装助手。
- 站点：`addSite` / `updateSite` 校验域名（`DevToolPathSanitizer.isValidDomain`）与冲突，写 hosts 托管区块（需要助手；没装助手时给出 `hostsWarning`），启用 HTTPS 时通过 `CertificateService` 创建本地开发 CA（没有时自动建一个名为 DeepSleep 本地开发 CA 的 RSA 2048 CA）并签发 `tlsServer` 证书，证书与私钥写到 `config/<kind>/<version>/certs/<site id>.crt|.key`（私钥 0600）。
- 界面 `DevToolsView.swift`：侧边栏新增「开发者」分组（开发者工具 / 软件包 / 服务 / 网站）。软件包页按工具展开版本列表，每个版本按可用安装方式出按钮并显示进度与错误；服务页支持启动 / 停止 / 重启、配置弹窗（结构化字段 + 原始文件覆盖 + 恢复默认）与日志弹窗；网站页支持新建 / 编辑 / 删除 / 在浏览器打开；概览页有统计卡、警告与设置弹窗（下载线路、自定义 GitHub 前缀、zsh 区块、退出确认、80/443 转发、数据目录）。AppDelegate 退出时若有服务在运行且打开了退出确认，会先弹 NSAlert。
- 文档：`docs/architecture.md` 协议命令表加入 `setPortForwards`；中英 README 的工具栏加入开发者工具条目；新增 229 条中英文案。

### 验证

- `bash scripts/run-all-tests.sh`：4173 项通过，0 个脚本失败；其中新增 `devtools-download` 37、`devtools-archive` 30、`devtools-runtime` 39、`devtools-catalog` 38。
- `python3 scripts/check-l10n.py`：源码 key 3137、译文 3206，缺译 / 占位符 / 未翻译 / 多余均为 0；`python3 scripts/check-docs.py` 全部一致。
- `xcodegen generate && xcodebuild -configuration Debug build CODE_SIGNING_ALLOWED=NO`：BUILD SUCCEEDED。
- 真机实测（临时目录，不碰真实安装目录）：`DevToolsInstaller` 以 `chinaFirst` 策略安装 Mailpit 1.35.1（经由 gh-proxy.com 线路，28,167,805 字节）与 PHP 8.5.8（官方线路，CLI + FPM 两个归档，89,029,864 字节），`bin/mailpit version` 输出 `mailpit v1.35.1 compiled with go1.27.5 on darwin/arm64`；PHP 包内 `bin/php` 与 `bin/php-fpm` 均在位，`php-fpm` 版本输出 `PHP 8.5.8 (fpm-fcgi)`。
- 真机实测启动 / 停止：用装好的 Mailpit 生成启动计划，`DevToolsSupervisor.start` 按端口 8025 就绪返回 PID 46874，日志出现 `[http] accessible via http://127.0.0.1:8025/`；`stop` 后 `isRunning` 为 false，日志出现 `[db] got terminated signal, shutting down`。

### 未验证 / 已知边界

- Nginx、Apache、Redis、dnsmasq 的源码编译路径只做了计划生成与依赖 URL 校验，**没有真正跑过 configure / make**（Apache 需要先构建 openssl 3.5.10，耗时数分钟）。
- MLX 的 venv 安装没有实跑（需要先有已安装的 Python 检测）。
- 站点 HTTPS 的证书签发、hosts 写入、zsh 区块写入、80/443 转发都依赖特权助手，本机未在已安装新助手的条件下实测；`setPortForwards` 的转发的真实连通性也未在真机验证。
- 界面只经过编译，没有人工点击验证。
- 数据库 Web 管理（Adminer）与完整站点配置在 2026-12-19 补齐，见下节；站点目录文件浏览、日志实时跟随之外的其它 ServBay 功能留待下一批。

## 2026-12-19 · 开发者工具：完整站点配置与数据库管理（未改版本号、未发布）

### 站点模型

- `DevSite`：`protocolMode`（http / https / both）、`siteType`（staticSite / php / reverseProxy / redirect）、`httpPort` / `httpsPort`（nil 表示跟随 Web 服务器默认）、`certificateMode`（custom 用证书中心已签发的证书 / automatic 自动签发）、`certificateID`、`upstreamURL`、`redirectTarget` / `redirectStatus`、`rewriteRules`（`DevRewriteRule`：pattern、replacement、action = rewrite / redirect301 / redirect302、enabled）、`cors`（`DevCORSConfig`：mode = off / any / list、origins、methods、headers、exposeHeaders、credentials、maxAge）、`manualConfig` + `rawConfig`、`extraConfig`。
- 旧存档兼容：`init(from:)` 把 `httpsEnabled` 映射为仅 HTTPS；缺省 siteType = staticSite、protocolMode = http（httpsEnabled 时 https）、CORS off、manualConfig false。`encode(to:)` 显式实现（CodingKeys 保留旧键，合成编码找不到 `httpsEnabled` 属性）。
- HTTP 与 HTTPS 各自生成独立的 server 块（Caddy 也是两个 site block）。Caddy 同一个 server 里混用 http 地址与 TLS 会报 `server listening on [:80] is HTTP, but attempts to configure TLS connection policies`。

### 端口映射

- `DevSpecContext.portMap`：外部端口到服务器实际监听端口的映射。`planForwarding` 汇总该服务器（含所有站点的自定义端口）用到的外部端口：≥1024 直接监听；<1024 要求特权助手已安装且 `helperPortForwardEnabled`，映射到 `port + 8000` 起的空闲端口并下发 `setPortForwards`；与其它运行中的 Web 服务器重复外部端口时报 `portInUse` 并带对方名称。
- Web 服务器启动前的端口占用检查改为检查内部端口（`forwarding.portMap.values`），其它服务不变。`applyPortForwards` 在 Web 服务器启停时重新下发所有运行中服务器的转发规则。
- 站点增删改成功后同步 `/etc/hosts`；Web 服务器正在运行时自动重启以加载新配置。

### 配置生成

- Nginx：每个协议变体一个 `server` 块。静态站点 `try_files`；PHP 站点 `fastcgi_pass` + 包内 `conf/fastcgi_params`（不存在时写内联参数）+ `try_files ... /index.php?$query_string`；反代 `proxy_pass` 与 WebSocket 升级头；重定向 `return 301/302`。`rewrite` 规则按 action 用 `last` / `permanent` / `redirect`。CORS 指定来源用 http 级 `map $http_origin $deepsleep_cors_<站点 id 前八位>`（`~*` 正则）与 `add_header ... always`，`OPTIONS` 返回 204。早先的 `set` + `if` 实现在内部重写后的请求上报 “using uninitialized variable”，所以改成 map。
- Caddy：每站点每协议一个块。`tls <cert> <key>`、`@name path_regexp <name> <pattern>` + `rewrite` / `redir`（替换内容里的 `$1` 转成 `{re.<name>.<n>}`）、`root *` + `file_server`、`php_fastcgi`、`reverse_proxy`、`redir <to> <code>`；CORS 用 `header`、`header_regexp` 命名 matcher 与 `respond @deepsleep_options "" 204`。主 Caddyfile 写 `auto_https off` / `admin off`；有站点时 `import <configDir>/sites/*.caddy`，无站点时生成 `http://127.0.0.1:<port> { respond 404 }` 占位块，让三种 Web 服务器在空站点时都监听默认 HTTP 端口，就绪判定统一用 `primaryListenPort`。
- Apache：每个协议变体一个 `<VirtualHost 127.0.0.1:port>`；`Listen` 汇总所有实际端口；重写用 `RewriteEngine On` + `RewriteRule`；PHP 用 `<FilesMatch "\.php$">` + `SetHandler "proxy:fcgi://…"`；反代 `ProxyPass` / `ProxyPassReverse`；重定向 `Redirect <code> / <target>`；CORS 用 `SetEnvIf Origin` + `Header always set`。主配置额外加载 `proxy_http`、`headers`、`setenvif` 模块。
- 手动配置模式：`renderSiteFile` 直接返回 `rawConfig`（首尾空白视为空并抛 `configError`），保存校验要求非空。界面里「从可视化配置生成」按当前服务器类型与默认端口渲染一份放进编辑框。
- 站点保存校验：域名格式与重复、Web 服务器、端口范围、目录存在或创建、PHP 站点必须选已安装的 PHP、反代 / 重定向目标格式、重写正则（`NSRegularExpression`）与替换非空、CORS 指定来源非空、手动内容非空。HTTPS 自动签发时复用或创建「DeepSleep 本地开发 CA」，用 `CertificateService.issueCertificate` 签发 `tlsServer` 证书；自定义模式要求证书在证书中心存在。证书文件按站点写入 `config/<kind>/<version>/certs/<site id>.crt|.key`（私钥 0600），来自 `exportCertificatePEM(id:includePrivateKey:)`。

### 数据库管理（Adminer）

- `DevToolsAdminer.swift`：`DevAdminerSpec` 钉 Adminer 6.3.3 单文件 PHP（`adminer-6.3.3.php`，593,945 字节，SHA-256 `3ee6992bb46e04472c8f1d6e9282791a753b9db5c01182145fc763720795b24b`），走与其他软件包相同的下载层。下载后校验大小、SHA-256 与 `<?php` 文件头，落 `Adminer/index.php` + `meta.json`。`launchPlan` 用已安装的 PHP 内置服务器 `-S 127.0.0.1:<adminerPort> -t <Adminer 目录>`，就绪探测 TCP。
- `DevToolsService`：`adminerState` / `adminerVersion` / `adminerError` / `adminerInstalling`，`installAdminer` / `startAdminer` / `stopAdminer` / `adminerLoginURL`；`runningDatabases()` 列出运行中的 MySQL 与 PostgreSQL（`port`、`bind` / `listen`、MySQL 用户 root、PostgreSQL 用户 postgres；本地初始化均是免密码认证）。Adminer 有固定服务 id，意外退出更新 `adminerState`；`runningCount` 计入 Adminer，退出确认与 `stopAllForExit` 一并处理。
- Adminer 6 登录预填：MySQL 驱动参数名是 `server`（`?server=host:port`），PostgreSQL 是 `pgsql`；带 `username` 的 GET 请求会被 Adminer 回 403（避免凭据进 URL），所以登录地址只预填服务器与驱动，不预填用户名。
- 界面：侧边栏新增「数据库」分组 →「数据库管理」页，含 Adminer 卡片（状态、版本、PID、安装 / 重新下载、启动 / 停止、打开、端口）与运行中数据库列表（「在 Adminer 中登录」先启动 Adminer 再打开预填地址）。

### 验证

- `bash scripts/run-all-tests.sh`：4241 项通过，0 失败；新增 `devtools-sites` 50、`devtools-adminer` 18。
- `python3 scripts/check-l10n.py`：源码 key 3216、译文 3285，缺译 / 占位符 / 已翻译 / 多余均为 0；删除 4 条旧站点文案。`python3 scripts/check-docs.py` 全部一致。
- `xcodegen generate` + `xcodebuild ... Debug build CODE_SIGNING_ALLOWED=NO`：BUILD SUCCEEDED。
- 真机（临时目录）验证 Caddy 2.11.9：`DevToolsLaunchPlans.plan` 生成并写入 Caddyfile 与站点文件，`caddy validate` 输出 `Valid configuration`；实际启动后 curl：静态首页 200、`/old/x` 重写到 `/new/x`、白名单 Origin 回显 `Access-Control-Allow-Origin` 而非白名单无该头、重定向 302 到 `https://example.com/`、反代返回本地 18099 上游内容、HTTPS 18443 用自签证书 `--resolve` 拿到页面，SIGTERM 正常退出。
- 真机（临时目录）验证 Nginx 1.31.11（借用 ServBay 的二进制，独立 prefix 与高端口）：`nginx -t` 通过；同样六项 curl 全部通过，错误日志无 uninitialized 变量告警。
- 真机（临时目录）验证 Adminer：`DevAdminerManager.install` 从 GitHub 下载 6.3.3 并通过大小 / SHA-256 校验；用 ServBay 的 PHP 8.6 CLI 内置服务器启动，`GET /` 200（Adminer 登录页），`?server=127.0.0.1:3306` 200 且服务器栏预填，带 `username` 的 URL 为 403（Adminer 的设计）。
- 未验证：Apache 配置只用单元测试的字符串断言，没有用 httpd 实跑；80/443 特权转发仍停在代码层，未在已装新助手的条件下实测；站点编辑表单没有人工点击验证。

## 2026-12-19 · 开发者工具：安装流程实测、Apache 修复、站点文件浏览、版本目录刷新（未改版本号、未发布）

### 源码编译安装实测

- nginx 1.30.9（sourceBuild）在临时根目录下 93 秒装完，产物 6,791,038 字节，`sbin/nginx -v` 输出 `nginx version: nginx/1.30.9`；`otool -L` 无构建目录 dylib 引用。
- Apache 2.4.72（sourceBuild）在临时根目录下 236 秒装完，产物 45,892,744 字节。首次实测暴露三类只有真机才看得见的问题，均已修：
  - APR / APR-UTIL / PCRE2 之前用 `--disable-shared --enable-static` 编，Apache 的构建通过 `apr-config` 指向的 APR 自带 libtool 生成共享模块，该 libtool 在 APR 静态构建下只产出 `.a`，导致 `modules/` 里 116 个模块全变成 `mod_*.a` 没有可加载的 `.so`；`httpd -l` 只剩 core/so/http_core/prefork。改为 APR / APR-UTIL 保持默认动态构建，PCRE2 保持静态；装完后由 `DevToolsSourceBuilder.apacheRelocationCommands` 把 `libapr-1.0.dylib`、`libaprutil-1.0.dylib` 复制到安装目录 `lib/`，用 `install_name_tool` 把 httpd 与 apr-util 的依赖改成 `@loader_path`，再对这两个 dylib 与 httpd 做 ad-hoc 签名（改 Mach-O 会让原签名失效，arm64 上不重签就起不来）。
  - OpenSSL 依赖的 `./Configure` 默认仍产出 `libssl.3.dylib` / `libcrypto.3.dylib`，`mod_ssl.so` 会带着 build/deps 绝对路径去链接它们。加上 `no-shared` 后 mod_ssl 静态嵌入 OpenSSL，`otool -L` 只剩系统库。nginx 走 `--with-openssl=<源码目录>`，自身同样不含 dylib 依赖。
  - Apache 2.4.72 的 MPM 在 `--with-mpm=prefork` 下是编译进 httpd 的静态 prefork，没有 `mod_mpm_event.so`；主配置去掉硬编码的 `LoadModule mpm_event_module`。模块加载表补上 `unixd`、`authz_core`、`authz_host`、`dir`、`mime`、`log_config`、`alias`、`env`、`autoindex`，并按依赖顺序排成 `proxy` 在 `proxy_http` / `proxy_fcgi` 之前、`socache_shmcb` 在 `ssl` 之前。`mod_deflate` 与 `mod_http2` 因缺 zlib / nghttp2 依赖没有编出，生成器按文件是否存在跳过。`DevToolSpec.exposedBinaries` 补了 `bin/httpd`（Apache 二进制在 `bin/` 不在 `sbin/`）。
- 真机起 Apache：把生成器同一份模块清单与静态站点配置写入临时目录，`httpd -t` 输出 `Syntax OK` 且 19 个模块全部加载；`httpd -DFOREGROUND` 启动后 `GET /` 返回 `hello apache`（200）、不存在的路径 404、SIGTERM 优雅退出（错误日志有 `caught SIGTERM, shutting down`）。
- 源码依赖仍缺 redis / dnsmasq 的实机编译验证。

### 特权助手

- 通过旧助手（digest `2f3b1ecf…`）的 socket 发送 `updateSelf`，助手日志记录 `self-update scheduled` 并退出，launchd 拉起新进程，ping 回复表明更新流程能跑通。
- 当前本机 DeepSleep 主程序仍在运行，它会检测到助手摘要与自身内置的旧助手不一致并把助手换回旧版；因此新助手里的 `setPortForwards` 尚未在真机上实测，需要先退出正在运行的 DeepSleep 再更新助手。测试期间没有改端口转发规则。

### 站点目录文件浏览

- `DevSiteFileBrowser`：列表（文件夹优先、本地化名称排序）、读取/写入文本（2 MB 上限、NUL 判二进制）、新建文件/文件夹、重命名、`trashItem` 删除（不可用时退回删除）、导入外部文件；`resolve` 拒绝绝对路径与 `..`，已存在的路径再做 `resolvingSymlinksInPath` 并检查仍在根目录之内，列表隐藏指向外部的符号链接。
- 界面 `DevSiteFileBrowserSheet`：静态/PHP 站点行新增「文件」按钮；左侧目录列表（单击文件夹进入、点击文件在右侧编辑、右键重命名/删除），工具栏含上一级、刷新、新建文件夹、新建文件、导入文件、在 Finder 中显示；未保存时切换文件或关闭弹窗会询问。`scripts/test-devtools-files.swift` 47 项断言通过。
- 日志弹窗新增「在控制台打开」：用 `NSWorkspace.open([logURL], withApplicationAt: /System/Applications/Utilities/Console.app)` 交给系统控制台；Console.app 的 Info.plist 声明支持 `.log` 文件。文件不存在时先建空文件，打开失败退回打开日志所在目录。

### 版本目录刷新

- `DevToolsCatalogUpdater`：17 个工具各自的上游来源：Node（nodejs.org/dist/index.json + SHASUMS256.txt）、Go（go.dev/dl JSON）、Python（python-build-standalone GitHub Releases，同版本取日期最大的构建）、.NET（release-metadata releases-index.json + releases.json）、PostgreSQL（EDB 下载页版本表 + 从 build 序号 8 往下探测 `-osx-binaries.zip`，取第一个 200）、MySQL（dev.mysql.com 版本下拉框 + CDN HEAD）、Mailpit/llama.cpp/Caddy/cloudflared/frp（GitHub Releases API，资产名按模板替换版本）；PHP/nginx/Apache/Redis/dnsmasq（官方下载目录列表 + HEAD 大小，Apache 另取 `.sha256`）；MLX（PyPI JSON）。
- 刷新策略：以现有最新版为模板改写文件名与各条镜像地址，填入上游给的大小与 SHA-256；合并结果保留旧版本并按工具限制为最多 6 个；单个工具失败只记入 `failedKinds`，不动该工具原有内容。结果写到 `paths.root/catalog.json`，`DevToolsCatalog.loadBundled` 只在 `.app` 内优先读取它（测试二进制不在 .app 里，不会读到本机用户数据）。
- 真网络探针跑通全部 17 个工具（约 35 秒）。实测中修掉的问题：mailpit tag 带 `v` 导致版本号与代理地址出现 `vv1.35.x`（stripV 改为 true）；llama.cpp 上游把每个构建都标成 prerelease 导致整批被跳过（该工具允许 prerelease，仍过滤 alpha/beta/rc）；PostgreSQL 之前从 build 1 往上取，拿到旧 build，改为从 8 往下取最大可用值；Python 同一版本多天构建原先取最后一次遇到的日期，改为取最大日期并同步替换镜像 URL 里的日期；.NET 的 HEAD 返回 `Content-Length: 20` 不可信，大小留空；Go/PHP/Redis 改为每个次版本线取最新；nginx 取最新稳定版 + 最新主线版 + 上一个稳定版本线。
- 界面：软件包页搜索框旁新增「刷新版本目录」按钮与结果摘要（刷新中显示进度）；`DevToolsService` 持有可变目录并在刷新后重建安装器。`scripts/test-devtools-catalog-refresh.swift` 47 项断言通过。

### 验证

- `bash scripts/run-all-tests.sh`：4335 项通过，0 失败（含新增 devtools-files 47、devtools-catalog-refresh 47）。
- `python3 scripts/check-l10n.py`：源码 key 3272、译文 3341，缺译 / 占位符 / 已翻译 / 多余均为 0（新增 56 条）。
- `xcodegen generate` + `xcodebuild ... Debug build CODE_SIGNING_ALLOWED=NO`：BUILD SUCCEEDED。
- 未验证：redis / dnsmasq 源码编译；新助手 `setPortForwards` 真机转发；站点文件浏览弹窗、刷新按钮、控制台打开按钮没有人工点击验证；刷新后的 `catalog.json` 在真实 `.app` 启动时优先加载只做了代码路径检查。

## 2026-12-19 证书中心、开发者工具与 DDNS 扩展

### 证书中心

- 系统级信任失败 `-60007`（`The authorization was denied since no user interaction was possible.`）：`SecTrustSettingsSetTrustSettings` 写管理员域需要 authorization right `com.apple.trust-settings.admin`，只有带图形会话的进程能弹出授权框；特权助手是无 UI 的后台进程，必然被拒。`CertificateTrust` 删除 `sendHelper`，系统级信任改由应用进程直接调用 Security API（系统弹出管理员授权），移除助手的 `addTrustedCertificate` / `removeTrustedCertificate` 命令与 `HelperProtocol` 枚举项；`remove` 改用 `SecTrustSettingsRemoveTrustSettings` 并把 `errSecItemNotFound` 视为成功。
- 签发证书必须选一张有效 CA：`CertificateService.signingUnavailableReason(for:at:)` 统一返回原因（已过期 / 尚未生效 / 找不到私钥），`CertificateModels` 补「签发证书的 CA 尚未生效」校验；`CertificateView` 的 CA 卡片和列表菜单禁用不可用 CA，菜单标题显示 CA 有效期，弹窗新增「CA 有效期」字段、无可用 CA 提示和保存前校验；`signingKeyAvailable(id:)` 缓存钥匙串查询结果，`deleteAuthority` 时清缓存。
- `scripts/test-certificate-service.swift` 增加「缺私钥的 CA 不可用于签发」与「过期 CA 不可用于签发」断言。

### 开发者工具

- 源码编译修复：`DevToolsInstaller` 把源码构建目录搬到包含空格的 `staging-…` 目录后，nginx 的 `objs/Makefile` 出现 `missing separator`；改为在系统临时目录（路径不含空格）下完成 configure / make，再把产物搬入安装目录。下载入口允许 `preferredRouteURL` 贯穿预编译与源码包下载。
- 下载线路选择：`DevToolsService.downloadRoutes(kind:version:method:)` 展开候选线路，`rankedDownloadRoutes` 用 `routeSelector.rankedCandidates(probeLimit: 8)` 测速排序，第一条为推荐；`install(... preferredRouteURL:)` 把用户选择传入安装器。`DevToolsView` 的下载弹窗展示推荐线路与其他线路供选择；所选线路失败仍自动换下一条。
- 版本目录刷新：`DevToolsCatalogUpdater.refresh(current:kinds:)` 并发刷新各工具（各工具结果合并写回一次），各上游解析覆盖多版本（含预发布、不同版本线、各平台下载页）；刷新结果写入 `DevToolsCatalog.userCatalogURL()`。
- 编译依赖透明化：`DevToolsSourceBuilder.sourceRequirements(for:)` 统一列出「需用户自备」（Xcode 命令行工具，automatic=false，附 `xcode-select --install` 说明）与「安装时自动下载编译」（pcre2、zlib、openssl、apr、apr-util 等，带版本号）；`DevToolsView` 在源码编译选项下展示依赖列表与是否满足。
- PHP 配置扩充：`DevToolsCatalog` / `DevToolsConfig` 的 PHP 配置项扩充到几十项（php.ini 错误报告、上传、会话、OPcache、禁用函数、额外 ini，php-fpm 进程管理模式、子进程数、超时、请求上限、错误日志等）；`DevToolsLaunchPlans` 的 php.ini / php-fpm.conf 生成逻辑读取这些字段。
- PHP 模块管理：`DevToolsService.phpModules(for:)` 运行 `php -n -m` 读取内置模块（只读展示），并扫描安装目录 `lib/php/extensions`、`lib/php/modules` 下的 `.so` 动态扩展，开关写入配置键 `phpEnabledExtensions`（逗号分隔）。当前预编译 PHP 来自 static-php-cli，所有模块静态编译、发行包不含 `.so`，因此界面只能展示内置模块，无法停用或新增动态扩展；这是发行物本身的限制，不是界面遗漏。`DevToolsView` 配置弹窗新增「PHP 模块」区域与刷新按钮。

### DDNS

- 服务商从 4 家扩到 15 家，其中 14 家为 ddns-go 已支持的提供商（Cloudflare、阿里云 DNS、DNSPod、腾讯云 DNSPod、Porkbun、GoDaddy、NameSilo、deSEC、dynv6、ClouDNS、Vercel、NS1 Connect、Gcore、Spaceship），另有 DigitalOcean。新增 11 个适配器在 `DDNSProvidersExtraA.swift` 与 `DDNSProvidersExtraB.swift`：Porkbun、GoDaddy（v3 个人访问令牌）、NameSilo、deSEC、dynv6、Vercel、ClouDNS、NS1、Gcore、Spaceship、腾讯云 DNSPod（TC3-HMAC-SHA256 签名）。
- 凭据字段全部由 `DDNSProviderKind.credentialFields` 生成（两字段与单字段混合），凭据仍只存钥匙串；新增文案已补中英译文。
- 测试：新增 `scripts/test-ddns-extra-a.swift`（224 项断言）与 `scripts/test-ddns-extra-b.swift`（182 项断言），均使用假 HTTP 客户端断言请求方法、URL、鉴权头、请求体与响应解析，不访问真实网络。
- 未验证：11 家新服务商均未用真实账号调用真实 API；GoDaddy 的 zone 列表接口与 Vercel / dynv6 / Spaceship 的域名列表端点按官方文档形状实现，需要真实凭据确认；DDNS 规则实际同步只在本地假 HTTP 上测试过。

### 证书导出 ZIP 与代码签名

- 证书中心导出不再区分「公开」与「含私钥」：CA 与证书各自只有一个导出菜单项，导出为单个 ZIP（`private-key.pem`、`ca.pem`，证书另加 `cert.pem`；CA 导出不放重复的 `cert.pem`）。ZIP 由 `CertificateZipWriter` 在应用内生成（store 不压缩，0600 权限），不依赖外部命令；`CertificateService.exportAuthorityZip(id:)` / `exportCertificateZip(id:)` 新增，原 PEM 导出函数保留给站点 PHP 等处使用。
- 代码签名：使用证书中心导出的 CN=Skyc8266 代码签名证书（issuer `Deep Sleep Local CA`，私钥仅在本机钥匙串/GitHub Secrets，不写入仓库）。`scripts/sign-app.sh` 先签 `Contents/Library/PrivilegedHelperTools/deepsleep-helper` 再签应用本体，逐个抽取签名证书核对 CN=Skyc8266 且 designated requirement 不含 cdhash；删除 ad-hoc 退回（`DEEPSLEEP_ALLOW_ADHOC` 不再生效）；支持 `--verify` 只校验与 `DEEPSLEEP_SIGN_KEYCHAIN` 指定临时钥匙串。
- Local build 实测：用临时钥匙串导入 p12（含签发 CA），给 CA 与叶子证书写入临时信任后签名，应用与助手证书 subject 均为 `CN=Skyc8266`，designated requirement 均为 `identifier ... and certificate root = H"705084405c10836125eea636e22147a8a616712f"`；`sign-app.sh --verify` 对解压后的 app 通过，对内嵌助手被替换成 ad-hoc 的副本失败（负向验证）。
- GitHub Actions：`release.yml` 构建前从 secrets `DEEPSLEEP_CODESIGN_P12_BASE64`（含 leaf、private key、CA 的 p12 base64）与 `DEEPSLEEP_CODESIGN_P12_PASSWORD` 导入临时钥匙串并把该钥匙串加入用户搜索列表；runner 没有可交互 GUI 授权会话，用户域信任会卡在 SecurityAgent，因此用 `sudo security add-trusted-cert -d` 把 CA 与叶子证书写入系统钥匙串信任，再调用 `build-release.sh`；缺少 secrets 或导入后找不到身份直接失败；产物上传前和解压 zip 后各跑一次 `sign-app.sh --verify`，publish job 也先 verify 再建 Release。临时钥匙串、系统信任与 p12 在构建结束的 `always()` 步骤删除。
- CI 实测：run `50455891871`（head `a4cd590`）build 成功，下载 artifact 解压后 `sign-app.sh --verify` 通过（应用与助手均为 `CN=Skyc8266`，requirement 的 certificate root 哈希同上）；`DeepSleep.zip` SHA-256 `ea4c159ac2e0bf741526f272694cd5101d6777b416552ce44834a3a0c5ac2c9b`，与 `.sha256` 一致。
- 注意：该证书有效期为 2026-12-19 至 2027-12-19；designated requirement 绑定 CA 根指纹，CA 不变时续期叶子证书不会改变 requirement。现有钥匙串条目的 ACL 绑定旧 ServBay 证书身份，切换到本证书后第一次访问可能还要授权一次，之后同一 CA 下的新版本不再因重建改变身份。

### 站点端口、自动证书 CA 与常见重写规则

- nginx 配置 80/443 时启动被 8080 占用挡住：80 会映射到 80+8000=8080 交给助手转发，`planForwarding` 原来只检查候选端口是否在本次或其它转发规则里，不检查系统里已被占用的端口；本机 `xerj` 正监听 127.0.0.1:8080，于是启动前端口检查报 8080 被占用。新增 `DevToolsPortPlanner.internalPort` 并把 `planForwarding` 改为异步：候选端口被其它程序或其它运行中的 Web 服务器内部端口占用时顺延到下一个空闲端口（80 会落到 8081 等），不再因为 8080 被占而阻止 80 启动；`test-devtools-sites.swift` 补 7 条分配断言。
- 站点自动签发证书可选择 CA：`DevSite.certificateCAID`（nil 表示自动选择第一张可用 CA）持久化到存档；`devtools-sites` 编辑弹窗在「自动签发自签名证书」下新增「签发 CA」下拉框（只列有效期内的 CA）；保存时校验所选 CA 存在且可签发，切换 CA 或域名时重新签发；`ensureTLSCertificate(domain:caID:)` 按指定 CA 签发，找不到可用 CA 时才创建默认本地开发 CA。
- 重写规则改成选择内置规则文件（`DevRewriteRuleFiles.builtIn`，`DevSite.rewriteRuleFileID`，共 15 个：default-php、wordpress、discuz、thinkphp、laravel、typecho、dedecms、zblogphp、empirecms、phpcms、ecshop、joomla、drupal、opencart、pbootcms），站点编辑弹窗「重写规则（Rewrite）」是下拉选择，保存时按规则文件展开到 `rewriteRules`；旧站点的自定义 `rewriteRules` 保留兼容，选中规则文件后替换。
- nginx 端口监听方式可在配置里选择 `helperForward`（默认，助手转发 80/443）或 `direct`（直接监听）：直接模式给 nginx 配置加 `user <当前用户> staff;`，端口映射为恒等（80→80、443→443），低端口由特权助手以 root 启动 nginx 绑定；助手新增 `startPrivilegedServer` / `stopPrivilegedServer` / `queryPrivilegedServer`，只允许启动调用方 DevTools 目录内的 nginx/httpd/caddy，参数路径也必须位于该目录且解析符号链接后再检查目录边界；应用侧 `DevToolsSupervisor` 通过注入的 privileged 闭包管理远程进程并每秒查询状态，意外退出走原有回调；`DevToolsService` 记录 `directWebPorts` 防止与其它直接监听或助手转发端口冲突。直接监听的实际 root 启动尚未实机验证（需要管理员安装或更新助手）；已验证配置生成、端口映射与监督器的注入假助手路径。
- nginx 主配置里的路径没有统一加引号：`error_log`、`pid`、`access_log`、`include` 与 PHP 站点的 `fastcgi_params` include 直接拼路径，而 macOS 默认路径 `~/Library/Application Support/DeepSleep/DevTools/...` 带空格，nginx 会把一个路径拆成两个参数直接启动失败；改用现有 `nginxQuote` 加引号。用真实 nginx 1.30.9 对生成的直接监听配置跑 `nginx -t`：语法通过，普通用户绑定 80 报 `Permission denied`（说明 root 助手直接监听路径成立）；另用 `PrivilegedServerManager` 探针验证：拒绝目录外可执行文件与参数路径，启动 18081 端口的 nginx 成功、`status` 返回运行中、`stop` 后优雅退出码 0。
- 测试：`devtools-sites` 增至 76 项（新增端口分配、直接监听站点端口、带空格路径的 nginx 主配置与 include、CA 持久化、规则文件与正则断言），`devtools-runtime` 增至 48 项（注入假助手验证特权进程启动、停止与意外退出）；全量 4789 项通过。

### 验证

- `bash scripts/run-all-tests.sh`：4789 项通过，0 失败（含证书导出 ZIP、端口分配、规则文件、直接监听配置、带空格路径与特权进程管理断言）。
- `python3 scripts/check-l10n.py`：缺译 / 占位符不匹配 / 空值 / 未真正翻译 / 多余旧 key 均为 0。
- `python3 scripts/check-docs.py`：全部一致。
- `xcodebuild ... Debug build CODE_SIGNING_ALLOWED=NO`：BUILD SUCCEEDED。
- 本地 Release 构建与 CI artifact 均通过 `scripts/sign-app.sh --verify`（应用与助手固定签名）；`zipfile` 验证导出 ZIP 的 CRC 与条目（`private-key.pem`、`ca.pem`）。
- 未验证：系统级信任管理员授权弹窗（需真机点击授权）、证书签发新 CA 选择流程的界面点击、PHP 动态模块开关（当前发行包无 `.so` 可测）、11 家新 DDNS 服务商的真实 API。

### 备份中心与数据库启动修复（2026-12-19）

#### 备份中心

- 新增侧边栏「维护」组的「备份」页（`BackupView.swift`，`SidebarItem.backup`），提供手动备份、导入 / 导出、恢复与备份记录列表。备份目录在 `~/Library/Application Support/DeepSleep/Backups`，设置存同目录 `settings.json`。
- 可备份内容分七类（`BackupCategory`）：应用设置（两份 Preferences plist 与本应用的 LaunchAgent，如开机自启）、应用数据（支持目录顶层文件，排除 `DevTools`、`Backups`、`certificates.json`）、证书中心（`CertificateService.exportBackup()` 的含私钥 JSON）、开发者工具配置（`devtools.json` 与 `config/`）、网站文件（`DevTools/sites`）、数据库数据（`DevTools/data`）、已安装软件包（`DevTools/packages`，体积大，默认不勾选，其余六类默认勾选）。
- 备份文件是标准 ZIP（`/usr/bin/ditto -c -k --sequesterRsrc --norsrc`），根目录 `manifest.json` 记录格式标识 `deepsleep-backup`、版本、创建时间、应用版本、分类、文件数与总字节；分类内容放在 `categories/<rawValue>/`。备份 ZIP 权限设为 0600。同目录写一份 `.zip.json` 附属清单避免列表时解压。读取清单用 `/usr/bin/unzip -p archive manifest.json`；导入时校验格式标识与版本并拒绝非本应用归档。
- 定时备份：`BackupSettings.scheduleEnabled`、`frequency`（每天 / 每周）、`weekday`（1=周日）、`hour`、`minute`；`BackupSchedule.nextDate` 计算严格晚于当前时刻的下一次；`BackupService` 的 `Timer` 每 30 秒检查，到点调用 `createBackup` 并排定下一次。应用未运行时的计划不补跑。
- 自动清理：`BackupRetention.trim(in:keep:)` 按清单创建时间倒序保留最新 N 份，删除更早的 ZIP 与附属清单；保留份数下限 1。开启自动清理时每次备份后执行，修改份数时立即执行。
- 导出把 ZIP 复制到 `NSSavePanel` 选定的位置（同样 0600）；导入把 ZIP 复制进备份目录并写附属清单，支持本地已有备份的导出文件与外部导入文件。恢复前会再次校验归档，解压到临时目录后用 `BackupRestore.apply` 写回：应用设置走 `UserDefaults.setPersistentDomain` 写回应用域名与音频 suite，并把 `launchAgents/` 写回 `~/Library/LaunchAgents`（需要重启应用 / 重新登录生效）；应用数据写回支持目录顶层文件；开发者工具配置 / 网站文件 / 数据库数据 / 软件包按整目录替换（先复制到目标同目录临时项再 `replaceItemAt`，避免半写状态）；证书中心调用 `CertificateService.importBackup(data:)` 合并进钥匙串。恢复内容包含开发者工具分类时先调用 `DevToolsService.stopAllForExit()` 并提示按需重新启动服务。
- 备份数据库数据时会通过注入闭包暂停运行中的 PostgreSQL、MySQL、Redis 服务并在备份结束后恢复（失败路径也恢复）；恢复开发者工具分类前调用停止全部开发者工具服务的钩子，不自动重启；证书导出失败、空选择等不会留下半截 ZIP 或卡在工作状态。
- 应用侧接线在 `BackupService+App.swift`：`BackupCenter.shared` 注入 `DevToolsService.shared`、`CertificateService.shared` 与 `UserDefaults` 恢复钩子；测试直接构造 `BackupService` 注入假闭包，不碰真实钥匙串和用户服务。
- 测试：`backup-core` 73 项（设置默认值与持久化、每日/每周定时计算、含空格路径快照与 ZIP、LaunchAgent 收集与恢复、清单读取、分类内容、恢复覆盖与旧文件清理、无效归档拦截、自动清理）；`backup-service` 62 项（设置写入与重载、手动备份暂停/恢复数据库、0600 权限、导出/导入/删除、恢复触发停止钩子与证书/偏好设置导入、自动清理、定时触发、空选择与导出失败时数据库恢复）。全量 `scripts/run-all-tests.sh` 4932 项通过，0 失败；`check-l10n.py` 缺译 0 / 占位符不匹配 0 / 多余 key 0。

#### PostgreSQL 19.0 与 Redis 8.12.2 启动失败

- PostgreSQL 报 `data directory ... has invalid permissions`：`DevToolsService.start` 用默认权限创建数据目录（0755），而 PostgreSQL 只接受 0700 或 0750。新增 `DevToolsDataDirectoryPolicy.enforce(for:dataDirectory:)` 在启动前对 PostgreSQL 数据目录执行 `chmod 0700`（其它数据库不动），`DevToolsService.start` 调用它。既有数据目录在下次启动时自动收紧；如果 `initialised` 为真但数据目录缺少 `PG_VERSION`（例如目录被清空过），启动前会重置 `initialised` 并重新执行 initdb，避免修完权限后又报找不到集群。
- Redis 报 `wrong number of arguments`（`dir /Users/.../Application Support/...`）：macOS 的 `Application Support` 含空格，生成的 `redis.conf` 中 `dir` 与 `pidfile` 未加引号，Redis 把路径拆成多个参数。`DevToolsLaunchPlans` 新增 `redisQuote`，对 `dir`、`pidfile` 的值加双引号并转义反斜杠与引号。`scripts/test-devtools-sites.swift` 增至 84 项，补 Redis 带空格路径配置断言、PostgreSQL 数据目录 0700 / 其它数据库不变断言、空数据目录需要重新 initdb 与已有 PG_VERSION 不重置断言。
- 未验证：用本机已安装的 PostgreSQL 19.0 与 Redis 8.12.2 重新实际启动（本次只跑配置生成与权限策略单测及构建）；root 特权助手直接监听 80/443 的真机启动仍需更新助手后由星空喵实测。

#### 软件包取消与分类（2026-12-19）

- 分类：`DevToolCategory.title` 改为「Web 服务器」「内网穿透」「编程语言」「邮件」「DNS」「数据库」，保留「本地模型」给 llama.cpp 与 MLX；PHP 从 `.web` 移到 `.runtime`。`DevToolCategory.displayOrder` 固定筛选顺序，`DevToolsPackagesView` 顶部横向分类筛选（含「全部」与每类数量），按 `DevToolKind.category` 过滤并参与搜索匹配；每张软件包卡片显示分类标签，空结果显示「没有匹配的软件包。」。
- 取消：`DevToolsService.startInstall(...)` 创建并保存 `Task` 到 `installTasks[installKey]`，界面安装统一走它；`cancelInstall(kind:version:)` 先写入 `cancellingKeys` 再 `task.cancel()`，`performInstall` 的 `defer` 统一清理 `installingKeys`、`cancellingKeys`、`installProgress`、`installTasks`；取消不写 `installErrors`，界面安装行显示「正在取消…」与取消按钮。
- 取消传递：`DevToolsInstaller` 在预编译、源码构建、Python venv 的下载/解压/编译/安装前后调用 `checkCancelled()`，并检查 `DevToolsCommandResult.cancelled`；`DevToolsProcessRunner.run` 取消时先 terminate、1 秒内 SIGKILL，返回 `cancelled=true` 且不算成功（等待退出用 `usleep`，避免取消状态的 `Task.sleep` 空转）；`DevToolsArchiveExtractor` 与 `DevToolsDownloader` 在阶段边界检查取消，单流删除 `.part` 与目标文件，分段下载删除 `.parts-*` 临时目录及未完成目标。
- 测试：`devtools-download` 47 项（单流/分段取消抛 `cancelled`、2 秒内返回、不留目标与临时文件、不再换线路），`devtools-runtime` 52 项（取消 `/bin/sleep` 10 秒的标记、耗时与非超时断言），`devtools-catalog` 59 项（分类顺序、每个工具恰好归入一类、PHP 归编程语言）；全量 4967 项通过，0 失败。`check-l10n.py` 缺译 / 占位符不匹配 / 空值 / 未真正翻译 / 多余旧 key 为 0。
- 未验证：真实网络下载/安装中途点取消的进程终止、临时文件清理与界面按钮交互；本地模型分类为原有分类保留项。

## 2026-12-19 · 数据库密码与 MySQL 用户管理、Mini Uptime 重启恢复（未改版本号、未发布）

发布冻结中：v2 升级确认结束前不打 tag、不发任何 release（含 prerelease）。

### 数据库密码与 MySQL 用户

- 凭据存储：`DevDatabaseCredentialStoring` 接口，正式实现 `DevDatabaseKeychainStore` 用 `kSecClassGenericPassword` 独立 service `com.skyc8266.deepsleep.database-credential`，account 是安装 id；密码不写 devtools.json、日志与错误信息（错误输出对密码脱敏）。测试用内存实现。
- 服务层：`DevDatabaseAccountManager` 负责所有操作，先经注入的 `DevDatabaseAuthorizer`（默认 `BiometricAuth.authenticate`，即 Touch ID / 系统登录密码）再执行：查看 root / postgres 密码、修改 root / postgres 密码、读取 MySQL 用户与授权、创建用户、更新权限、删除用户。每个入口都要求指纹，拒绝对话不执行任何数据库命令。
- 修改 PostgreSQL 密码：`psql -X -q -w -v ON_ERROR_STOP=1` 连 `127.0.0.1:<port>`，用旧密码或 trust 执行 `ALTER ROLE "postgres" WITH PASSWORD ...`，新密码存入钥匙串，写 `pg_hba.conf`（`postgresHBA(requirePassword: true)` 全部 scram-sha-256）并执行 `SELECT pg_reload_conf();`。`DevToolsLaunchPlans` 的 PostgreSQL 计划按 `postgresPasswordRequired` 选择 hba 内容；`DevToolsService` 用 `hasDatabasePassword(for:)` 传入。
- 修改 MySQL 密码：`mysql --no-defaults --protocol=SOCKET --socket=<runtime>/mysql.sock --user=root --batch --skip-column-names`，旧密码经 `MYSQL_PWD` 传给子进程，查询 `root` 主机并逐个 `ALTER USER`，缺 `127.0.0.1` 时补建并授权；新密码写入钥匙串。
- MySQL 用户与权限：`SHOW GRANTS` 解析列表；`CREATE USER ... IDENTIFIED BY ...` + `GRANT`（所选权限、空数据库表示 `*.*`）；更新采用先 `REVOKE ALL PRIVILEGES, GRANT OPTION` 再按新集合授予；`DROP USER`；root 与 `mysql.sys/session/infoschema/debian-sys-maint` 不可通过用户管理修改。SQL 构造集中在 `DevDatabaseSQLBuilder`（字符串、账号、库名转义），不拼接未转义的输入。
- `DevToolsProcessRunner.run` 新增可选 `standardInput`（Pipe 写入并关闭）；`devtools-runtime` 新增 `/bin/cat` 标准输入回显断言。
- 界面（`DevToolsView` 数据库页）：运行中数据库卡片显示「空密码 / 密码已设置」，提供查看 / 隐藏密码、修改密码、MySQL「用户与权限」；查看后显示可选中复制；修改密码弹窗（新密码、确认、错误与成功反馈）；MySQL 用户弹窗（用户列表与授权、新建用户 + 权限勾选 + 数据库范围、逐用户管理权限、删除用户），所有错误落在弹窗/卡片上。新增 54 条中英文案。
- 测试：`devtools-adminer` 56 项（原 18 + 新增 38），涵盖授权拒绝不执行命令、查看/修改密码、MySQL 主机查询与 ALTER/CREATE、用户列表/创建/更新/删除、保护 root、PostgreSQL ALTER + hba + reload、密码脱敏与失败不覆盖原密码；`devtools-runtime` 53 项，`devtools-adminer` 编译清单加入 `DevDatabaseAccounts.swift`。
- 未验证：真实 Touch ID 弹窗与真实 MySQL / PostgreSQL 的改密码链路（本机无运行中数据库时只跑假命令单测；真实链路需安装 MySQL 查询、PostgreSQL psql 连接与钥匙串授权确认）；真实钥匙串读写（单测用内存实现，未在本机写入真实条目）；MySQL 用户弹窗的界面点击。

### Mini Uptime 重启后保持监控状态

- 根因：监控循环只在 `MiniUptimeView` 页面出现/操作时 `start()`，`MiniUptimeArchive` 没有记录循环是否在跑，应用重启后没人启动循环，必须重新进入工具页。
- `MiniUptimeArchive` 版本升到 3，新增 `monitoringWasRunning` 与 `monitoringPaused`：`start()` / `stop()` / `pause()` / `resume()` 在状态变化时写入；`start()` 写 running=true，`stop()` 写 running=false。旧版存档缺字段时解码为 false（不自动开启）。
- `MiniUptimeService.restoreAfterLaunch()`：`AppDelegate.applicationDidFinishLaunching` 中与证书、开发者工具服务一起调用；若存档 `monitoringWasRunning == true` 就调用 `start()`，暂停状态原样保留（重启前暂停则恢复循环但仍不探测，直到用户继续）。
- 测试：`mini-uptime-service` 111 项（原 102 + 新增 9），覆盖存档保留运行/暂停字段、旧档缺字段默认关闭、从未运行不自动开启、运行中重启自动恢复探测、暂停状态重启后仍暂停且不探测、手动继续后恢复探测；全量 5015 项通过。
- 未验证：真实退出重开 DeepSleep 后 Mini Uptime 持续监控（单元测试验证存档与恢复逻辑；需本机重启应用实测）。

### 开发者工具服务重启恢复（未改版本号、未发布）

- `DevToolsArchive.currentVersion` 升到 2，新增 `desiredRunningServiceIDs`（退出前处于运行状态的服务安装 id）与 `adminerDesiredRunning`；自定义解码在旧版存档缺字段时分别默认空数组与 `false`。`DevToolsService.persist()` 按 UUID 排序写入，`init` 与 `reloadFromStore()` 读回。
- `DevToolsService.start(_:)` 在进入 `.starting` 时把 id 记入 `desiredRunningServiceIDs` 并落盘，失败 catch 移除并落盘；`stop(_:)` 移除并落盘；`onUnexpectedExit` 移除并落盘（Adminer 同步清 `adminerDesiredRunning`）；`uninstall` 先调用 `stop` 自然清理。`startAdminer()` 进入 starting 时置真，预检失败 / catch 清除，`stopAdminer()` 清除。
- 退出应用走 `stopAllForExit()` 只停止进程与清端口转发，不清除 desired 状态；因此下一次启动时 `restoreServicesAfterLaunch()` 按存档逐个启动有常驻服务的 desired 安装（`DevToolsRestorePlan.serviceIDsToRestore` 排除 Node / Go / .NET / Python 运行时与未安装项），最后恢复 Adminer。若目标里有 Web 服务器且助手已安装，启动前最多等 5 秒探测助手就绪（`HelperClient.probe()`），避免冷启动时 80/443 转发没接上。
- `AppDelegate.applicationDidFinishLaunching` 在 `RunStateRestorer.restoreIfNeeded()` 之后用单独 `Task { @MainActor }` 调用 `DevToolsService.shared.restoreServicesAfterLaunch()`，不阻塞 URL 命令处理。
- 测试：`devtools-archive` 34 项（新增 4 条：存档读回运行服务列表与 Adminer 状态、旧存档缺字段兼容、恢复计划只含退出前运行且有服务的已安装项）；全量 5019 项通过，0 失败。
- 未验证：真实退出重开 DeepSleep 后 Mailpit、MySQL / PostgreSQL、PHP、Web 服务器、Adminer 等逐个自动恢复（本次只跑存档/筛选单测与 Debug 构建，需真机重启应用实测）；启动恢复过程与助手冷启动竞争时的等待只在代码层处理。

### 全屏 / 宽窗口页面宽度自适应（未改版本号、未发布）

- 症状：窗口全屏或拉宽后，页面内容只占左侧一块，右侧空白。根因有两层：`pageLayout` 先按默认 `maxWidth: 760` 限宽再用 `.topLeading` 左对齐；`ContentView` 又按页面类型传 760 / 900 / 920 / 980 的固定 `contentWidth`，`AudioControlView`、`DDNSView`、`CertificateView` 也各自传了固定最大宽度，所以全屏时内容一直停在上限宽度上。
- 改动：`Components.swift` 的 `pageLayout()` 去掉 `maxWidth` 参数，只保留统一内边距并 `.frame(maxWidth: .infinity, alignment: .topLeading)`；删除 `ContentView.contentWidth`，详情列直接 `.pageLayout()`；`AudioControlView`、`DDNSView`、`CertificateView` 的 `pageLayout(maxWidth:)` 全部改成 `pageLayout()`。宽窗口下内容随可用宽度铺满，不再锁死左侧。
- 仪表盘自适应：`DashboardView` 用 `onGeometryChange` 测宽，`availableWidth >= 1100` 时保持项网格 4 列（否则 2 列）；`DashboardSystemCards` 卡片宽度 `>= 1000` 时 CPU / 内存 / 磁盘 / 网络四项排一行 4 列（否则 2×2），避免宽屏把单张卡拉成超宽条。其它页面的弹性分栏与自适应网格随宽度伸展。
- 测试：`dashboard-layout` 45 项（新增 6 条：pageLayout 不含固定 maxWidth、使用 infinity 铺满、ContentView 不按页类型限宽、所有 Views 里没有 `pageLayout(maxWidth:)`、仪表盘宽屏 4 列阈值、系统指标宽屏 4 列阈值）；全量 5025 项通过，0 失败。
- 未验证：真机全屏下逐页的视觉观感（本次通过源码结构与单测验证，未打开窗口）。

### 总览卡片自定义布局与更多功能卡片（未改版本号、未发布）

- 侧边栏：「总览」从「保持清醒」分组移出，作为 `ContentView.standaloneItems` 单独渲染在侧边栏最上方，不带分组标题；搜索时仍按 `title` / `searchKeywords` 过滤独立入口。「保持清醒」组只剩完全控制与电源设置。
- 布局模型：新增 `DeepSleep/Views/DashboardLayout.swift`。`DashboardCardKind` 共 11 种卡片，`allCases` 顺序即默认布局；`DashboardLayout` 保存 `visible`（用户顺序）与 `hidden`（隐藏列表），`hiding` / `showing` 维护互斥，`movingVisible(fromOffsets:toOffset:)` 对齐 SwiftUI `.onMove` 语义，`movingVisible(_:by:)` 给上下箭头使用。构造时归一化：丢掉未知与重复 ID，旧存档缺少的新卡片按默认顺序补进显示列表。`DashboardLayoutStore` 用 `com.skyc8266.deepsleep.dashboardLayout.v1` 以 `.sortedKeys` 写 UserDefaults，损坏存档退回默认布局。
- 卡片：原有快速访问（无置顶工具时显示占位与「工具箱」入口）、保持清醒、系统监控、环境、最近事件；新增定时与唤醒（睡眠倒计时 / 保持时长 / 预定唤醒）、服务器模式（阶段 / 空闲后关屏）、自动化（启用与触发数量 / 引擎状态）、温度与风扇（最高温 / 风扇控制 / 转速）、开发者服务（运行中服务 / Adminer / 站点数）、Mini Uptime（监控项 / 正常 / 故障）。新卡片标题栏右侧有「打开」按钮，经 `DashboardView.onOpenPage` 由 `ContentView` 切页。环境与最近事件从原来的底部并排拆成两张独立卡片，可分别排布。
- 界面：总览工具栏有「编辑布局」与「恢复默认布局」（默认布局时按钮置灰）。`DashboardLayoutEditor` 用 `List` 展示「显示中 / 已隐藏」两段，显示中一段支持 `.onMove` 拖动排序、上下箭头与显示开关，底部「恢复默认布局」一键设回默认。改动经 `DashboardView.onChange(of: layout)` 与弹窗 `onDismiss` 落盘。
- 测试：新增 `dashboard-card-layout` 46 项（默认顺序、显隐互斥、上移 / 下移、拖动 `.onMove` 语义、归一化与旧存档补齐、独立 UserDefaults suite 持久化、损坏存档回退；不写真实用户配置）；`dashboard-layout` 增至 68 项（总览独立入口、布局持久化 / 编辑弹窗 / 恢复默认、六张新卡片存在、环境与最近事件已拆分）；全量 5094 项通过，0 失败；中英文案新增 53 条，`check-l10n.py` 全零；`check-docs.py` 全部一致。
- 未验证：真机上拖动排序、开关显隐、打开卡片跳转与全屏下的视觉观感（未打开窗口，靠源码结构与单测验证）。

### 端口占用误报（未改版本号、未发布）

- 症状：启动 nginx 时提示「端口 80 已被占用：WeChat （PID 27442, mofan）」，但微信并未监听 80。
- 根因：`LsofService.port(_:)` 用 `lsof -nP -iTCP:80 -iUDP:80` 查询，lsof 的 `-i:port` 会同时匹配本地端口和远端端口，微信连到外网 80 的出站连接（本地临时端口 -> 远端 80）也在结果里，并且排在真正监听 80 的 nginx 之前；`DevToolsService.occupyingProcesses` 取第一条当成占用者。
- 改动：`LsofService.portQueryArguments(_:)` 查询参数加入 `-sTCP:LISTEN`（TCP 只留监听套接字），查询结果再经 `localEndpointEntries(_:port:)` 过滤本地端点：新增 `localPort(of:)` 解析 lsof NAME，带 `->` 时只取箭头前的本地端点，并丢掉 `(LISTEN)` 等空格后缀；`isLocalEndpoint(_:port:)` 只在本地端口等于目标端口时算占用。Lsof 工具的按端口查询和 `DevToolsService` 的启动端口检查共用这个入口，UDP 客户端连到远端目标端口同样被过滤。
- 测试：`test-lsof-service` 新增 13 条（微信出站 80 + nginx 本地 80 + UDP 客户端混合样本过滤后只剩 nginx、IPv4/IPv6/*/带 LISTEN 后缀的本地端口解析、出站连接不算占用、查询参数带 `-sTCP:LISTEN`）；本机实测 `LsofService.port(80)` 返回 8 条 nginx 监听记录，`hasWeChat=false`；全量测试通过。
- 本机实测时 nginx 自身已在 127.0.0.1:80 监听；未重启 nginx 去验证启动流程提示消失，接口结果由实际 `lsof` 查询确认。

### 端口占用进程强制退出（未改版本号、未发布）

- 错误结构：`DevToolsError.portInUse(port:details:occupants:)` 新增可选 `occupants: [DevPortOccupant]`（默认空）；`DevPortOccupant` 携带 `pid / name / user / port`。`DevServiceState` 新增 `portConflict: DevPortConflict?`；`DevToolsService` 新增 `lastPortConflict`、`occupyingOccupants(port:)`，并在服务启动 / Adminer 启动的 `catch` 中从错误恢复结构化冲突；`resolvePortConflict(_:)` 清理概览、服务与 Adminer 上已解决的旧报错。`DevToolsError.portInUse` 在无实际占用者（内部转发端口、已有映射冲突）时 `occupants` 为空，不显示强制退出入口。
- 退出流程：新增 `DeepSleep/Core/DevPortTermination.swift` 纯逻辑（`DevPortTerminationRunner`，`normalGraceSeconds = 5`、轮询 0.1 秒）。普通退出阶段给存活占用进程发 SIGTERM 并等待最多 5 秒，期间按 `归一化(已等待/5秒)` 上报进度和剩余秒数；到期仍在的进程进入 `forceKill` 阶段，只对仍存活的 PID 调 `forceKill`，发送后最多再等 1.5 秒确认退出。`DevPortTerminationOutcome` 分开记录 `normalExited`、`forcedKilled` 与带原因的 `failed`。`DevPortTerminationLive.swift` 的真实驱动：普通阶段用 `Darwin.kill(pid, SIGTERM)`；强制阶段优先 `ProcessStatsProvider.shared.kill` → 特权助手 `killProcesses`（root SIGKILL，即 `sudo kill -9` 等价能力，不改 shell），助手不可用或版本不符时退回本进程 `SIGKILL`，`EPERM` 如实记为「需要特权助手才能强制退出该进程」。
- 僵尸进程判活：`kill(pid, 0)` 对已 SIGKILL 但父进程尚未 wait 的僵尸进程仍返回 0；`proc_pidinfo(PROC_PIDTBSDINFO)` 对这具僵尸返回 0；改用 `sysctl(KERN_PROC, KERN_PROC_PID)` 读 `kinfo_proc.kp_proc.p_stat`，等于 `SZOMB` 视为已退出。实测 Python 子进程被 SIGKILL 后父进程不 wait 时，修复前误报「发送 SIGKILL 后进程仍在运行」，修复后成功。
- 界面：新增 `DeepSleep/Views/DevPortConflictViews.swift`。`DevPortConflictActionButton` 在错误文本旁显示「强制退出」，点击先弹 `.alert` 二次确认（取消 / 强制退出，如实展示占用端口和占用者，说明 5 秒规则与未保存数据风险）；确认后弹 `DevPortTerminationProgressSheet`（逐个列出占用进程、`ProgressView` 进度条、阶段标题、剩余秒数、强制阶段与失败原因；运行中 `interactiveDismissDisabled`，完成后「完成」，关闭时由父视图调 `resolvePortConflict`）。入口三处：概览的错误通知行、服务卡片的 `state.lastError`、Adminer 的 `adminerError` / state。`lastError` 的 `didSet` 在其他错误覆盖时清空旧 `lastPortConflict`，避免旧冲突按钮挂在新错误旁。
- 测试：新增 `scripts/test-devtools-port-termination.swift` 73 项（模型去重与描述、默认 5 秒、普通退出 1.2 秒成功且进度单调、5 秒边界强制退出、混合 3 进程部分正常部分强制、已退出/SIGTERM 发送失败/空冲突、强制拒绝/失败/ SIGKILL 后仍存活、源码护栏含弹窗与助手路径、僵尸判活）；`devtools-*` 7 个测试的编译清单加入 `DevPortTermination.swift`（`DevToolsModels` 引用结构化冲突模型）。全量 `bash scripts/run-all-tests.sh` 5180 项通过、0 失败；`check-l10n.py` 缺译/占位符/空值/未真正翻译/多余旧 key 全 0（新增 19 条中英文案）；`check-docs.py` 全部一致；Debug 构建通过。
- 实时驱动实测：本机启动忽略 SIGTERM 的 Python 监听进程（127.0.0.1:18081）→ 探针经 `DevPortTerminationRunner(driver: .live)` 跑出 5.06 秒普通阶段、5.12 秒强制阶段完成、`forcedKilled=[pid]`；普通 Python 监听进程（127.0.0.1:18082）→ 0.18 秒正常退出完成。测试子进程已全部结束，占用端口释放；未动 nginx。
- 未验证：SwiftUI 弹窗 / 警告 / 进度条的真机点击与视觉（未打开窗口）；真实 root 占用进程（如 root nginx master）的 SIGTERM 权限不足路径及 root 进程强制退出；助手未安装时强制退出失败文案与本地兜底的真实权限场景。已知边界：若占用进程由同路径父进程（如 nginx master）持续拉起，退出当前列出的 listener 后父进程可能重新拉起新 worker；本功能只处理冲突快照中列出的占用 PID，不扩张到进程树。
