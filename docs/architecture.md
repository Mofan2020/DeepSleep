# 架构与运作逻辑

---

## 一、总览

```
                        ┌──────────────────────────────┐
                        │   Deep Sleep.app             │
                        │   （普通权限，登录用户运行） │
                        │                              │
   用户意图 ──────────► │  SleepController             │
   （开关 / 规则 /      │   意图集合 → 实际持有         │
     倒计时 / CLI）     │                              │
                        │  PowerWatcher  电源事件监听  │
                        │  PowerActivityMonitor 外部观测│
                        │  AutomationEngine 规则求值   │
                        │  UpdateManager 应用自更新    │
                        │  HelperVersionManager 助手自更新│
                        └───────────┬──────────────────┘
                                    │  UNIX socket
                                    │  /var/run/com.skyc8266.deepsleep.sock
                                    │  长度前缀 + JSON
                                    │  getpeereid 校验对端 uid
                        ┌───────────▼──────────────────┐
                        │   deepsleep-helper           │
                        │   （root，由 launchd 常驻）   │
                        │                              │
                        │   持有需要 root 的断言        │
                        │   写入 pmset 设置            │
                        │   排定唤醒 / 立即睡眠         │
                        │   自我更新（替换自己的二进制） │
                        └──────────────────────────────┘
```

两个 target 共用 `Shared/` 下的代码：协议定义、socket 封装、`pmset -g` 解析、版本比较。
**共用是刻意的** —— 曾出现同一段解析逻辑两边各写一份、同一个 bug 存在两处的情况。

---

### 协议命令一览

`HelperCommand` 枚举的全部取值。**加命令时必须同步这张表** ——
`scripts/check-docs.py` 会比对它与代码，不一致会直接报错（这也是保留这张表的主要理由）。

改已有命令的语义或删命令要同时升 `HelperConstants.protocolVersion`；
纯新增命令或新增响应字段则不必（旧助手遇到不认识的命令会返回解码错误而**不会崩溃**，
而旧应用不会发送新命令）。

| 命令 | 用途 |
| --- | --- |
| `ping` | 存活探测；回报协议版本与助手自身二进制的摘要 |
| `status` | 助手侧状态：持有的断言、`disablesleep` 当前值 |
| `acquireAssertion` | 申请一个需要 root 权限的电源断言 |
| `releaseAssertion` | 释放一个由本助手持有的断言 |
| `setSleepDisabled` | 写入 `pmset -a disablesleep` |
| `readPowerSettings` | 读取 `pmset` 电量管理设置 |
| `writePowerSetting` | 写入单个 `pmset` 设置（键走白名单、值必须为纯数字） |
| `scheduleWake` | 排定一次定时唤醒 |
| `cancelScheduledWake` | 取消已排定的唤醒 |
| `sleepNow` | 立即进入睡眠（会先释放本助手持有的全部断言） |
| `terminateProcesses` | 强制结束给定的根 pid 及其全部子进程。**助手独立重算保护名单**，不信任调用方给的结论（见第六节） |
| `uninstall` | 卸载助手：停止任务并删除文件 |
| `updateSelf` | 用应用内置的新二进制替换助手自身（四条校验，见下文 3.6） |
| `getProcessStats` | 返回当前所有进程的 RSS / CPU% / 启动时间快照。v2 协议 |
| `suspendProcesses` | 用 SIGSTOP 挂起一组 pid（监控场景；仍走保护名单） |
| `killProcesses` | 用 SIGKILL 杀掉一组 pid（监控场景；仍走保护名单） |
| `getCPUTemperature` | 读 Apple SMC（`TCMz` / `TCMb` / `TCDX`）拿 CPU Die Max / Average / Aggregate °C。算法借鉴自 dkorunic/iSMC（GPL-3.0），见 `DeepSleepHelper/SMCTemperature.swift` 顶部借鉴声明；DeepSleep 仍是 MIT，未复制 iSMC Go 源码。**仅 helper 能在 root 下连 SMC**，普通进程会失败 |
| `readNeighborTable` | 以 root 身份读本机邻居表的**原始文本**（payload `arp` = `arp -a`、`neighbor` = `arp -l -a`、`routes` = `netstat -rn -f inet`）。**纯只读**（不写文件、不改系统状态），**助手侧不解析** —— 解析在应用侧 `DeepSleep/Core/WakeOnLANService.swift`。用途：macOS 的本地网络隐私会让 App 进程里的 `arp -a` 返回 0 行（退出码 0、不报错），root 的助手不在那个上下文里。旧版助手回 `unknown command`，应用侧降级 |
| `sleepDisplay` | 立刻关显示器（`pmset displaysleepnow`）；供服务器模式用 |
| `lockScreen` | 与 `sleepDisplay` 同一实现（`pmset displaysleepnow`）。是否等效锁屏取决于系统设置里的「立即要求密码」 |
| `getProcessNice` | 读一组 pid 的 nice（payload `nice:<pid>=<value>` / `missing:<pid>=1`） |
| `setProcessNice` | 改一个进程的 nice；助手独立重算 `ProcessGuard.niceRefusalReason` 拒绝系统进程 |
| `setProcessNiceBatch` | 批量改一组进程的 nice（参数 `assignments=<pid>=<value>,...`）。**快照只抓一次**（逐个抓要几十秒）。逐条独立走 `ProcessGuard.niceRefusalReason` 与 `setpriority`，一条失败不影响其它条。payload `applied:<pid>=<value>` / `skipped:<pid>` / `reason:<pid>=<理由>`。用途：智能进程调度一次改多个进程 |
| `readPrivilegedPlist` | 读一个只有 root 能读的 plist 原始字节（payload `data` = base64、`bytes`）。路径**限定** `/Library/LaunchDaemons/` 与 `/Library/LaunchAgents/` 两个目录下的 `.plist`，先 `standardizedFileURL` 再 `resolvingSymlinksInPath`，两级都必须在白名单里 |
| `writePrivilegedPlist` | 写上述目录里的 plist。助手侧自己重验三件事：路径在白名单、内容能解析成 plist 字典、launchd 作业必须有非空 `Label`。写前备份到 `<path>.deepsleep.bak`，同目录临时文件 + rename 原子替换，回读不一致就回滚。文件属主写成 `root:wheel`、权限 `0644`（launchd 的加载要求） |
| `readHosts` | 读 `/etc/hosts` 当前内容（payload `content=<原文>`、`length=<字节数>`）。无白名单检查 |
| `writeHosts` | 写 `/etc/hosts`：先备份原文到 `/etc/hosts.deepsleep.bak`，再原子写入，最后强制 `root:wheel` + `0644`。调用方 uid 必须在 hosts 编辑白名单内（空白名单放行） |
| `listHostsEditors` | 读「谁能改 hosts」白名单（payload `uids=...` / `usernames=...`）。无白名单检查 |
| `setHostsEditors` | 替换「谁能改 hosts」白名单。同样的白名单约束：调用方必须在当前白名单内才能改它 |
| `installWeeklyRestart` | 写周重启任务：launchd plist 放到 `~/Library/LaunchAgents/com.skyc8266.deepsleep.weeklyrestart.plist`，配套写 `/etc/sudoers.d/deepsleep-weeklyrestart` 给用户 NOPASSWD 跑 `shutdown -r now`，再 `launchctl bootstrap` 注册。参数 `weekday=<0–6, 0=周日>`、`hour=<0–23>`、`minute=<0–59>` |
| `uninstallWeeklyRestart` | 删除上述 plist 与 sudoers 配置 |
| `getFanState` | 读风扇实时状态：数量、每个风扇的当前转速 / 最低 / 最高 / 是否手动模式。payload 见 `Shared/FanModels.swift` 的 `FanState.encode()` |
| `setFanSpeed` | 写风扇目标转速 + 模式。参数 `fan`（序号）、`rpm`（0 = 交回系统自动）、`lease`（租约秒数）、`reason`（日志）。**写入顺序必须先模式后目标**（见 `docs/SMC.md` §2.6.1） |
| `getTemperatureSnapshot` | 读全部温度传感器（IOHID 私有事件通道，`PrimaryUsagePage 0xFF00` / `PrimaryUsage 5`）。payload 见 `Shared/FanModels.swift` 的 `TemperatureSnapshot.encode()` |
| `releaseFanControl` | 把所有风扇交回系统自动控制。安全兜底：应用退出 / 崩溃 / 租约到期时都要调用 |
| `setFanDisclaimerAccepted` | 同步「用户已同意风扇免责声明」状态给助手。参数 `accepted`（true / false）。助手侧独立持久化并在未同意时拒绝一切写 SMC 的命令 |
| `listScheduledEvents` | 读系统当前所有排定项（解析 `pmset -g sched`）。payload `entries` = 记录串 `kind|when|owner` |
| `scheduleWakeWithOwner` | 排定一次唤醒并带 owner 标记（便于按条取消）。参数 `date`（`MM/dd/yy HH:mm:ss`）、`owner` |
| `cancelScheduledEvent` | 按条取消排定。参数 `date` + `kind`。刻意不做 `cancelall` —— 那会连别的程序排的唤醒一起取消 |
| `scheduleRepeatWake` | 循环排定唤醒。参数 `weekdays`（`MTWRFSU` 子集）、`time`（`HH:mm:ss`） |
| `cancelRepeatWake` | 取消全部循环排定（`pmset repeat cancel`） |
| `setPortForwards` | 设置低端口到高端口的本机 TCP 转发（参数 `rules` 形如 `80=8080,443=8443`，空字符串清除）。助手以 root 在 127.0.0.1 监听并原样转发，供开发者工具的 Web 服务器使用；TLS 由后端终结 |
| `startPrivilegedServer` | 以 root 直接启动调用方 DevTools 目录下的 nginx/httpd/caddy（参数 `id`、`executable`、`arguments` JSON 数组、`workingDirectory`、`logFile`）；用于 nginx 直接监听 80/443，可执行文件与所有绝对路径参数必须位于调用方的 DevTools 目录内 |
| `stopPrivilegedServer` | 停止上述特权进程（参数 `id`、`grace`）；SIGTERM 后等待 grace 秒再 SIGKILL |
| `queryPrivilegedServer` | 查询上述特权进程（参数 `id`）；payload `running` 为 `1`/`0`，运行中含 `pid`，退出后含 `exitCode` |

