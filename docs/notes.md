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