系统级信任设置（Admin trust domain）不在助手里做：后台 launchd 进程没有可交互会话，调用 `SecTrustSettingsSetTrustSettings` 只会得到 `-60007`。这一步由应用进程直接调用 Security API，由系统弹出管理员授权对话框。

## 二、权限模型：管理员密码只输一次

macOS 上真正彻底的睡眠控制都需要 root：

- `PreventSystemSleep` 断言（合盖也不睡）
- `pmset -a disablesleep 1`（完全禁止睡眠，重启仍生效）
- 修改电源设置、排定唤醒

如果每次操作都弹密码框，体验无法接受。所以：

1. 用户在「完全控制」页点**启用完全控制** → 弹**一次**管理员授权对话框
   （配了 Touch ID 的机器可以直接指纹确认）
2. 授权被用来执行 `Resources/install-helper.sh`，它做四件事：
   - 把助手二进制拷到 `/Library/PrivilegedHelperTools/`，`chown root:wheel`、`chmod 755`
   - 写出 LaunchDaemon plist 到 `/Library/LaunchDaemons/`，`RunAtLoad` + `KeepAlive`
   - `plutil -lint` 校验 plist（**不校验的话 launchd 会静默拒绝加载**）
   - `launchctl bootstrap system` 并等 socket 就绪（最多 5 秒）
3. 此后所有提权操作都经 socket 交给助手，只要求 **Touch ID / 登录密码**做本地确认，
   不再要管理员密码

**为什么不用 SMJobBless / SMAppService：** 它们要求 Apple 开发者签名与更严格的 provisioning，
本项目没有 Apple Developer 证书（发布产物用本地 CA 签发的代码签名证书，只为稳定钥匙串
授权身份），走不通。`osascript` 方案在无 Apple 签名场景下可直接工作，
代价是"一次性"，但这正好符合需求。

### 助手侧的防护

| 措施 | 作用 |
| --- | --- |
| socket 权限 `0666`、属主 `root:wheel` | 任何用户都能建立连接，但连上之后过不了下一道 |
| 每个连接用 `getpeereid()` 校验对端 uid，且**每次现读**控制台用户 | 即使路径可达也只服务 root 与控制台用户；内核填的凭证伪造不了 |
| 只接受固定的命令枚举 | 不执行任何外部传入的 shell 字符串 |
| `pmset` 可写键走白名单，取值必须是纯数字 | 杜绝参数注入 |
| 启动时校验自己以 root 运行，否则退出 | 防止被普通权限拉起后行为异常 |
| `updateSelf` 四条硬校验 | 见下文「助手自我更新」 |

**socket 的权限为什么不收紧到 `0600`。** 收紧就必须把属主 `chown` 给「某个人」，
而助手是开机时被 launchd 拉起的，那一刻用户还没登录、没有控制台用户可给。
属主一旦落在 root 上，普通用户 `connect()` 直接 EACCES，而助手在 KeepAlive 下
不会重启，这个错误会一直持续到用户手动重装。所以文件权限放开、把判定放到
连接上现算：`0666` 只决定「能不能连」，`getpeereid()` 决定「能不能用」。

### 完全可回退

「停用并卸载」执行 `Resources/uninstall-helper.sh`，移除 `/Library` 下全部文件与
launchd 任务，系统回到安装前状态。

---

## 三、核心机制

### 3.1 意图与状态分离

`SleepController` 里有两个独立集合：

- **用户意图** —— 手动开关 + 自动化规则 + 倒计时推导出的「要保持什么」
- **实际持有** —— 此刻真的申请了哪些断言

每一轮 `reconcile()` 取意图的**并集**，再与「实际持有」求差，只对差异部分申请/释放。

这样做的原因：如果直接把开关状态当实际状态用，就会出现
「关掉一条规则时把用户手动开的开关也关掉」这类问题；而且退出时无法保证干净释放。

### 3.2 三层防护（对抗外部干扰）

`pmset` 设置是系统级持久配置，任何 root 程序都能改。
用户打开「阻止睡眠」的语义是「我不希望它睡」，所以设置写进去之后还要持续纠偏：

| 层 | 机制 | 覆盖场景 |
| --- | --- | --- |
| 1 | **3 秒周期对账**（`auditExternalState`） | 空闲睡眠。idle timer 以分钟计，3 秒足够抢在到点前改回去 |
| 2 | **`PreventSystemSleep` 断言** | 合盖、菜单「睡眠」等**主动**请求。`disablesleep` 只在 powerd 评估空闲睡眠时生效，断言才能在决策阶段挡下来 |
| 3 | **睡前拦截**（`PowerWatcher`） | 已经走到睡眠等待路径时的最后机会。收到 `willSleep` 后系统会等 `IOAllowPowerChange`，这段窗口里重建防护，powerd 即会取消本次睡眠 |

第 3 层的安全边界：用户没有要求阻止睡眠时**立刻放行**，
并且始终有 5 秒兜底超时 —— 绝不允许出现「永远不放行」把系统吊死的状态。

**两个常见疑问的答案（都经过实测）：**

- **断言会被别的程序取消吗？** 不会。断言归创建它的进程所有，跨进程释放返回
  `kIOReturnNotPermitted`。唯一失效途径是自己进程死亡 —— 这正是对账要覆盖的场景。
- **能保证一定不睡吗？** 不能。Apple 文档明确写着断言只是「建议」，
  低电量或过热时系统可能无视它。任何软件都挡不住这两种情况。

### 3.3 对账纠正的范围（刻意收窄）

`auditExternalState()` 依次调用：

```
auditHelperProcess()     助手进程可能被重启（崩溃 / bootout / 系统更新），
                         新进程不持有任何断言，旧断言已随旧进程消失 → 重建
auditRemoteAssertions()  核对助手侧持有的断言
auditLocalAssertions()   核对应用自己持有的断言
auditSleepDisabled()     核对 disablesleep 是否还是用户要的值
```

**只纠正「阻止睡眠」所依赖的状态，不改其他电源设置：**

| 状态 | 是否纠正 | 原因 |
| --- | --- | --- |
| 断言 | 是 | 阻止睡眠的主力 |
| `disablesleep` | 是 | 用户开着「完全禁止睡眠」时被改掉等于功能失效 |
| `sleep` / `displaysleep` 等 | **否** | 那是用户与系统的正常配置，不该被应用单方面改回去 |

### 3.4 外部活动观测

「外部活动」页回答两个不同的问题，用的是两套机制。外部活动、开发者工具服务日志与应用运行日志在界面上合并到「维护 → 活动」页的三个页签（`ActivityView`），旧路由 `.external` / `.log` / `.devLogs` 仍然能直接落到对应页签。

**谁在阻止休眠** —— `IOPMCopyAssertionsByProcess()` 直接向内核取当前所有电源断言，
按进程分组，标出是「阻止系统睡眠」还是「仅阻止屏幕睡眠」，并显示断言原因字符串。
Deep Sleep 自己的断言也会列出并标记「本应用」，方便对照。

`UserIsActive` 这类不计入 —— 那是系统对「用户正在操作」的描述，不是程序在索要保持清醒。

进程名优先用 `NSRunningApplication` 取；取不到时（`powerd`、`coreaudiod`
这类系统守护进程）退回 `proc_pidpath` 读可执行文件路径末段。

**谁改了电源设置** —— 每 6 秒对 `pmset -g` 做快照比对，记录变化的键、旧值、新值、时间。

- **能确定的**：改了什么、从什么变成什么、什么时候，以及**是不是 Deep Sleep 自己改的**
  （我们跟踪自己的写入，所以能明确排除自己）。
- **不能确定的**：是哪个进程写进去的。macOS 没有公开 API 给出这个信息，
  所以不猜进程名，只给事实。（`pmset -g log` 只有睡眠/唤醒事件，
  不含设置变更记录，对这个问题没有帮助，已实测。）

**谁在抢控制权** —— 上面那套抓不到一类程序：它们**既不持有断言、也不阻止自己睡眠**，
而是直接去改系统电源设置。发现办法是看程序里有没有相关代码：
扫描当前运行的非 Apple 应用，在可执行文件里搜索 `disablesleep` / `SleepDisabled`
字符串常量，结果按包路径缓存。

读不到文件一律判为「不是」—— 这个列表**宁可漏报也不误报**，
一个总在冤枉别的程序的警示等于没有警示。

**检测到之后不做什么：** Deep Sleep 不去关掉别的程序，也不提示用户去关。
别的软件怎么配置系统是用户自己的事；应用的职责是让用户知道发生了什么，
然后继续保证自己那一份（断言 + `disablesleep`）。

### 3.5 应用自动更新

```
启动 15 秒后（以及此后按需）
   │
   ├─ GET /repos/{owner}/{repo}/releases?per_page=30
   │     丢掉 draft，保留 prerelease，按版本号比较取最高的一条
   │
   ├─ 只有在版本号「严格更高」时才继续
   │     ├─ 版本号解析不了 → 当作「无法判断」→ 不更新
   │     └─ 解析失败绝不能当作「有更新」，否则每次都重装
   │
   ├─ 下载资产里固定名为 DeepSleep.zip 的包
   │
   ├─ 逐项校验（任何一步不过就放弃）
   │     zip 可解 / bundle id 正确 / 版本与 Release 一致
   │     codesign --verify 通过 / 有 .sha256 则比对
   │
   ├─ 写一个更新器脚本到临时目录，启动它，然后自己退出
   │
   └─ 脚本：等本进程退出（≤30 秒）→ 挪走旧的 → 放入新的 → 重开
           任一步失败都回滚，且不回滚时删目标路径
```

**为什么用 `/releases?per_page=30` 而不是 `/releases/latest`：**
后者不返回预发布版本。本仓库的发布习惯是标 Pre-release，
用它的结果是「明明有 Release 却一直报 404」。这是个真实踩过的坑。

**为什么更新器必须是独立脚本：** 替换「正在运行的自己」要求先退出进程，
而进程一退出就没有代码能继续执行了 —— 这一步只能交给外部进程。
脚本住在临时目录而不是 `.app` 内部，因为 `.app` 正是要被替换的对象。

**为什么回滚分支里没有 `rm -rf "$TARGET"`：** 最初写的是「先清干净再放」，
看上去更稳妥。实际是：如果「挪走旧版本」那步失败（磁盘满、权限不足），
`rm -rf` 会把应用直接删掉，而回滚又会因为备份根本不存在而同样失败 —— 应用彻底没了。

**`--update-script` 存在的意义：** 它把脚本全文打印出来但不执行。
这不是调试残留 —— 上面那个回滚缺陷就是它暴露出来的。

### 3.6 助手自我更新

助手是 root 常驻的，所以能**自己替换自己**，这种更新不需要再输管理员密码。
代价是 `updateSelf` 成了全项目权限最高的路径（它能把一个 root 二进制写进 `/Library`），
因此四条硬校验缺一不可：

| # | 校验 | 挡住什么 |
| --- | --- | --- |
| 1 | 来源必须是 `Deep Sleep.app` 内部的固定相对路径 | 本地用户随便指一个二进制让它提权安装 |
| 2 | 那个 `.app` 的 `CFBundleIdentifier` 必须是 `com.skyc8266.deepsleep` | 伪造一个同名目录结构 |
| 3 | 文件的 SHA-256 必须与调用方给的一致 | 内容损坏或被掉包 |
| 4 | 内容摘要不能与当前这份完全相同 | 无意义的重装（换成一个一模一样的东西） |

**判据为什么是内容摘要，而不是版本号或构建号：**

| | 版本号 / 构建号 | 内容摘要 |
| --- | --- | --- |
| 需要人维护吗 | 要。忘改 = 「修好了却不更新」；改错 = 「每次启动都更新一遍」 | 不需要，程序自己算 |
| 只改了应用、没动助手 | 误判成要更新，白下载还白重启一次进程 | 摘要相同 → 不动 |
| 会不会循环 | 要靠「严格递增」等额外规则保证 | **天然收敛**：替换成功后两边必然一致 |

所以这个项目里**助手不需要任何版本号** —— 应用版本号只用于应用自己的更新判断，
以及给人看。两者各司其职。

**防循环三道防线：**

1. 判据是「内容不同」，而不是「版本不等」
2. 每次应用运行**最多尝试一次**自动更新，失败即停手，留给下次启动
3. 更新后必须**重新探测到新摘要**才算成功；确认不到就记失败，不重试

第 3 条容易被省掉，但省掉它的话，更新实际没成功时应用仍会宣称成功，
用户看到「更新了但版本没变」—— 这是最难排查的一类问题。

**两条入口，两种节奏：**

| 入口 | 行为 | 次数限制 |
| --- | --- | --- |
| 自动（启动后由对账循环触发） | 发现不同就地替换，全程不需要密码 | 每次运行最多 1 次，失败即停手 |
| 手动（「更新」页的「立即检查并更新」／命令行 `--helper-update`） | 先只探测并报出差异，经用户确认后再替换；结束一律给结果 | 不受自动限制，只防连点 |

手动这条刻意**不共用**自动路径的次数闸门 —— 那把锁是给自动重试防循环用的，
套在用户明确发起的动作上会变成「点了没反应、也不解释」（真发生过，见 gotchas 22）。
手动替换进行中时自动路径会让路（`isUpdating` / `suspendAutomaticUpdates()`），
避免两条路同时替换同一个 root 二进制。

界面上的结果**六个分支都有话说**：已更新 / 无需更新 / 需要重新授权安装 /
未启用完全控制 / 助手无响应 / 失败（带原因）。命令行 `--helper-update` 走的是
完全相同的两个方法（`refresh()` + `updateNow()`），所以这条路径能被端到端验证而不必点按钮。

### 3.7 日志

两处日志，两套策略：

| 位置 | 存储 | 清理方式 |
| --- | --- | --- |
| 活动页的「运行日志」页签（`ActivityView`） | 内存，不写磁盘 | 按**条数**（默认 500，可调 50–5000）+ 按**天数**（默认 7，可调 0–365）双重裁剪 |
| 助手日志 `HelperConstants.logPath` | 文件 | 按天归档为 `.log.YYYY-MM-DD`；单日超 512 KB 保留尾部；超过 7 天的归档自动删除 |

**两个维度都要**，因为失效方式不同：只限条数时，一台安静运行的机器会把几个月前的日志一直留着；
只限天数时，一个话痨循环能在几小时内把内存撑爆 —— 对账循环正是后者，
判断一错就是每 3 秒一条（历史上真实发生过）。

助手日志原本超过 1 MB 就整个删掉，那等于在出问题的时候把最该看的最近几行一起丢掉；
现在改成保留尾部、并在换行处切割，不留半行乱码。

### 3.8 服务器模式

目标只有一句话：**系统始终清醒 + 显示器关掉省电**，让 Mac 24 小时跑服务程序。
不碰用户的网络、服务、守护进程 —— 那些由用户自己管。

状态机（判定逻辑在 `Shared/ServerModeIdlePolicy.swift`，纯函数，可单测）：

```
off
 │ 开启
 ▼
starting ──(准备动作做完：写 disablesleep、装事件监听)──▶ waitingForIdle
                                                              │
                                     ┌────────────────────────┘
                                     │ 空闲达到阈值
                                     ▼
                                  关屏 ──▶ locked
                                              ▲
                    ┌─────────────────────────┘
                    │ 用户操作（idle 归零）
                    ▼
              waitingForIdle ──(idle ≥ 阈值)──▶ 关屏 ──┘
```

进入服务器模式**不立刻关屏**：`starting` 只覆盖准备动作，做完就进
`waitingForIdle` 开始倒计时。倒计时用的空闲值扣掉了「开启之前已经空闲的
时间」（口径在 `DeepSleep/Core/ServerModeIdleWindow.swift`）：
远程开启时机器可能已经空闲几小时，直接用原始空闲值会一开启就熄屏。

几个不能动的约定：

| 约定 | 原因 |
| --- | --- |
| `locked` 阶段保持归零、**不**重复关屏 | 屏幕已经关着，再发 `pmset displaysleepnow` 只是噪声 |
| 全程 5 秒 tick 从开启跑到关闭，**不**在关屏时停 | 停掉就没人监听「用户回来」，界面会永远停在归零（v1.6.2 的 bug） |
| 「用户回来了」的判据 = idle **掉回阈值以下** | 两种检测方式都提供这个语义，tick 不需要区分模式 |
| 首次关屏与超时关屏**共用**一条路径 | 早期版本给首次路径加了 `guard phase == .starting`，超时路径直接被挡回（v1.6.2 的 bug）；现在干脆取消了独立的首次路径，第一次关屏也走同一个阈值 |

空闲检测有两种方式，共用同一个判据「距离用户上次操作过去多久」：

| 方式 | 实现 | 授权 |
| --- | --- | --- |
| `kernelIdle`（默认） | `IdleTime.systemIdleSeconds()` 读 `IOHIDSystem.HIDIdleTime` | 不需要 |
| `eventTap`（实验） | `CGEvent.tapCreate(.listenOnly)` 监听全局键盘 / 鼠标事件，重置应用层时间戳 | 需要辅助功能授权 |

默认 `kernelIdle` 是因为它不需要授权。`eventTap` 保留作为备选 ——
`kernelIdle` 依赖内核计数器，而本进程持有 noidle 断言时 powerd 是否维护
该计数器存在不确定性（见 `docs/gotchas.md` 第 17 节）。

---

## 四、模块职责

| 文件 | 职责 | 改动时注意 |
| --- | --- | --- |
| `Shared/HelperProtocol.swift` | 命令枚举、请求/响应结构、路径与协议常量 | 加命令要同步文档；协议版本不一致时双方会拒绝通信 |
| `Shared/UnixSocket.swift` | socket 读写、长度前缀分帧、超时、对端 uid 校验 | 分帧格式两边共用，改格式必须同时改两端 |
| `Shared/PMSetOutput.swift` | `pmset -g` 解析 | **app 与助手共用一份**，不要再各写一份 |
| `Shared/Version.swift` | 版本号解析与逐段比较 | 解析失败返回 nil，调用方必须当作「无法判断」 |
| `Shared/ProcessInventory.swift` | 进程枚举与进程树 | **app 与助手共用一份**；普通权限读不到别的用户（含 root）的进程，见第六节 |
| `Shared/ProcessGuard.swift` | 强杀保护名单与「该杀谁」的裁决 | 全项目第二危险的代码；名单只许硬编码，不接受任何参数覆盖 |
| `Shared/TerminationReport.swift` | 强杀结果的结构与编解码 | 协议 payload 是 `[String:String]`，中文与分隔符都要能往返 |
| `Shared/ServerModeIdlePolicy.swift` | 服务器模式空闲判定的纯逻辑（阶段 + 判定） | 抽出来是为了能单测；改语义要同步 `scripts/test-servermode-fsm.swift` |
| `Shared/IdleTime.swift` | 读内核空闲时间（`IOHIDSystem.HIDIdleTime`） | 持有 noidle 断言时 powerd 可能不累加该计数器，见 `docs/gotchas.md` 第 17 节 |
| `Shared/NgAcceleratorMetrics.swift` | GPU / NPU 使用率的模型与解码（纯逻辑） | 读不到就是 nil，不许填 0；实测记录见 `docs/notes.md` 的 v1.11.1 一节 |
| `DeepSleep/Core/NgAcceleratorReader.swift` | 读 IOKit `IOAccelerator` 的 `PerformanceStatistics`（GPU）；找 ANE 节点（NPU） | 普通权限就能读，不需要特权助手，所以协议里没有新增命令；NPU 在 macOS 上读不到 |
| `DeepSleep/Core/ServerModeController.swift` | 服务器模式状态机：首次 / 超时关屏、全程 tick、双模式空闲检测 | 首次与超时关屏共用 `performSleepAndLock`；tick 全程不停 |
| `DeepSleep/Core/SleepController.swift` | 核心状态机：意图合并、对账、日志、CLI 状态输出 | 全项目最核心的文件，改动前先读本节 3.1–3.3 |
| `DeepSleep/Core/PowerWatcher.swift` | 电源事件监听（睡前拦截 + 唤醒后对账） | 拦截窗口里有兜底超时，别去掉 |
| `DeepSleep/Core/PowerActivityMonitor.swift` | 外部活动：断言持有者、设置改动、抢控制权程序 | 抢控制权检测宁可漏报不误报 |
| `DeepSleep/Views/ActivityView.swift` | 活动页：外部活动、服务日志、运行日志三个页签 | 侧边栏维护组只放一个「活动」入口；旧路由映射到页签 |
| `DeepSleep/Core/SDMDownloadService.swift` | SuperDownloadManager 多线程下载：本机 HTTP API、任务轮询、取消与清理 | 内置下载器与 SDM 共用同一套大小与摘要校验；SDM 连续失败两次才回退内置下载 |
| `DeepSleep/Core/DevPHPExtensions.swift` | PHP 源码编译的可选扩展清单与说明 | 预编译版本不受影响；扩展对应的库由 `DevToolsSourceBuilder` 自动编译 |
| `DeepSleepCLI/` | 独立的 `deepsleep` 命令行工具，嵌入 `Contents/MacOS/deepsleep` | 复用 `ControlProtocol` 与 `DeepSleepMCP/ControlCatalog.swift`，方法数与控制路由保持一致 |
| `DeepSleep/Core/AutomationRule.swift` / `AutomationEngine.swift` | 自动化规则模型与求值 | 规则只表达意图，不直接操作断言 |
| `DeepSleep/Core/QuickQuit.swift` | 快速退出引擎：目标名单、解析、双路执行、演练 | app 侧与助手侧**各自独立算一遍**，不合并两边的猜测 |
| `DeepSleep/Core/AudioControlModels.swift` | 音频控制的纯逻辑：增益曲线、clamp、同 bundleID 合并、存储键 | 增益**上限必须锁在 1.0** —— 放大会削波；改语义要同步 `scripts/test-audio-control.swift` |
| `DeepSleep/Core/AudioControlEngine.swift` | 单个应用的音频引擎：process tap + 聚合设备 + IOProc + vDSP 增益 | **IOProc 里不许有锁、分配、Swift 堆操作**；tap 是 muted-when-tapped，进程死掉前必须显式 `stop()` |
| `DeepSleep/Core/AudioControlManager.swift` | 音频控制管理器：发现输出进程、启停引擎、持久化 | 实验性功能，默认关闭；退出路径上必须调 `shutdownForAppExit()` |
| `DeepSleep/Core/GlobalHotkey.swift` | 全局快捷键（Carbon `RegisterEventHotKey`） | 不要换成 `NSEvent` 全局监听，那需要「输入监控」权限 |
| `DeepSleep/Core/URLCommands.swift` | `deepsleep://` 命令表与解析 | 命令表是界面说明、`--automation` 与文档的单一来源 |
| `DeepSleep/Intents/DeepSleepIntents.swift` | App Intents（Siri / 快捷指令 / 聚焦） | 每个 intent 先 `ensureReady()`；复用应用内方法，不绕过授权 |
| `DeepSleep/Intents/DeepSleepAppShortcuts.swift` | App Shortcuts 短语与展示目录 | 短语是编译期常量、必须含 `\(.applicationName)`；两份短语由 check-docs 逐条比对 |
| `DeepSleep/Core/UpdateManager.swift` | 应用自更新：检查、校验、替换 | 回滚分支不要删目标路径 |
| `DeepSleep/Core/BackupModels.swift` | 备份分类、设置、清单、定时计算与备份库列表 | 备份清单带格式标识与版本；保留份数下限 1 |
| `DeepSleep/Core/BackupArchive.swift` | 备份快照收集、ZIP 打包/解包、清单校验与恢复写回 | ZIP 用 `/usr/bin/ditto` 生成与解压，备份文件权限 0600；恢复整目录先落到同目录临时项再替换 |
| `DeepSleep/Core/BackupService.swift` | 备份服务：手动/定时备份、自动清理、导出/导入/恢复 | 备份/恢复数据库前通过注入闭包暂停与恢复服务；恢复开发者工具内容前调用停止钩子 |
| `DeepSleep/Core/BackupService+App.swift` | 应用内 `BackupCenter.shared` 与开发者工具/证书中心/偏好设置钩子 | 界面只访问 `BackupCenter.shared`；测试用注入闭包不碰真实钥匙串与服务 |
| `DeepSleep/Core/HelperVersionManager.swift` | 助手版本状态与触发自我更新 | 判据是内容摘要 |
| `DeepSleep/AIKeepAlive/` | AI 保活：每日定时给订阅制 AI 服务发极短请求，维持滚动使用窗口 | **不依赖 `LLMGateway/`** —— 网关随时可能被移除，保活必须自己带 HTTP / Keychain / 错误类型；`scripts/check-keepalive-isolation.py` 守着这条线 |
| `DeepSleep/LLMGateway/` | Token 监控 + 本地 LLM 网关（v1.5.0 新增） | **当前不参与编译**（`project.yml` 的 `excludes`）—— 功能已对用户完全隐藏，源码保留待定去留 |
| `DeepSleep/Privileged/HelperClient.swift` | socket 客户端、`probe()` | `Probe` 是结构体，加字段比改元组便宜 |
| `DeepSleep/Privileged/HelperInstaller.swift` | 一次性安装 / 卸载 | 路径常量在 `HelperConstants`，脚本从环境变量取 |
| `DeepSleep/Auth/BiometricAuth.swift` | Touch ID 授权封装 | — |
| `DeepSleep/Windows/` | 菜单栏图标、窗口与 Dock 图标策略 | 菜单栏用 AppKit 手搭，原因见下 |
| `DeepSleep/Views/` | SwiftUI 界面 | 不在用户可见 UI 里写开发笔记 |
| `DeepSleep/Views/DesignSystem.swift` | 设计令牌：间距、圆角、语义色、卡片与玻璃容器 | **页面里不许出现字面量的间距与圆角** —— 全部走这里的 `DS.*`；规格见 `docs/ui-spec-2026-refresh.md` |
| `DeepSleep/Views/Components.swift` | 跨页共用组件（卡片、标签、状态胶囊、指标块、空态） | 组件签名向后兼容：`content` 永远是最后一个参数，否则所有尾随闭包调用点会错位 |
| `DeepSleep/Views/QuickQuitView.swift` | 快速退出页：快捷键录制、名单管理、演练与结果 | 受保护的应用不出现在候选列表里 |
| `DeepSleep/AppDelegate.swift` | 生命周期 + 命令行接口 + URL 入口 | 加 CLI 参数要同步 `README.md` 与本文档 |
| `DeepSleep/Resources/install-helper.sh` / `uninstall-helper.sh` | 以 root 运行的脚本 | 单独成文件以便 `sh -n` 检查；路径全靠环境变量传入 |
| `DeepSleepHelper/main.swift` | 助手主循环与命令分发 | 只接受固定命令枚举 |
| `DeepSleepHelper/SelfUpdate.swift` | 助手替换自己 | 四条校验，去掉任何一条都是提权漏洞 |

**菜单栏为什么不用 SwiftUI 的 `MenuBarExtra`：** 它的点击一律弹出自己的面板，
**无法区分左右键**，做不到「左键打开界面、右键弹设置」。所以用 AppKit 的
`NSStatusItem` 手动搭。菜单每次弹出都重新构建，因此勾选状态永远是当下的真实状态。

---

## 五、关键常量

都在 `HelperConstants` 与 `project.yml` 里，这里只列出来便于建立印象
（**具体值以代码为准，本文档不复制**）：

| 名称 | 含义 |
| --- | --- |
| `label` | launchd 标签，同时也是 plist 文件名主体 |
| `socketPath` | 助手监听的 UNIX socket |
| `installedHelperPath` | 助手在系统内的安装路径 |
| `launchDaemonPath` | LaunchDaemon plist 路径 |
| `logPath` | 助手日志路径 |
| `protocolVersion` | 协议版本，双方不一致时拒绝通信 |
| `ProcessGuard.maximumTargetCount` | 一次快速退出能结束的进程数上限。**两侧共用同一个常量**，见第六节 |
| `HotkeyCombo.default` | 快速退出的默认快捷键（可在界面里录制修改） |
| `DeepSleepURL.scheme` | URL scheme |
| `DeepSleepShortcutCatalog.appNamePlaceholder` | 展示用短语里的应用名占位符（对应类型化短语里的 `\(.applicationName)`） |

进程名是 `com.skyc8266.deepsleep.helper`（**点号分隔**，`pgrep` 时别写成
`deepsleep-helper`，那是文件名的形式）。

Bundle ID：`com.skyc8266.deepsleep`。

---

## 六、自动化接入与快速退出

三件事：**Siri / 快捷指令**（App Intents）、**`deepsleep://` URL**
（自动操作 / AppleScript / shell）、**快速退出**（一个快捷键强杀选定的应用及其全部子进程）。

### 两条自动化通道，各自解决什么

| 通道 | 谁在用 | 为什么需要它 |
| --- | --- | --- |
| App Intents（`DeepSleep/Intents/`） | Siri、快捷指令、聚焦、控制中心 | macOS 上让 Siri 认得一个应用**只有这一条**原生路径 |
| `deepsleep://` URL（`DeepSleep/Core/URLCommands.swift`） | 自动操作（Automator）、AppleScript 的 `open location`、任何能跑 shell 的地方 | 覆盖面最广，而且是**唯一可靠的重复调用通道** |

为什么不能只靠 `open -a "Deep Sleep" --args ...`：那条路只在**首次启动**时生效
（macOS 单实例行为，见 [gotchas.md](gotchas.md) 第 9 条）。URL 每次都能送到正在运行的那个实例，
这也是 URL 通道存在的主要理由。

独立的 `deepsleep` 命令行（`DeepSleepCLI/`，嵌在 `Contents/MacOS/deepsleep`）通过控制协议连接正在运行的应用，
覆盖 MCP 暴露的全部控制方法：`methods` / `describe` 可列出与查看参数，`call` 可直接调用控制目录里的任意方法。

### Intent 的三条实现约定

1. 每个 intent 先 `await SleepController.shared.ensureReady()`。系统可能先把应用拉起来、
   紧接着执行 intent，不等待就会读到中间状态（表现是「说了但没生效」）。
2. intent 里**复用应用内已有的方法**（`hold` / `releaseAllAssertions` / `setSleepDisabled` …），
   所以「完全控制」与逐次确认这些规则在 Siri 通道上同样成立，绕不过去。
3. `perform()` 用 `onMain { }` 桥到 MainActor，**不要**给 intent 加 `@MainActor`
   （会引发协议一致性的隔离告警）。`supportedModes = .background`，
   `openAppWhenRun` 在 macOS 26 已废弃。

### URL 命令一览

命令表只有一份：`DeepSleepURL.commands`。界面里的说明区块、`--automation` 的自检输出、
以及 `scripts/check-docs.py` 的比对都读它。**加命令要同步这张表**
（连同这一节的标题一起，标题也是检查依据，别改）。

| 命令 | 用途 |
| --- | --- |
| `hold` | 保持清醒。`kind` 逗号分隔（`idle-system` / `display` / `system` / `lid` / `all`），`minutes` 可选时长 |
| `release` | 释放全部保持 |
| `status` | 把当前状态显示在界面上，并写进日志 |
| `sleep-now` | 立即进入睡眠 |
| `wake` | 排定定时唤醒。`in` 为分钟数，或 `at=HH:mm` |
| `cancel-wake` | 取消已排定的唤醒 |
| `disable-sleep` | 完全禁止（`value=1`）或恢复（`value=0`）系统睡眠，需要完全控制 |
| `quick-quit` | 强制退出选定的应用。加 `dry-run=1` 只演练不执行 |
| `show` | 打开主界面 |
| `server-mode` | 开启（`value=1`）或关闭（`value=0`）服务器模式，需要完全控制 |
| `nice` | 把 pid 的 nice 设为 `value`（[-20, 19]）；系统进程会被助手拒绝 |
| `hosts-read` | 读取 `/etc/hosts` 当前内容并把全文塞进日志（需先启用完全控制） |
| `hosts-write` | 用 `content=` 整体覆盖 `/etc/hosts`；调用方必须在 hosts 编辑白名单内 |
| `hosts-editors` | 替换「谁能改 hosts」白名单；`uids=1,2`、`names=a,b`（任一可省，省略 = 保留现有值） |
| `quarantine-scan` | 扫描 `path=~/Downloads` 下所有带 quarantine 属性的文件（递归、不含隐藏） |
| `quarantine-clear` | 清除 `path=~/Downloads` 下所有文件的 quarantine 属性 |

无法识别的命令会被拒绝并提示「可用命令见 `--automation`」，不会静默忽略。

### 快速退出：两层裁决，两个执行通道

一次快速退出的完整流程：

```
按快捷键 ⌥⇧⌘H（或菜单 / 界面按钮 / URL / 快捷指令）
  ├─ 需要身份确认时先要 Touch ID（默认关，可在界面打开）
  ├─ 按 bundle id 找出每个目标的全部实例 → 得到「根 pid」
  ├─ ProcessGuard.plan(roots:in:) 用一份进程快照算出：
  │     ├─ targets：该结束的进程，**子进程排在父进程之前**
  │     └─ refusals：受保护而跳过的进程（含理由原文）
  ├─ 有特权助手 → 把**根 pid 列表**交给助手；助手自己再抓快照、再算一遍
  └─ 助手不可达 → 退回本进程权限执行，并在结果里说明降级
```

**助手为什么要自己重算一遍**：「应用算错了」和「有人伪造了一个应用」是同一类风险。
两条路径共用 `Shared/ProcessGuard.swift` 的同一份实现，但各自独立调用 ——
助手只接受 pid 作为「待考察对象」，不接受任何裁决结论。

保护名单的三条性质：

- 名单硬编码，**不接受任何参数覆盖**；命中即拒绝，没有开关能绕过。
- 命中的进程**连同它的整棵子树**一起跳过（保护名单里的都是会话/系统关键进程，
  「杀掉系统关键进程的子进程」不是任何人想要的语义）。
- `pid <= 1` 与调用方自己无条件拒绝 —— 这一条不依赖名单是否正确。

杀死方式是直接 `SIGKILL`，**不假装优雅**：macOS 上的 Cocoa 应用收到 `SIGTERM`
并不会走保存流程（系统自己「退出应用程序」时用的是 AppleEvent `quit`），
所以「先 TERM 再 KILL」在这里买不到任何东西，只是多等几秒。

超过 `ProcessGuard.maximumTargetCount` 时**整体取消**，而不是「杀一部分」。
这个上限是两侧共用的常量 —— 否则会出现「助手因为超限整体拒绝、应用却退回本地照样执行」
的分裂行为。

### 受保护的系统进程（快速退出的硬名单）

`Shared/ProcessGuard.swift` 里的硬名单。**这张表与代码由 `scripts/check-docs.py` 逐条比对**，
只改一处会被检查拦下。匹配规则：进程名取 `p_comm` 并转小写后比对；
bundle id 从可执行文件路径反查（结果带缓存）。

| 分组 | 值 |
| --- | --- |
| 内核与启动 | `launchd`、`kernel_task`、`watchdogd` |
| 会话与界面 | `windowserver`、`loginwindow`、`dock`、`finder`、`systemuiserver`、`controlcenter`、`notificationcenter`、`notificationcenterui`、`spotlight`、`universalcontrol` |
| 电源与散热 | `powerd`、`thermald`、`thermalmonitord` |
| 安全与权限 | `securityd`、`tccd`、`authd`、`syspolicyd`、`amfid` |
| 注册、通知与偏好 | `launchservicesd`、`runningboardd`、`distnoted`、`coreservicesd`、`sharedfilelistd`、`cfprefsd`、`usernoted`、`notifyd`、`pboard` |
| 目录服务与配置 | `opendirectoryd`、`configd` |
| 磁盘与元数据 | `diskarbitrationd`、`fseventsd`、`mds`、`mds_stores`、`mdworker`、`mdworker_shared` |
| 网络 | `mdnsresponder`、`nehelper`、`nesessionmanager` |
| 音频与蓝牙 | `coreaudiod`、`bluetoothd` |
| 日志与诊断 | `logd`、`syslogd` |
| 本应用自己 | `deep sleep`、`deepsleep-helper` |
| bundle id | `com.apple.finder`、`com.apple.dock`、`com.apple.WindowServer`、`com.apple.loginwindow`、`com.apple.SystemUIServer`、`com.apple.controlcenter`、`com.apple.notificationcenterui`、`com.apple.Spotlight`、`com.apple.systempreferences`、`com.apple.SecurityAgent`、`com.apple.CoreServicesUIAgent`、`com.skyc8266.deepsleep`、`com.skyc8266.deepsleep.helper` |

名单之外的一切都可以结束，包括 `bash`、`python3`、终端里跑的东西 ——
「不能杀系统进程」不等于「什么都不敢杀」，否则这个功能就没有意义了。

### 系统监控：CPU/RAM 过载 + 单进程 RAM 超阈 + 开机自启

v1.4.0 / 1.4.1 的被动观测能力。

- **判定在主应用，执行走特权助手**。抓进程数据不需要权限；需要权限的是 `SIGSTOP` / `SIGKILL`。
- **新增的三条助手命令仍走保护名单**。`suspendProcesses` / `killProcesses` 用 `ProcessGuard.refusalReason(for:)` 验传入的 pid，命中记 `refused`。
- **CPU% 用 whole-CPU 口径**：100% = 全机所有核都跑满；50% = 一半在用。`hw.ncpu` 拿核心数。不按核心数叠加。
- **单进程 RAM 超阈**：某个进程 RSS ≥ 用户设定字节数（默认 4 GB）立刻报警，不等持续。

数据流：

```
Timer.scheduledTimer(every: sampleIntervalSeconds)
  └─ ProcessStatsProvider.fetchStats()
       ├─ 累计 RAM/CPU% 持续超阈 → AlertWindow + Notifier（过载）
       └─ 任一进程 RSS ≥ 阈值 → AlertWindow + Notifier（单进程 RAM）
```

开机自启（与监控一起发布，逻辑独立）：

- 写 `~/Library/LaunchAgents/com.skyc8266.deepsleep.plist`，`RunAtLoad=true`。
- **`KeepAlive=false`**：用户主动退出不会被强行唤起。
- 写 plist 不需要 root，不依赖「完全控制」。
- `--autostart` 参数让应用区分「用户手动开」与「自启动」，自启动不抢主窗口焦点。

完全卸载：

- 撤销断言 → 恢复 `disablesleep` → 清理应用配置（Prefs / Caches / Application Support / Saved State / Logs）→ 卸载助手 → 删自启 plist → 删 .app → 退出应用。
- 助手不可达不算失败。
- `.app` 路径白名单：不能是 `/`、`/Applications`、或任何含 `LaunchAgents` 的路径。
- 配置清理也走路径白名单（不能越出 `~/Library`）。

---

## 七、启动与退出时序

**启动：**

```
应用启动
  ├─ 读 UserDefaults 恢复用户设置
  ├─ SleepController.beginBootstrap()      ← 登记「正在启动」，不等它
  └─ Task：
        await SleepController.ensureReady()  ← 闸门，等启动流程跑完
        ├─ 创建菜单栏图标并接线菜单
        ├─ QuickQuitEngine.activate()      ← 注册全局快捷键
        └─ 处理命令行参数（--quick-quit / --automation / --hotkey-status …）

SleepController.bootstrap()
  ├─ 连接 socket，probe() 助手
  ├─ 启动 3 秒对账循环
  ├─ 接入 HelperVersionManager（此后每约 1 分钟检查一次助手）
  ├─ PowerWatcher 注册电源事件
  └─ 15 秒后触发一次应用更新检查
```

`beginBootstrap()` / `ensureReady()` 是给**外部入口**准备的闸门：Siri 的 intent、
`deepsleep://`、命令行参数都可能在启动流程跑完之前到达（系统会先把应用拉起来再送事件），
没有闸门就会读到中间状态 —— 表现为「说了、点了却什么都没发生」。
`ensureReady()` 自己会兜底启动，重复调用是安全的，因此每个外部入口都可以直接 `await` 它。

**退出：**

```
退出
  ├─ 释放本进程持有的全部断言（含取消「N 分钟后自动释放」的定时器）
  ├─ 停掉对账 / 倒计时定时器、PowerWatcher、自动化引擎
  ├─ 若本应用开过 disablesleep → 恢复系统默认
  └─ 走正常 AppKit 退出路径
```

**助手被重启时**（崩溃、`launchctl kickstart`、系统更新）：
新进程不持有任何断言，而旧断言已随旧进程消失。`auditHelperProcess()`
会在下一轮对账中发现这件事并重建断言。

---

## 八、相关文档

- 改动时要同步什么 → [README.md](README.md) 的两张表
- 具体怎么改 → [maintenance.md](maintenance.md)
- 怎么发版 → [release.md](release.md)
- 为什么某段代码不能写简单些 → [gotchas.md](gotchas.md)
- 哪些是实测、哪些不是 → [notes.md](notes.md)
