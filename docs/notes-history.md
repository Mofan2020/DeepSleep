# DeepSleep 版本流水（归档）

v1.2.0 ~ v1.12.0 与 2026-11-16 ~ 2026-12-20 的逐版实施记录（2026-11-26 第一次拆出，2026-12-21 再次精简 `notes.md` 时并入后半段）。
**当前状态与设计决策看 [notes.md](notes.md)**——那里的「已实测的项目与证据」
「未实测的项目与原因」「设计决策记录」是改代码前要看的。

拆分的理由：改 DeepSleep 要读的是「现在是什么样」和「当初为什么这么定」，
不是从 v1.2.0 一路读上来。

---

## 更新机制的设计决策（1.2.0）

### 版本比较为什么不直接用字符串

`"1.10.0" < "1.9.0"` 在字符串比较下是 `true` —— 方向一错，行为就是
「有新版本却认为没有」，或者更糟的「认为有更新但装不上，每次启动重装一遍」。
所以提取成 `Shared/Version.swift` 按数字段逐段比较，并配了回归测试
`scripts/test-version-compare.swift`。

一条同样重要的约定：**解析失败返回 nil，调用方必须当作「无法判断」，
绝不能当作「有更新」**。宁可漏更新一次，也不能陷入循环。

### 「不相等」是个危险的判据

两处版本判断都刻意用**严格**比较，而不是「不相等」：

- 应用更新：`候选 > 当前` 才装
- 助手更新：`已安装 < 内置` 才更

如果用「不相等」，那么当应用版本比已安装的组件旧时（回退安装、或用户手动换了
历史版本），就会反复降级再升级，永远停不下来。相等也不该重装 —— 没有意义，
而且一旦把「相等」也算作需要更新，就成了每次都重装一遍。

### 防循环的三道防线（助手更新）

1. 判据用**内容摘要是否相同**，不是版本号、也不是构建号
2. 每次应用运行**最多尝试一次**自动更新，失败即停手，留给下次启动
3. 更新后必须**重新探测到新摘要**才算成功；确认不到就记失败，不重试

第 3 条容易被省掉，但省掉它的话，更新实际没成功时应用仍会宣称成功，
用户看到「更新了但版本没变」—— 这是最难排查的一类问题。

### 为什么判据是摘要而不是版本号

最初用的是「应用侧维护一个构建序号，改助手代码就 +1」。它有两个问题：

1. **依赖人记得改。** 忘改就是「明明修好了却不更新」；改错（跳号后又引用旧值）
   就是「每次启动都更新一遍」。任何需要人手动维护的判据都有这个毛病。
2. **不精确。** 只改了应用代码、没动助手时，版本号判据会认为助手要更新 ——
   白下载一次、重启一次进程，什么都没变。

改成比对**两份二进制的内容摘要**后两个问题一起消失：不需要维护任何数字，
而且「助手代码有没有变」正是真正要问的问题。它同时天然收敛 ——
替换成功后两边摘要必然一致，下一次不会再触发，不存在来回替换的循环。

### 拉 Release 不能只用 /releases/latest

那个接口**不返回预发布版本**。本仓库的发布习惯是标 Pre-release，
于是第一次实测时得到的是 `HTTP 404` —— 而仓库里明明有 Release。

教训是「404 不等于资源不存在」：接口语义（只返回正式版）与使用场景
（自己的仓库全是预发布）不匹配时，同样会 404。

现在改成拉 `releases?per_page=30`，丢掉草稿、保留预发布，
再用版本号比较自己挑最高的一条。

### 为什么让助手自己替换自己

更新助手需要 root。如果每次都走 `osascript ... with administrator privileges`，
用户每升一版就要输一次管理员密码 —— 而助手本来就以 root 常驻，
让它自己替换自己、再由 launchd 拉起，这一步就能彻底免掉。

代价是 `updateSelf` 成了全项目权限最高的路径（它能把一个 root 二进制写进
`/Library`），因此加了四条硬校验，逐条有测试覆盖：

1. 来源必须是 `Deep Sleep.app` 内部的助手路径（固定相对路径）
2. 那个 `.app` 的 `CFBundleIdentifier` 必须是 `com.skyc8266.deepsleep`
3. SHA-256 必须与调用方给的一致
4. 内容摘要不能与当前这份完全相同

第 1、2 条是为了挡住「本地用户随便指一个二进制让它提权安装」。
socket 只对登录用户开放，但这不代表可以放开任意路径。

### 检测到冲突之后：不解决，只呈现

「外部活动」页会点名其他会改电源设置的程序，但**Deep Sleep 不会去动它们**。
别的软件怎么配置系统是用户自己的事；应用的职责是让用户知道发生了什么，
然后继续保证自己那一份。

对账（`auditExternalState`）纠正的范围也是刻意收窄的：

| 状态 | 是否纠正 | 原因 |
| --- | --- | --- |
| 本地 / 远程断言 | 是 | 阻止睡眠的主力；助手重启会丢，必须重建 |
| `disablesleep` | 是 | 用户开着「完全禁止睡眠」时，被改掉等于功能失效 |
| `sleep` / `displaysleep` 等其他键 | 否 | 用户与系统的正常配置范围，不该被单方面改回去 |

### 应用替换为什么需要一个独立脚本

替换「正在运行的自己」必须先退出自己，而进程一退出就没有代码能继续执行了，
所以这一步只能交给外部进程。脚本写在临时目录而不是 `.app` 内部 ——
`.app` 正是要被替换的对象。

脚本的回滚分支里**刻意没有 `rm -rf "$TARGET"`**。最初的写法是「清干净再放」，
看上去更稳妥，实际是：如果「挪走旧版本」那一步失败（磁盘满、权限不足），
`rm -rf` 会把用户的应用直接删掉，而回滚又因为备份根本不存在而同样失败 ——
应用就彻底没了。是 `--update-script` 这个 dry-run 出口在开发期把它暴露出来的，
所以这个出口保留了下来，不是调试残留。

### 关于「谁改了 disablesleep」的最终结论

排查中一度把它归因成「plist 被外部程序改写」，这个推断是**错的** ——
实测发现 `disablesleep` 变化时 `/Library/Preferences/com.apple.PowerManagement.plist`
的 mtime 可以完全不动，说明它并不存在那个 plist 里。

用「20 分钟每 10 秒采样」的观察脚本才抓到真实变化：

```
[20:00:36] SleepDisabled -> 1
[20:06:09] SleepDisabled -> 0     ← 此刻 plist mtime 仍是 20:00:13
```

对应时刻助手日志里**只有心跳查询**，历史上 `enabled: 0` 出现次数为 **0** ——
确认不是 Deep Sleep 改的。同期系统日志给出线索：

```
2026-09-27 20:05:30 AlDente[1834] ... name=com.apple.iokit.powerdxpc   ← 每 2 秒一次
2026-09-27 20:06:07 powerd: [com.apple.powerd:pmSettings] Energy Saver Prefs have changed
```

而 AlDente 的二进制里直接含 `completelyDisableSleep` / `isSleepDisabled` /
`Failed to execute pmset command:`，并调用 `pmset`。

**结论**：这个冲突是真实的，不是 Deep Sleep 的错觉。但要区分两件事 ——
「日志每 3 秒报一次被改回」是**自身 bug**（TAB 解析，见 README 的修复记录），
而「系统值确实被改过」是**外部干预**（AlDente）。前者已修，
后者靠对账纠正，并且现在能在「外部活动」页与 `--rivals` 看到检测结果。

归因的诚实边界：仍无法指名「是谁写进去的那个值」——
macOS 没有公开 API 提供这个信息。`--rivals` 给的是
「这个程序具备改电源设置的能力，且当前在运行」，而不是「就是它改的」。
这两句话不能混为一谈。

## 自动化接入与快速退出（1.3.0）

### 为什么是 App Intents + URL 两条通道，而不是二选一

| 通道 | 覆盖 | 为什么不能只用它 |
| --- | --- | --- |
| App Intents | Siri、快捷指令、聚焦、控制中心 | 在 macOS 上让 Siri 认得一个应用**只有这一条**原生路径，但它在「自动操作」与脚本里不好用 |
| `deepsleep://` URL | 自动操作、AppleScript `open location`、任何 shell | 语音入口给不了；URL 也拿不到返回值 |

`open -a … --args …` 看起来最省事，但**只在首次启动生效**（macOS 单实例机制），
重复调用会被静默忽略 —— 这一点在 gotchas 第 9 条里已经记过。
URL 每次都能送到正在运行的那个实例，所以「脚本化持续控制」只能靠它。

### 设计决策

1. **保护名单与裁决放 `Shared/`，两侧独立调用。** 同一份实现编译进应用和助手，
   但助手**只接受 pid**，自己重算一遍。理由：「应用算错了」与「有人伪造了一个应用」
   是同一类风险，信任调用方的结论等于把安全边界交给调用方。
2. **直接 `SIGKILL`，不假装优雅。** macOS 上的 Cocoa 应用收到 `SIGTERM` 不会走保存流程
   （系统自己「退出应用程序」用的是 AppleEvent `quit`）。「先 TERM 再 KILL」在这里
   买不到任何东西，只多等几秒 —— 与其做个假的优雅，不如把「强制」写在功能名里。
3. **保护命中要连整棵子树一起跳过。** 名单里的都是会话/系统关键进程，
   「杀掉系统关键进程的子进程」不是任何人想要的语义。
4. **进程数上限两侧共用同一个常量。** 否则会出现「助手因为超限整体拒绝、
   应用却退回本地照样执行」的分裂行为 —— 一个安全限制被另一条路径绕过。
5. **全局快捷键用 Carbon `RegisterEventHotKey`。** 不要「输入监控」权限，
   代价是写法老派（详见 gotchas 20）。
6. **「读不到」要当成一种结果上报。** 普通权限读不到 root 的进程，
   若当成「进程不存在」静默跳过，用户看到的是「按了没反应、也没有原因」（gotchas 19）。
7. **目标按 bundle id 解析出该应用的全部实例**，不是只取一个 pid ——
   多开的应用（比如两个浏览器窗口进程组）要一起结束。
8. **受保护的应用不出现在候选列表里。** 让人先选中、按键时才被拒是更差的体验。
9. **每个 intent 先 `ensureReady()`。** 系统可能先把应用拉起来再执行 intent，
   没有闸门就会读到中间状态，表现是「说了但没生效」。

### 实测记录（含被测试抓出来的 bug）

**回归测试第一次跑就抓出两个真 bug**（这正是「不要只看代码」的价值）：

| bug | 现象 | 根因 |
| --- | --- | --- |
| 受保护进程的**子进程**仍会被杀 | 计划里出现 pid 103（受保护进程 102 的子进程） | 递归函数把「跳过数量」当返回值，但子树里的节点仍被塞进了 `kept`；现在改为命中即调用 `blockSubtree()` 只标记不收集 |
| 快照里找不到的 pid 被**静默忽略** | 结果里既不杀也不解释 | 把「读不到」当成了「已退出」。现在记为拒绝项并说明原因 |

修完后 60 余条断言全绿（含真实进程快照、真实结束一棵进程树并由内核确认已消失）。

**端到端（经特权助手，root）**：探针应用 + 3 个子进程 → 全部结束；
客户端把两个根 pid 一起交给助手时，助手独立重算并**拒绝了那个伪装成 `Finder` 的进程**：

```
[helper] ← terminateProcesses ["pids": "98567,98563"]
[helper] terminate 根进程=2 目标=4 已退出=4 受保护=1 失败=0
```

被拒绝的那份进程**在事后仍然存活**（`ps` 确认）—— 这才叫「保护生效」，
而不是「代码里写了名单」。

**其它实测**：

- `--dry-run` 只列计划：`快速退出演练 —— 已退出 0 个进程，受保护跳过 1 个`，没有进程消失
- `deepsleep://release` / `deepsleep://status` 生效；`deepsleep://hold?kind=everything`
  因 `everything` 不是合法的 `kind` 被拒绝并给出可用值（`all` / `lid` 才是「连合盖也不睡」）
- App Intents 元数据：`Metadata.appintents/extract.actionsdata` 里 8 个 intent、8 组短语
- 快捷键注册：不需要辅助功能权限即可注册成功
- **信息性观测**：非 root 的进程快照 351 项里 uid=0 的有 0 项 —— 这条写进回归测试的输出，
  用来提醒后来的人「应用侧看不到 root 进程」是**预期**，不是 bug

**开发期踩到的坑**（都已写进 [gotchas.md](gotchas.md)）：
同时跑两份实例会导致助手断言被来回抢（第 16 条）；造探针不能用 `cp /bin/sleep`
或脚本（第 17 条）；App Shortcuts 的两条编译期规则与 macOS 上不存在的 API（第 18 条）；
界面文案里的 `\\(` 会原样显示（第 21 条，被用户当场发现后修掉，并加了机器检查）。

### 没动的与原因

- **没做「优雅退出」（先 `SIGTERM` 再 `SIGKILL`）**：见上面第 2 条决策。
- **没做按路径的保护规则**：用户明确「保护规则只用硬名单」。
- **保护名单不给用户编辑**：这不是偏好设置，而是安全边界 ——
  配置错误等于把系统赔进去。要改就改代码，并同步文档与测试。
- **没做「冲突解决」（发现别的程序在抢电源设置就去关掉它）**：沿用 1.2.0 的立场 ——
  只呈现，不解决。
- **URL 不回传结果**：URL 是单向通道。要读结果看界面横幅、日志，或 `--status`。
- **只按 app bundle id 组织目标**，没做「按进程名批量杀」：后者很容易被误用成
  「杀光所有 python」这类操作。
- **短语只有中文**：与界面语言一致；加英文短语要同步两处（编译期短语 + 展示目录）并过 check-docs。
- **没做 Siri 的「排定唤醒」参数化对话**（例如「明天 7 点唤醒我」）：
  当前 `ScheduleWakeIntent` 用固定时长/时刻参数，自然语言时间表达留给快捷指令去拼。

---

## 助手更新路径的反馈缺失（1.3.1）

### 用户报的现象

> 检测到助手版本不同时，点「立即检查并更新」的确检测了，但没有弹出对话框
> 提示版本差异并要我选择是否更新（也没做实际的更新操作）。更新目前似乎只能
> 去「完全控制」中点停用并卸载、重新安装助手才能更新/降级。

### 根因

两个问题叠在一起：

1. **自动路径的次数闸门把手动点击也锁住了。** `checkAndUpdateIfNeeded()` 里
   `guard attemptsThisRun < maxAttemptsPerRun` 是给自动重试防循环用的，
   而它在启动后约 3 秒就被用掉了。用户点按钮时，差异检测照跑、状态文字照刷新，
   但更新时间被同一把锁挡掉，**且没有任何输出**。
2. **整条路径没有任何对话框。** 只有卡片上的一行状态文字，用户点了按钮却
   看不到「检测到了什么」和「下一步会发生什么」。

（这也是「更新只能靠卸载重装」这个印象的来源 —— 那条路其实只是给
「不认识 `updateSelf` 的旧版助手」准备的。）

### 修法

- 拆成两条入口：自动路径保持原样（带次数限制）；手动入口新增
  `refresh()`（只看不动）+ `updateNow()`（真正更新），**不受次数限制**、只防连点。
- 界面：发现差异先弹确认框（列出两边的短摘要、说明会重启助手），确认后再更新，
  结束一律弹结果框。六个分支各有各的话：已更新 / 无需更新 / 需要重新授权安装 /
  未启用完全控制 / 助手无响应 / 失败（带原因）。
- 命令行：新增 `--helper-update`，走的是与界面完全相同的方法 ——
  这样这条路径可以被端到端验证，不必靠点按钮。
- `--helper-update` 会挂起本次运行的自动更新（手动接管），
  避免自动路径在替换进行到一半时也发一条 `updateSelf`。

### 实测（端到端，真实 root 助手）

Debug 与 Release 两个产物内置的助手摘要不同，正好互为「不同的一份」：

| 步骤 | 输出 | 内核/文件系统侧的事实 |
| --- | --- | --- |
| Debug 产物 `--helper-update` | `检查结果 —— 与内置版本不同（已装 528c1d1f → 内置 79d49d73）` + `助手已更新（摘要 79d49d73）` | `shasum` 确认 `/Library` 那份变成 79d49d73，助手 pid 7362 → 8427（确实重启了） |
| Release 产物 `--helper-update` | `与内置版本不同（526… → 528c1d1f）` + `助手已更新` | 换回 528c1d1f |
| 一致时再点一次 | `无需更新：助手与内置的那一份一致（摘要 528c1d1f）` | 助手未重启 |
| Release 产物 `--helper-version` | `助手版本状态 —— 与内置版本一致（528c1d1f）` | 证明「先探测再显示」修好了快照问题 |

第二行同时回答了「能不能降级/换回旧一份」：**可以**。判据只是「两份内容不同」，
不要求新的比旧的更新。

这条链路已固化成 `scripts/test-helper-update.sh`（它会真的替换已安装的助手）。

### 没动的与原因

- **没有把自动更新改成「先问再更新」**：`release.md` 承诺的是「全程不需要用户输密码」，
  自动替换是 1.2.1 起就有的设计。如果你希望连自动那次也要先问，
  把自动路径的 `performSelfUpdate` 换成「只提示 + 引导到手动入口」即可 ——
  一处改动，等你决定再动。
- **没有加进度条**：替换是秒级动作，进度条只会闪一下；
  按钮上的「正在更新…」+ 结果对话框已经够用。
- **没有为这条路径写单测**：它需要真实 socket 与 `/Library` 里那个 root 助手，
  属于端到端范畴 —— 所以用脚本固化，而不是硬塞进单测。

---

## 公开文案的整理（2026-10-01，未改代码）

### 起因

用户指出：README 与发布说明是别人来到这个项目第一眼看到的东西，
那种一眼就能看出是 AI 写的中文会让人失去耐心直接离开。

### 做了什么

- README 从 600 行压到 302 行，改成说明书结构：功能 → 命令行 → 外部活动 →
  权限与安全 → 更新 → 已知限制 → 自己构建 → 项目结构 → 开发文档。
  设计论证、修复记录、自测清单不在 README 里重复，它们本来就在 docs/ 里，
  逐项核对过：`pmset` 分隔符与日志重复两条 → gotchas 1 / 2；
  三层防护与日志裁剪策略 → architecture 3.2 / 3.7；菜单栏与 Dock → gotchas 8 / 9；
  assertion 命名与「先释放后申请」→ architecture 3.1 / notes
- 三份历史 Release 说明（v1.3.0 / v1.2.1 / v1.3.1）重写为条目式；
  v1.0.0 那句玩笑话保持原样
- `check-docs.py` 新增第 9 项检查（文案）：AI 味短语表、「不是……而是……」对偶句、
  长破折号数量上限 2。只查 README
- `test-check-docs.py` 增加两条负向用例，证明文案检查真的会拦（14 项全过）

### 没动的与原因

- **没有把发布说明纳入检查**：它存在 GitHub 上，不在仓库里，脚本够不着。
  改由 release.md 的「发布说明怎么写」约束
- **词表刻意短**：只列最容易识别的套话。一条总在冤枉正常句子的检查，
  最后一定会被人关掉，等于没有
- **docs/ 里的破折号没动**：那是给改代码的人看的，把「为什么」讲清楚比好看重要

---

## 后续可做

- 分发用的开发者签名与公证流程
- 跨零点时间段规则的边界测试（已有实现，缺自动化测试）
- 规则与 assertion 状态的持久化恢复（当前每次启动从空白开始）
- 菜单栏图标的可选样式（有人偏好用颜色区分「正在保持清醒」）

---

## v1.4.0：系统监控 + 开机自启 + 完全卸载（2026-10-07）

### 做了什么

- **Shared/ProcessStats.swift + Shared/ProcessSnapshot.swift**：进程统计快照的共享模型 + 助手侧的采样实现（proc_pidinfo(PROC_PIDTBSDINFO / PROC_PIDTASKINFO)）。`CPU%` 用两次采样差值，单位是纳秒（mach 绝对时间），转换系数 `/dt/1e7`。踩了一次坑：第一次写的 `/dt/100` 比真实大 2224 倍，test-process-snapshot 在 Apple Silicon 上抓到 222397% 直接修掉。
- **HelperProtocol v2**：新增 `getProcessStats` / `suspendProcesses` / `killProcesses`。三条命令仍走 `ProcessGuard.refusalReason`，挂起 / 杀掉监控场景的叶子节点不连带子树，但保护名单那一道闸不省。
- **ProcessStatsProvider / SystemMonitor / LeakDetector / AlertWindowController / SystemNotifier / MonitoringCoordinator**：监控的主干。LeakDetector 是纯函数 `evaluate(history:) -> LeakReport?`，单测覆盖稳定 / 锯齿 / 短尖峰 / 单调增长 / 阈值下限。AlertWindowController 红字置顶 + NSVisualEffectView.hudWindow 模糊背景，命中白名单的对话框只有关闭按钮。
- **AutoStartManager**：LaunchAgent plist。`RunAtLoad=true` / `KeepAlive=false`，后者刻意的，避免「关掉会再起」。
- **Uninstaller**：撤销断言 / 恢复 disablesleep / 卸助手 / 删 plist / 删 .app / 退出。`.app` 路径白名单防误删。

### 没动的与原因

- **没用 SMAppService**：任务决策时选了 LaunchAgent plist，写 plist 不需要 fork。
- **没默认自动冻结**：监控发现过载后必须用户显式打开「过载时自动冻结 Top 3」。
- **没引入 pressure API**：只看 RAM% 与累计 CPU%。

---

## v1.4.1：删内存泄漏 + CPU% 归一化 + 配置持久化（2026-10-07）

### 用户反馈

- 内存泄漏"绝对阈值 +50MB"在普通应用启动涨 200MB、游戏加载涨 5GB 时疯狂误报。判定没有「相对进程自身基准」的判定，砍掉。
- "启用系统监控"切页回来没保留、"保存设置"按钮没用 → 之前是 `@State + 内存里 struct`，没 UserDefaults。
- "最近事件"一直显示"无" → 通知发了但 UI 没订阅。
- 卸载页面没列清应用配置（prefs/caches/应用支持/日志）。

### 做了什么

- 删 LeakDetector.swift + 测试；SystemMonitor / MonitoringCoordinator / AlertWindowController / SystemNotifier 全部削掉 `.leak` 分支。
- `ProcessSnapshot.cpuPercent` 改成 whole-CPU：`perCore / coreCount`，锁 0–100。`hw.ncpu` 一次性缓存。
- 新增 `SingleProcessRAMEvent`：任一进程 RSS ≥ 用户阈值（默认 4 GB）立刻报警。
- `MonitorConfig` Codable + UserDefaults JSON 桥；`MonitoringView` `onChange(of: config)` 立即写盘，"保存设置"按钮取消。
- `SystemMonitor.lastEventDescription()` 暴露最近事件 + 时间戳，`MonitoringView` 用 `Timer.publish(every: 1)` 每秒拉一次。
- `Uninstaller.clearAppData()` 清 prefs / caches / application support / saved state / logs；`UninstallView` 操作列表 + Report 各加一行。

### 没动的与原因

- **没引入相对基准的内存泄漏判定**：用户说先不做了，等有更好的检测方法再说。
- **没改监控整体架构**：还是「判定主应用 + 执行走助手」，新增事件类型仍走同一套 AlertWindow + Notifier 流程。

---

## v1.4.2：CPU 温度监控（Apple SMC，2026-10-07）

### 用户反馈

- 系统过载监控的 RAM / CPU 只能反映软件行为，反映不出硬件状态。
  M2 笔记本在高负载时 CPU 温度经常 90°C+，但应用侧只看 CPU%，告警后用户
  也不知道「真的热」。需要一个能直接读硬件温度的分支。
- 「借鉴 iSMC 但不抄」是用户的明确决定：iSMC 是 GPL-3.0，DeepSleep 是 MIT，
  直接抄代码会污染 MIT。借鉴算法事实可以，但代码必须自己写，commit 与代码里
  都要标借鉴。

### 做了什么

- **协议层**：`HelperCommand` 新增 `getCPUTemperature`；`HelperConstants.protocolVersion`
  保持 v2 不升（`maintenance` 3.2 节明确「新增命令不需要升 protocolVersion」，
  旧助手遇新命令会回解码错误而非崩溃，保持兼容更好）。
- **helper 端**：`DeepSleepHelper/SMCTemperature.swift` 用纯 Swift 调 IOKit 读
  `TCMz` / `TCMb` / `TCDX`（`Platform: "Apple"` 的 M1+/M2/M3/M4 通用 key）。
  借鉴自 dkorunic/iSMC（GPL-3.0）的算法事实：
  - SMC IOKit 接口（`IOServiceMatching` + `IOServiceOpen` + `IOConnectCallStructMethod`）
  - fp/sp 字典 31 项（`spXY` = signed 16-bit、小数部分 Y 位，div=2^Y）
  - `flt` = LE Float32bits；`ioft` = LE int64/65536；`Ta0P` 例外按 sp78
  - 合理性窗口 [-100, 200] °C
  - 与 iSMC 的关系：**纯 Swift 重写**，不是 Go 源码的翻译；**没有 import iSMC，
    没有 copy 一行 Go 代码**；DeepSleep 仍是 MIT。
  - `main.swift` 的 `getCPUTemperature()` 是包装层，记日志 + 错误识别（区分
    「SMC 接口打不开」与「SMC 开了但所有 key 读不到」，后者是固件问题，
    返回 success=true + 空 payload，应用侧走「没数据」分支）。
- **Shared 层**：`Shared/CPUTemperatureSample.swift` 新数据模型（纯数据，
  helper 与应用共用），与 `ProcessStats` 同样用 `[String: String]` payload 通道。
  任一字段缺失 = 该值读不到，应用侧不要把缺失当作 0。
- **应用层**：`ProcessStatsProvider.fetchCPUTemperature()` 走协议层；
  新错误 `unsupportedHelper`（旧助手不识别该命令，识别后**静默降级**
  —— 不弹错误，把 `cpuTempEnabled` 置 false 落盘，避免每 15s 报错一次）。
- **监控集成**：`MonitorConfig` 新增 `cpuTempHighCelsius`（默认 90，0=禁用）
  + `cpuTempEnabled`；`MonitorEvent.cpuTemp`；每 5 个 tick 读一次 SMC（温度
  秒级缓变，15s 一次足够）；三个读数取最大值，≥ 阈值时 cooldown 5 分钟发一次。
- **告警层**：`AlertWindowController.presentCPUTemperature()` 弹窗只显示
  数据 + 「知道了」按钮；`SystemNotifier.notifyCPUTemperature()` 通知分类
  `DEEPSLEEP_CPU_TEMP_ALERT` 也只给「知道了」一个 action。**温度场景不冻结/不杀进程**：
  冻结不降温，且系统会自动调频，让用户自己决定处理方式。
- **UI**：`MonitoringView` 加 Slider（0-105°C，0=禁用）+ 单独 toggle；
  「状态」栏 `lastEventDescription` 已能自动显示 CPU 温度事件（走同一个 `describe`）。
- **测试**：`scripts/test-cpu-temperature-decode.swift` 24 例单测覆盖全部 fp/sp/flt/ioft
  类型 + CPUTemperatureSample round-trip；**本机解码算法 24/24 全过**。
  但 IOKit 连 SMC 本身需要 root 进程，普通进程单测连不上，所以这部分
  **只能在你装上新版 helper 之后真实运行验证**。整套 5 个 swiftc 单测 + check-docs
  + test-check-docs 全部 16/16 + 14/14 通过。
- **文档同步**：`architecture.md` 协议命令表 + `maintenance.md` 回归测试；
  `check-docs.py` 全部一致，`test-check-docs.py` 14/14 通过（含负向自测）。

### 没动的与原因

- **没升 `protocolVersion` 到 v3**：`maintenance` 3.2 节明确「新增命令不需要
  升 protocolVersion，旧助手遇新命令会回解码错误而非崩溃」—— 所以 `getCPUTemperature`
  仍跑在 v2 协议上，旧助手收到会回「unknown command」，应用侧用 `unsupportedHelper`
  静默降级。这与 maintenance 既定原则一致，新助手会自我升级到支持该命令。
- **没动 Shared/ 的运行时序**：用户 2026-10-06 明确「macOS 我已确认过」= macOS
  行为不能动。`CPUTemperatureSample` 是纯数据模型，无 IOKit 依赖，符合「只加不改」边界。
- **没引入相对基准的温度判定**：不同机型 SMC 报告的温度基准不同，绝对阈值够用。
- **没让 CPU 温度告警自动冻结进程**：温度问题不是杀进程能解决的——macOS 会自动
  调频，杀进程反而可能让用户误以为是「Deep Sleep 误判」。
- **没在 M2 本机验证 IOKit SMC 调用**：本机 Swift 普通进程调 `IOServiceOpen`
  会 SIGKILL（已实测），需要 root 进程。你装上新版 helper 之后能验证。
  整个解码算法已用真实字节样本单测过 24/24，但「拿到 bytes」这一步需要 root。


## v1.5.0：LLM Gateway — Token 监控 + 本地 LLM 网关（2026-10-11）

### 做了什么

- **LLMGateway 子模块**（`DeepSleep/LLMGateway/`，独立可关）：
  - **Database**：手写 sqlite3 封装（零依赖），表 `providers` / `quota_snapshots` / `usage_records` + WAL 模式；`~/Library/Application Support/DeepSleep/llm-gateway.sqlite`
  - **KeychainStore**：API Key 走 macOS Keychain (`kSecClassGenericPassword`，service `com.skyc8266.deepsleep.llmgateway`)
  - **QuotaModels**：`ProviderConfig` / `QuotaWindow` / `UsageRecord` / `GatewayConfig` / `LLMPlatform` / `BillingMode`
  - **HTTPClient**：URLSession 包装，自动错误映射
  - **14 个 Provider 适配层**：Anthropic（海外 + 国内）/ OpenAI / MiniMax / DeepSeek / 智谱 GLM / DashScope / Kimi / 字节豆包 / 百度千帆 / Gemini / Grok / Mistral / Cohere / Ollama；每个实现 `fetchQuota` / `send` / `listModels`，按 billingMode 区分抓取逻辑
  - **FormatConverter**：Anthropic ↔ OpenAI Messages/Chat Completions 双向转换，覆盖 system/vision/tools
  - **StreamForwarder**：SSE 字节级转发（OpenAI ↔ Anthropic event 命名/顺序差异处理）
  - **QuotaPoller**：actor 后台轮询，按量 5min / 订阅 1min；5 次失败停轮询
  - **GatewayServer**：Network framework NWListener 监听 `127.0.0.1:15999`，路由 `/v1/chat/completions` / `/v1/messages` / `/v1/models` / `/health`；启动时通过 SleepController 申请 `preventIdleSystemSleep` assertion 让 LLM 任务期间 Mac 不睡，停止时释放
  - **GatewayController**：`@MainActor` ObservableObject，UI 直接订阅
  - **6 个 SwiftUI View**：TokenDashboard（卡片网格 + 1 秒 TimelineView 倒计时）/ ProviderList / ProviderEdit（含测试连接）/ ModelSwitcher / UsageDetail（CSV 导出）/ GatewaySettings
  - **FeatureToggle**：默认全关；升级 v1.4.x→v1.5.0 不会突然冒出新 UI
- **Sidebar 新增 3 个 case**（tokenMonitor / gateway / modelSwitcher）；只在 `LLMGatewayFeature.tokenMonitor.isEnabled == true` 时才显示
- **项目版本**：1.4.2 → 1.5.0，CURRENT_PROJECT_VERSION: 5 → 6

### 没动的与原因

- **没改 HelperProtocol / 助手二进制 / pmset / automation / release 路径**：v1.5.0 是纯应用层增量，遵守"不破坏助手兼容性"
- **MiniMax 真实域名**：按官方文档（2026-10-11 拉取 `https://platform.minimax.cn/docs/llms.txt` + `text-chat-anthropic` 等页），公开 API 只有一套 base URL `https://api.minimax.cn`，Anthropic 兼容路径 `/anthropic/v1/messages`；早期 plan 里写的 `api.minimax.io` / `api.minimaxi.com` 两个域名均**不公开**。MiniMax **不**暴露 HTTP quota 查询 endpoint（用量查看只能去 `https://platform.minimax.cn/console/usage` 网页或 `mmx quota` CLI），所以 MiniMaxProvider.fetchQuota() 返回一条 status=unknown 的占位窗口，提示用户到控制台查看；之前 plan 里"按 `sk-api-` 前缀分流 `account/query_balance` 与 `v1/token_plan/remains`"的逻辑整段移除（按"不返回固定内容"硬规则）
- **没动 SQLite 依赖选型**：plan 里建议手写封装，确实手写（SQLite.swift 走 SPM 会带额外编译时间）
- **没改 Provider 失败重试策略**：QuotaPoller 失败 5 次后停轮询，按 plan 默认值 (a) 实现
- **没做 LiteLLM 100+ 模型覆盖**：DeepSleep 只做这 14 家 + Ollama
- **没做公网暴露 / API Key 分发 / MCP-Skills / Prompt 缓存 / Extended thinking**：plan 里写 v1.5.0 不做
- **没让网关 OpenAI ↔ Anthropic 转换支持 prompt cache / extended thinking**：字段语义不一致，按 plan 不做

### 已知限制

- **Subagent 写的代码需要人工 review**：Provider 13 个 + FormatConverter / StreamForwarder 是 subagent 实现，response schema 解析按各平台文档 best-effort；只有 OpenAI / Anthropic 在本机可立即手动验证，其他平台需要真 API Key
- **网关 SSE 流式按 SSE 标准实现（`data: <json>\n\n`）**，但没做 chunked transfer encoding 完整 RFC 解析——只有最简分块传输。复杂 chunked（带 trailer / 扩展字段）会失败
- **Gemini RPM** 没建模：Google 不对外暴露 quota，fetchQuota 只能校验 key 有效性
- **Grok** 只能告诉 key active/blocked，没余额/RPM 信息
- **Cohere** 工具调用格式差异大，OpenAI→Cohere 路径只做最简转换
- **MiniMaxProvider 的流式解码器**：原本实现是 `private extension AsyncSequence where Element == Data` + 大闭包，Xcode 27 + Swift 5 + 5 万行增量触发了 Swift 编译器的 type-checker "please submit a bug report" 错误。重构为单一函数 + 内联行解析（行为不变）后 BUILD SUCCEEDED

## v1.6 实测：服务器模式 + 进程优先级（nice）

- **`pmset displaysleepnow` 在 macOS 26 实测**：返回 exit=0 且立即关屏，不需要 entitlements、不需要 root。普通应用也能用，但服务器模式走助手是为了和 lockScreen 共享日志路径。
- **`open -a ScreenSaverEngine`**：在 macOS 26 实测可启动屏保。系统设置 → 锁屏里启用了「立即要求密码」时，启动屏保 ≈ 锁屏。需要在 UI 上明确告诉用户去检查一次这个设置。
- **`getpriority(PRIO_PROCESS, pid)` 在 macOS 26 对其他用户的进程**：实测可读到 nice 值，不需要 root。
- **`setpriority` 任何方向**：实测普通进程被 EPERM 拒绝，所以 UI 上"调整 nice"按钮在助手未就绪时一定禁用。
- **NSEvent `addGlobalMonitorForEvents`**：服务器模式监听用户活动用这个 API，仅观察不消费，不需要 Accessibility 权限。`tapCreate` 才需要权限 —— 这里专门避开。
- **didEnableSleepDisabled 副作用**：服务器模式退出时主动关 disablesleep，会把用户此前手动开的 disablesleep 一并撤销。日志已记；想要更精细语义需拆分两层状态（见 gotchas.md 第 16 条）。

## v1.7.1：Nice 弹窗无反应 + 进程名截断 + 分页副作用（2026-10-18）

### 用户反馈

「Nice 进程优先级调整 点击调整按钮时没有任何可用的对话框供输入/选择等级」——
只看到按钮按下去没反应。除此之外还点了进程名被截断 + 进程数多时滚动卡顿。

### 根因

1. **「调整…」按钮无弹窗**：v1.6.1/v1.7 用 `.alert(_:isPresented:actions:)` 弹窗，
   `actions` 闭包里塞了 `Stepper`。SwiftUI alert 在 macOS 上的 `actions` **只接受
   Button 系控件**（Cancel/Default/Destructive），放 Stepper / Slider / TextField
   会被静默丢弃，整个 alert 不弹。表象就是「按钮按了，没反应」。

   修法：改用 `.sheet` 弹独立的 `NiceAdjustSheet`，原生支持任意 SwiftUI 视图。
   Sheet 没有 title 参数，自己组 HStack + 关闭按钮当 header。

2. **进程名截断**：旧 `ProcessRow` 把名字塞进 HStack，旁边 nice 数字（width 40）
   + 「默认」/「调整…」两个 Button + Spacer 把可显示宽度挤掉，长名字直接被截掉
   且不可换行。修法：改成三行布局 —— 名字（`.lineLimit(nil)` + `.fixedSize`
   允许多行撑开）/ 路径副标题（`.lineLimit(1) + .truncationMode(.middle)`，
   整行可复制）/ nice + 按钮（右对齐）。

3. **分页副作用**（v1.7 留下）：旧 `pagedEntries` 是 computed property，
   内部直接写 `currentPage = 1` 做钳制。SwiftUI 每次 body 求值都会触发 setter。
   高频重绘时 = 大量无谓写。修法：钳制逻辑只在 `refresh()` / `query.onChange` /
   `pageSize.onChange` 三个明确时机调用，computed property 退化为纯计算；
   `PageBar` 翻页通过 `onPageChange` 回调写状态，加 `if newValue != currentPage` 防抖。

### Sheet 内附加：文本框直接输入

Stepper 一次一格，从 -20 点到 +19 要点 39 次。同步附一个 TextField（受控双向绑
定到 `value`），用户直接敲 `-10` / `+5` 回车。合法性检查走 `NiceLevel.parse`，
非法就禁用「用这个值」按钮，文本框本身不阻拦敲错。

### 没动的与原因

- **没把分页条放到 List 上**：当前 ScrollView + LazyVStack 是直接换在 v1.7 的
  上面的最小改动；要换 `List` 性能更好但行为有微妙差异（点击高亮、键盘导航、
  macOS 的 toolbar 集成），留给下次专门做。
- **没做「按 nice 值排序」**：当前按名字排，nice 值只是展示字段。要做排序得
  重新组织 filter + sort 逻辑、状态需要更复杂，收益不确定，先不做。
- **没动 `processRow` 的选中态样式**：现在选中只显示 bundle id 一行，没有
  背景色变化。视觉强化可后续加；本次只解三个真 bug，不顺手扩。


---

## v1.7.2-pre：CPU 温度告警功能暂时下架（2026-10-18）

### 现象

用户在 macOS 27.2 / M2 本机打开 DeepSleep 监控页，CPU 温度项始终不显示数字。

### 根因

1. **SMC 公开协议在 Apple Silicon + macOS 26/27 不通**。
   `DeepSleepHelper/SMCTemperature.swift`（helper 端，root 进程）走
   `IOServiceMatching("AppleSMC")` + `IOConnectCallStructMethod(selector-as-methodId)`
   姿势（90 字节 `SMCParamStruct`，源自 Apple pmconfigd/PrivateLib.c），
   与 AlDente legacy code 同源。`kr = KERN_SUCCESS`，
   `output.result = 0` 表示无错，但 `output.keyInfo.dataType = 0` /
   `dataSize = 0` —— firmware 没有填回任何 key 信息。
2. **诊断脚本 `scripts/dump-smc-keys.swift` 跨姿势探针都返回同样结论**：
   - 老姿势（`selector=0x2` + `data8` 子命令）→ `kIOReturnUnsupported`（0xE00002C2）
   - AlDente 姿势（`selector=2/5/8/9` 作为 methodId）→ 所有 by-index 全 `kIOReturnNotFound`（0xE00002C7），
     直接读 `#KEY` 也 `kIOReturnNotFound`
   - `powermetrics --samplers smc` → `unrecognized sampler: smc`（macOS 26+ 移除）

### 决定

写请等待后续更新。等用户重写完再放出。本次 pre-release 把 UI 占位、helper 端保持当前
实现（仍会读，但 sample 全 nil）、README 同步措辞。

### 做了什么

- **UI**：`DeepSleep/Views/MonitoringView.swift` 把 CPU 温度 metric 改成"等待后续更新"，
  toggle 锁死关闭、slider 禁用、说明文字改"等待后续更新"。不再让用户去调阈值/启用。
- **SystemMonitor**：`DeepSleep/Core/SystemMonitor.swift::checkCPUTemperature` 加
  `sample.hasAnyReading` 早返回：helper 端拿到 sample 但三字段全为 nil 时，
  跟 `unsupportedHelper` 一样把 `cpuTempEnabled = false` 落盘。
  这样旧用户首次启动后自动一致地走"关闭"分支，不再每 15s 调一次白耗的 SMC read。
- **helper 端**：`DeepSleepHelper/SMCTemperature.swift` 算法骨架仍按 AlDente 姿势保留
  （stride = 80 验证通过），未删；下次直接扩 helper 实现即可，UI 不需要再动。
- **共享数据模型**：`Shared/CPUTemperatureSample.swift` 不动。无 IOKit 依赖。
- **README**：`README.md` / `README.zh-CN.md` 把 CPU 温度条目改成"暂不可用，
  重构中，下次更新放出"，并指向 `docs/notes.md` 本段落了解详情。

### 没动的与原因

- **没改 helper 端 `SMCTemperature.swift` 算法**：直接换成 AlDente 姿势的 SMCParamStruct（stride
  = 80 验证通过），下次重写时只用扩 helper，UI 不需要再动。
- **没把 `cpuTempEnabled` 默认从 `true` 改 `false`**：`SystemMonitor` 自动关闭逻辑足够，
  且保留 true 让升级后老用户配置不丢脸。
- **没删 MCP/Helper 的 `getCPUTemperature` 协议命令**：当前 helper 仍能正确响应
  `success=true + payload={}`，应用走"无数据"分支；保留命令对将来恢复有好处。

### 自测覆盖

- `scripts/test-cpu-temperature-decode.swift`：25/25 项解码断言 + round-trip 双项全过。
- 端到端功能（无关 CPU 温度）：CPU/RAM/单进程 RSS 监控、告警弹窗与通知、helper
  自身协议命令（ping / status / getProcessStats / getProcessNice / setProcessNice /
  suspendProcesses / killProcesses / terminateProcesses / getCPUTemperature /
  sleepDisplay / lockScreen / pmset 写入 / hosts 读写 / 周重启 install/uninstall）未回归。

---

## AI 保活模块（DeepSleep/AIKeepAlive/，2026-10-24）

### 做了什么

新增独立模块 `DeepSleep/AIKeepAlive/`，5 个文件：

- `KeepAliveModels.swift` —— 任务模型 `KeepAliveTask`（id / name / baseURL / format /
  model / apiKeyRef / intervalMinutes / requestTemplate / isEnabled / lastRunAt /
  lastResult / createdAt）、协议格式枚举 `KeepAliveFormat`（openai / anthropic）、
  URL 拼接纯函数 `KeepAliveEndpoint`、默认模板常量 `KeepAliveDefaults`。
- `KeepAliveStore.swift` —— UserDefaults JSON 持久化（key `keepAliveTasks.v1`），
  负责 load / save / upsert / remove。Keychain account 名规则 `keepalive.<taskUUID>`。
- `KeepAliveClient.swift` —— 两种协议各一套请求；复用 LLMGateway 的 `HTTPClient`。
  `max_tokens` 固定 1。`redact(_:apiKey:)` 兜底抹掉可能出现在错误体里的 key。
- `KeepAliveEngine.swift` —— `@MainActor` 调度器，每 15 秒 tick 一次评估到期任务。
  照抄 `ScheduledCommand` 的 Timer + RunLoop.main `.common` 模式。
- `KeepAliveView.swift` —— 功能页（任务列表 + 新建/编辑 sheet + 立即发送 +
  恢复默认模板 + 刷新模型列表）。**没有挂侧边栏**，工具箱页挂载是后续阶段的事。

接线：`SleepController.bootstrap()` 里 `KeepAliveEngine.shared.start()`，
`shutdown()` 里 `stop()`。

### 没动的与原因

- **没塞进 `DeepSleep/LLMGateway/`**：LLMGateway 是「本地代理网关」（转发请求、
  记流水账、SQLite），保活是「定时发一条请求」，两码事。混在一起会让网关模块
  背上它不需要的依赖，也会让「网关是实验性功能」这件事变得含糊。
- **没新建 Keychain service**：复用 `KeychainStore`（service 固定
  `com.skyc8266.deepsleep.llmgateway`），靠 account 前缀 `keepalive.` 隔离。
  改 service 会让用户已有的条目全部失效 —— 那是不能做的破坏性变更。
- **没支持 cron**：保活的语义就是「每隔 N 分钟刷一次」，cron 表达不了这个意思，
  还得额外写解析与 UI。为一个固定周期引入 cron 是过度设计。
- **API Key 的存放方式**：只写 Keychain，UserDefaults 里只存 account 名
  （`apiKeyRef`）。日志、错误摘要、任务列表里都不出现 key 本身。
  Keychain IO 放在后台队列（`KeychainStore.load` 是同步调用）。
- **没改 `ContentView.swift` / 侧边栏**：这一版只交付模块 + 可独立打开的功能页。
  挂载位置由主 Agent 在工具箱阶段决定。

### 这次改动留下的坑 / 注意事项

1. **`preservesStateOnExit` 分支也调了 `stop()`**。「保留退出态」针对的是
   assertion 与 `pmset disablesleep` 这两样**进程外仍生效**的状态；保活靠本进程
   发请求，进程退出后必然失效，留着 Timer 只会让人误以为还在保活。
   所以保留态分支里显式 `KeepAliveEngine.shared.stop()`。
2. **锚点是「上次发送时间」，没有就用「创建时间」**。新建任务不会在创建瞬间
   就发一条出去 —— 否则用户每建一个任务就立刻消耗一次额度。
3. **间隔钳制是双保险**：`KeepAliveTask.clampedInterval` 在读盘、写入、UI
   slider 三处都过一遍。手改 UserDefaults 塞进 0 会变成「一直发」。
4. **URL 归一化把 `/v1` 判断做成大小写不敏感**（`lowered.hasSuffix("/v1")`），
   否则用户写 `/V1` 会被拼成 `/V1/v1`。
5. **`inFlight` 集合防重入**：tick 抖动时同一个任务不会被并发触发两次。
6. **删除任务会顺手删掉 Keychain 条目**，否则会留下孤儿凭据。
7. **刷新模型列表时，Key 输入框为空会回落到钥匙串里已存的那把**。
   编辑已有任务时输入框是空的（留空表示不修改原 Key），`fetchModels`
   在这种情况下读 `apiKeyRef` 对应的 Keychain 条目来用，所以不用重新填。
   两把都没有时才提示「先填 API Key」。
   模型名既可以手填也可以从拉到的列表里选 —— 服务端不支持 `/models`
   时手填仍然可用。
8. **Deep Sleep 退出后保活就停了**，与定时命令、监控一致。要 7×24 保活得靠
   launchd 之类的常驻进程，本模块不涉及。

### 失败后的重试策略（v1.8 工具箱阶段补的）

初版有个缺陷：发送失败时也会把 `lastRunAt` 推到当前时间，于是下次到期时间
变成「失败时刻 + 间隔」。用户配 240 分钟、失败一次就变成 480 分钟才重试 ——
而失败最该做的事恰恰是尽快重试。

改法两条：

- **只有成功才推进 `lastRunAt`**。失败时保留原锚点，下一个 tick（15 秒后）就重试。
- **加退避阶梯**。光靠上一条会让「API Key 填错」的任务每 15 秒刷一次屏。
  退避：连续失败 1 次等 1 分钟，2 次 5 分钟，3 次 15 分钟，4 次及以上 30 分钟。
  冷却上限不超过用户自己配的间隔 —— 配 5 分钟保活不会因为退避变成 30 分钟才重试。
  成功一次就把计数清零。

退避的冷却期要相对**失败发生的时刻**算，不能相对「现在」算：每次 tick 都拿
当前时间当基准的话冷却期会一直往后滑，永远等不到。失败时刻记在
`lastFailureAt` 字典里。

### 顺带修掉的一个旧 bug：MonitorConfig 的默认值判断

v1.8.0 工具箱阶段做网关配置持久化时，发现 `GatewayConfigStore` 用
`.sortedKeys` 而 `MonitorConfig`（v1.4.1 加的持久化）没用 —— 后者靠
「和默认值逐字节比较」决定要不要删 key，而 JSONEncoder 对 struct 的键序
不固定，比较会随机出错。

实测（11 字段的 MonitorConfig，同一份数据连续 200 次比较）：
**200 次全部误判为「不等于默认值」**。后果是用户把监控配置改回默认值时，
`saveIfNotDefault()` 认为「不等于默认值」→ 该删的 key 删不掉，
UserDefaults 里永远留着一份默认值副本。功能上无害（读回来还是默认值），
但违反了这个方法「就默认值就不写盘」的本意。

修法：`MonitorConfig` 的编码统一加 `.sortedKeys`（`defaultJSON` 与
`saveIfNotDefault` 两处都要加）。

**同时把 `MonitorConfig` 的结构体定义从 `SystemMonitor.swift` 搬到
`MonitorConfig.swift`。** 它是纯数据 + 纯逻辑，不依赖 SystemMonitor 的
任何东西；留在 SystemMonitor.swift 里会让 `scripts/test-monitor-config.swift`
为了编译一个纯 struct 而拖进 ProcessStats / ProcessStatsProvider /
CPUTemperatureSample / NicePageSize 一整套 IO 依赖。搬完之后
`MonitorConfig.swift` 终于名副其实（之前文件名与内容是分裂的）。

新增 `scripts/test-monitor-config.swift`（13 项断言）：
默认值判断稳定性（200 次比较必须全一致）、落盘往返、写回默认值删 key
（含反复写 20 次不残留）、数据损坏回落默认值。

### 顺手补上文档校验器的两个盲区

v1.8.0 做对外文档时发现 `scripts/check-docs.py` 有两个盲区，都跟
「README 拆成中英双语」那次改动有关：

**盲区一：文案检查对英文 README 完全空转。** `AI_PHRASES` 词表全是中文
短语（「不仅仅是」「综上所述」这类），而 `check_prose()` 查的是英文
`README.md` —— 英文版里只有 2 处中文（「中文文档」「当前版本」），
词表一条都命中不了，破折号也永远不是 0。等于英文 README 的套话
一个都拦不住。

**盲区二：CLI 参数表只查英文版。** `check_cli_arguments()` 只读
`README.md`，中文版的参数表少一个参数没人知道 —— 而国内用户读的是中文版。

**还有一个自测失效**：`scripts/test-check-docs.py` 的三条用例锚点指向
`README.md` 里的中文内容（「## 已知限制」、「打印快速退出快捷键的注册状态」
这类），那是双语拆分之前的假设。README 拆开后锚点没跟着移到
`README.zh-CN.md`，于是这三条用例从 2026-10-01 起就一直处于
「用例本身失效：原文没找到」的状态 —— 负向测试失效，等于校验器
少了两道防线。

修法：
- `check_prose()` 改成两份 README 都查，各自用对应语言的词表；
  补了一份英文词表（刻意避开 delve / leverage 这类正常技术写作
  也常用的词 —— 误伤一次就足以让人把检查关掉）。
- 英文版**不查 em dash 数量**。英文的 em dash 用法与中文完全不同：
  这个项目的列表项排版就是「`- **Keep awake** — ...`」，21 处全是
  这种。按绝对数量判会把正常写法当成腔调。英文侧靠 AI 味短语与
  「not X, but Y」句式来抓。
- `check_cli_arguments()` 改成两份 README 都查。
- `test-check-docs.py` 的三条失效用例路径改到 `README.zh-CN.md`，
  并新增两条英文用例（AI 味短语 + not X, but Y 对偶句）锁住英文检查。
- `scripts/run-all-tests.sh` 把 `test-check-docs.py` 纳入回归套件 ——
  校验器自己的负向测试本来就不该在套件外跑。

改完 `test-check-docs.py` 从 11 通过 / 3 失败变成 16 通过 / 0 失败。

### 有效性：未验证

**5 小时滚动窗口的具体重置规则是服务端行为，本地无法验证。**
本模块只保证「按配置的间隔把请求发出去」，**是否能真的延长窗口需要用户实测**。
服务端可能不把「一条 max_tokens=1 的请求」算作有效使用，也可能有自己的
最小间隔与速率限制 —— 这些都不在本地代码里能确认的范围。

### 自测覆盖

- `scripts/test-keepalive-url.swift`：44 项断言（URL 拼接 20 项 + 默认模板 5 项 +
  Codable 往返 8 项 + 间隔钳制 9 项 + 到期时间 2 项），全过。
  运行：`swiftc DeepSleep/AIKeepAlive/KeepAliveModels.swift scripts/test-keepalive-url.swift -o /tmp/ka-test && /tmp/ka-test`
- `xcodebuild` Debug 构建通过，零 error。全量构建有 13 条 warning，
  全在 `DeepSleep/LLMGateway/` 与 `DeepSleep/Notifications/` 目录
  （`StreamForwarder.swift` 的 `try` 冗余、`GatewayServer.swift` 的未使用变量、
  `ProviderEditView.swift` / `UsageDetailView.swift` 的 `onChange(of:perform:)`
  废弃警告），都是既有的，本次新增的文件零 warning。


## v1.8 工具箱页 + AI Gateway 试验性开放（DeepSleep/Views/ToolboxView.swift 等，2026-10-24）

### 做了什么

**工具箱页**（新建 3 个文件）

- `DeepSleep/Views/ToolboxLayout.swift` —— 纯逻辑层，**刻意不 import SwiftUI**：
  `ToolboxTool` 枚举（nice / hosts / quarantine / aiKeepAlive / aiGateway，
  声明顺序 = canonical 顺序 = 「重置排序」的还原目标）、`ToolboxLayout`
  （置顶组 + 未置顶组，`Codable`）、`ToolboxStore`（UserDefaults JSON 持久化，
  key `toolbox.layout.v1`，结构 `{ "pinned": [...], "rest": [...] }`）。
  不 import SwiftUI 是为了能被 `scripts/test-toolbox-layout.swift` 单独编译，
  测的是**真实源码**而不是副本（副本会漂移）。
- `DeepSleep/Views/ToolboxView.swift` —— 工具箱页 + `ToolCard` 组件 +
  `ToolCardButtonStyle`（按下 scale 0.985 + 背景 primary.opacity(0.06)）。
  顶部细行显示「N 个工具」+「重置排序」（默认布局下置灰）。
- `DeepSleep/LLMGateway/GatewayDisclaimer.swift` —— 免责状态
  （`GatewayDisclaimer`）+ 免责弹窗（`GatewayDisclaimerView`）。

**侧边栏收敛**（`DeepSleep/Views/ContentView.swift`）

- `SidebarItem` 新增 `toolbox` / `aiKeepAlive` / `aiGateway` 三个 case。
- 「工具」Section 只渲染 `toolbox` 一项。nice / hosts / quarantine 三个 case
  **保留在枚举里**（工具箱页切 selection 要靠它们），只是不再单独出现在侧边栏。
- 侧边栏「LLM Gateway」段**不再**被 `LLMGatewayFeature.tokenMonitor` 门禁。
- detail 列加「‹ 工具箱」返回按钮（`.toolbar placement: .navigation`）——
  从工具箱进工具后侧边栏里看不到那个条目，没这个按钮用户会以为走丢了。
- `pageLayout(maxWidth:)` 加了带默认值的参数（默认仍是 760），
  工具箱页单独用 980 —— 760 的净宽只排得下 2 列。

**网关半成品接线修复**（5 处，全在 `DeepSleep/LLMGateway/`）

1. `GatewayController.load()` 从未被调用 → 加幂等的 `ensureLoaded()`，
   在 `GatewaySettingsView` / `ProviderListView` / `TokenDashboardView` 的
   `.task` 与 `ModelSwitcherView.loadAll()` 里调用。`providers` 不再是空数组。
2. `gatewayConfig` 只在内存 → 新建 `Database/GatewayConfigStore.swift`，
   UserDefaults JSON 持久化（key `gateway.config.v1`），照抄
   `Core/MonitorConfig.swift` 的 `load()` / `saveIfNotDefault()` 模式。
   `gatewayConfig` 改成带 `didSet` 的 `@Published`，改动即落盘。
3. `GatewaySettingsView` 无任何引用 → 工具箱的 AI 网关卡片进它（同意免责后）。
   同时补一行「Provider（N 个）」入口（sheet 里套 `NavigationStack`，
   因为 `ProviderListView` 里的 `NavigationLink` 需要它才推得动）。
4. `LLMGatewayFeature` 开关没有 UI 入口 → 不再用它 gate 任何东西。
   `startGateway()` 的 guard 改成检查「免责已同意」而不是旧开关。
   `LLMGatewayFeature` 这个类型本身保留（`ContentView.swift` 还在引用）。
5. 免责申明机制从零新建（见下）。

**组件层**（`DeepSleep/Views/Components.swift`）

- `StatusPill` 加可选 `color` 参数。颜色只作用于圆点与底色，文字始终是
  primary；传 nil 时行为与从前完全一致（向后兼容）。
- `pageLayout(maxWidth: CGFloat = 760)`。

**保活引擎**（`DeepSleep/AIKeepAlive/KeepAliveEngine.swift`）

- 加 `KeepAliveEngine.Status` 枚举（`.running` / `.paused` / `.notConfigured` /
  `.unavailable(String)`）与派生的 `status` 属性，供工具箱状态徽章用。
  不额外 `@Published` —— 派生属性，避免两处状态打架。

### 免责申明的契约

- UserDefaults Bool `llm.gateway.disclaimerAccepted`
- UserDefaults Int `llm.gateway.disclaimerVersion`（当前版本 = 1）
- 判定：`accepted == true && version >= 1` 才算已同意。两个 key 都满足。
- 「同意并继续」= 写两个 key + 关弹窗 + 进网关页。
- 「不同意」= **不写任何持久化** + 关弹窗 + 留在工具箱页。
  不同意 = 从未同意过，下次点卡片弹同一张弹窗。
- 不做二次确认 —— 弹窗本身就是那一次确认。
- 正文语义有实质变化时把 `currentVersion` +1（老用户下次进入重新看到一次）；
  纯错别字不动版本号。

### 没动的与原因

- **没有重写网关**。`GatewayServer`（927 行，路由 /health /v1/models /
  /v1/chat/completions /v1/messages、Bearer + x-api-key 双鉴权、FormatConverter
  协议互转、UsageRecorder 记账、流式转发）是完整的，能用。半成品的缺口全在
  **接线**上（load 没调、配置不落盘、设置页没入口、开关没 UI、免责不存在），
  补接线是几十行的事，重写是几千行且必然引入新 bug。
- **不用 NavigationLink 推栈**。`NavigationSplitView` 的 detail 列没有
  `NavigationStack`，`NavigationLink` 推不动；要推就得把整个 detail 列包成
  `NavigationStack`，那会影响应用里**每一个**页面的导航行为，且与
  「侧边栏驱动」的既有模型打架。改成切 selection：副作用最小，
  三个旧工具页（`NiceView` / `HostsView` / `QuarantineView`）一行都不用改。
- **不提供拖拽排序**。`LazyVGrid` 的拖拽排序在 macOS 上要自己实现 drag & drop
  + 命中测试，成本高、收益低，而置顶已经解决了「常用的放前面」这个核心需求。
  以后真要自定义顺序，应新增一个显式的「编辑模式」，而不是把拖拽塞进常态网格。
- **废弃 `LLMGatewayFeature` 开关，但保留这个类型**。`tokenMonitor` / `gateway`
  默认关且没有 UI 入口 —— 等于把功能永久锁死。用户没法打开一个自己都找不到的
  开关。入口改成「工具箱卡片 + 已同意免责申明」。但 `LLMGatewayFeature` 这个
  类型本身不删：`ContentView.swift` 还在引用它，且它是 v1.5.0 留下的历史结构，
  删了属于扩大改动范围。
- **没在「同意免责」时自动开启网关**。免责同意 ≠ 允许启停网关。启停是
  `GatewaySettingsView` 里的开关，用户自己决定。
- **没有改三个旧工具页**。`NiceView` / `HostsView` / `QuarantineView` 一行没动，
  它们的导航标题仍由 `selection.title` 提供。
- **没把 Token 用量 / 模型 Provider / 模型切换收进工具箱**。工具箱是发现层
  （一眼看到有哪些工具），侧边栏 LLM Gateway 段是管理层（详细配置），
  职责不重叠。

### 这次改动留下的坑 / 注意事项

1. **`JSONEncoder` 对 struct 的键序是随机的**。同一个值两次编码出来的字节
   可能不同 —— `MonitorConfig.saveIfNotDefault()` 那种「和默认值比字节」的写法
   会随机给出错误答案。`GatewayConfigStore` 用了
   `encoder.outputFormatting = [.sortedKeys]`。`scripts/test-toolbox-layout.swift`
   里有 50 次重复编码的断言专门盯这个。**`MonitorConfig` 也有同样的隐患**，
   这次没动它（不在改动范围）。
2. **`PrimitiveButtonStyle.Configuration` 没有 `isPressed`** —— 它的
   `Configuration` 只有 `trigger`。要做按压反馈必须用普通 `ButtonStyle`
   （`configuration.label` + `configuration.isPressed`）。第一版写成
   `PrimitiveButtonStyle` 直接编译不过。
3. **sheet 还在开着的时候不要换 selection**。会让 `ToolboxView` 从视图树里
   被摘掉，sheet 的 `onDismiss` 拿不到状态。改成：免责弹窗同意后只记
   `pendingSelection`，真正的跳转放在 `.sheet(onDismiss:)` 里做。
4. **`GatewaySettingsView` 里弹 `ProviderListView` 要套 `NavigationStack`**。
   `ProviderListView` 里有 `NavigationLink`（进 `ProviderEditView`），
   没有 `NavigationStack` 的话那个 link 推不动。
5. **工具箱页不做重 IO**。「共 N 个进程」用的是裸 `proc_listpids`
   （0.1 毫秒级，本机实测 633 个进程耗时 0.0000–0.0001 秒），
   **不是** `ProcessInventory.snapshot()` —— 后者要对每个进程跑 proc_pidinfo +
   proc_pidpath + 读 nice，历史要 4~5 秒，放在这一页会卡住整页。
6. **置顶组的顺序 = 操作顺序**。取消置顶的卡片落到未置顶组**末尾**（不是原位），
   规则简单可预测。副作用：置顶→取消置顶之后顺序不再是 canonical 顺序，
   「重置排序」按钮仍然可用（`isDefault` 为 false）。
7. **`ToolCard` 永不使用 `.disabled`**。「助手未就绪」只改状态徽章
   （橙色）+ 降级图标，进了页面还能看、只是按钮不可用（`NiceView` /
   `HostsView` 的既有约定）。网关那张卡更不能 disabled ——
   「点了弹免责」正是它的入口。
8. **pin 按钮不能放进卡片 Button 的 label 里**。SwiftUI 里嵌套 Button 行为
   未定义，VoiceOver 也会把两者合成一个元素。`ZStack` 的子视图顺序必须是
   [卡片 Button, pin Button]：后画的在上层 → pin 抢鼠标命中；
   VoiceOver 焦点按视图树顺序 → 卡片先、pin 后。
9. **未置顶时 pin 按钮 `opacity(0)` 但仍占位**，且加了
   `.accessibilityHidden(true)` —— 看不见的按钮不该出现在 VoiceOver 焦点序列里。
   `.opacity` 不影响命中测试，所以鼠标仍能悬停显示。
10. **网关的 `authToken` 存在 UserDefaults 里**。它是网关自己的访问令牌，
    不是厂商 API Key（那些在 Keychain）。如果把监听地址改成 0.0.0.0，
    这个 token 就是唯一的防线 —— 所以它不应该复用厂商 key 的存储位置，
    但也不能当 API Key 那样看待。
11. **`GatewayConfig.load()` 在 `GatewayController.init` 里调用**。`init` 是
    `private` 且不能抛错，所以配置加载失败时静默回落到 `.default`，
    不影响单例创建。

### 有效性：免责申明的「同意」不代表网关功能已验证可用

**免责弹窗里的「同意」只是一次法律 / 风险告知行为，不是功能验收。**
它确认的是「用户知道网关会在本机开端口、请求与 API Key 会经过这台电脑」，
**不代表网关的转发链路已经跑通、不代表各厂商的协议互转正确、
不代表流式转发稳定**。

**网关本身是实验性功能**，随时可能调整或移除，升级之后的行为也可能变化。
入口挂出来是为了让用户能用，不是因为它已经可靠。

本阶段只做了**接线**层面的修复（load 会调、配置会落盘、页面进得去、
免责拦得住）。转发层的正确性、各厂商 API 的实际连通性、
流式转发的边界情况，都**没有**被这次改动验证过。

### 自测覆盖

- `scripts/test-toolbox-layout.swift`：49 项断言（默认布局 4 + 置顶 5 +
  取消置顶 6 + 置顶顺序 2 + 全部置顶 4 + 读入归一化 5 + 空存储 2 +
  Codable 往返 2 + 布局持久化 4 + 免责状态 4 + 网关配置持久化 9 +
  JSON 键序稳定性 1 + 清理 1），全过。
  运行：
  ```
  swiftc DeepSleep/Views/ToolboxLayout.swift \
         DeepSleep/LLMGateway/Database/QuotaModels.swift \
         DeepSleep/LLMGateway/Database/GatewayConfigStore.swift \
         scripts/test-toolbox-layout.swift -o /tmp/tb-test && /tmp/tb-test
  ```
  测的是**真实源码**（`ToolboxLayout.swift` 不 import SwiftUI 就是为此）。
- `scripts/test-keepalive-url.swift`：44 项断言，全过（未受本次改动影响）。
- `xcodebuild -configuration Debug`：BUILD SUCCEEDED，零 error。
  本次新增 / 修改的文件零 warning。全量构建有 13 条 warning，
  全在 `DeepSleep/LLMGateway/` 与 `DeepSleep/Notifications/` 目录，是既有的
  （`StreamForwarder.swift` 的
  `no calls to throwing functions occur within 'try' expression`、
  `GatewayServer.swift` 的未使用变量、`ProviderEditView.swift` 与
  `UsageDetailView.swift` 的 `onChange(of:perform:)` 废弃警告），
  不在本次改动范围，没有去动。
- `python3 scripts/check-docs.py`：仍是基线那 3 项不一致，没有新增第 4 项。
- SF Symbol 存在性：17 个实际用到的 symbol 在本机 macOS 26 全部存在
  （`NSImage(systemSymbolName:)` 逐个验证）；`toolbox.fill` 与 `beaker.fill`
  确认不存在，确实避开了。

### 没做的：GUI 手测

按约定，工具箱页的界面渲染、置顶交互、免责弹窗的实际观感**没有**做
GUI 手测（不启动应用、不截图、不点按钮）。上面的结论来自编译、
纯逻辑自测与符号存在性验证。实际观感由用户本人手测。

---

## 保活改成每日定时 + 网关整块隐藏（2026-10-24，v1.8.2）

三件事一起做的：保活的调度模型从「固定间隔」改成「每天固定时刻 + 每周选几天」；
默认请求模板换成人话；LLM Gateway 整块从构建里摘掉，界面完全看不见。

### 保活：为什么不是「每隔 N 小时」

原来的模型是「锚点 = 上次实际发送时刻，间隔 N 分钟」。用户要的是另一回事：

- 订阅制的滚动窗口从「你上一次使用」起算。间隔模型下窗口边界跟着**实际
  发送时刻**往后漂 —— 早上 9 点第一次用，边界就卡在你想工作的时段中间。
- 「每天定时」把边界钉死在墙上：配了 09:00，窗口就从 09:00 整点起算，
  在下一个时刻之前你一直待在同一个窗口里。
- 「每周哪几天」用来表达「周末不用管」：那几天不发，窗口自然重置。

数据结构变了：

- `KeepAliveTask.intervalMinutes`（Int）→ `KeepAliveTask.schedule`
  （`KeepAliveSchedule`：`times: [KeepAliveTime]` + `weekdays: Set<Int>`）。
- `KeepAliveTime` 只精确到分钟，`Comparable`，`display` 给出 `HH:mm`。
- 星期用 `Calendar` 的编号（1 = 周日 … 7 = 周六），不另造一套。
- 默认：09:00 与 14:00，周一到周五。

### 旧数据迁移

v1.8.1 的任务存的是 `intervalMinutes`。不迁移的话解码直接失败、用户的任务
会全部消失。`KeepAliveStore.load()` 走 `LegacyAwareTask`（一个 `Decodable`
的影子结构），两个字段都 `decodeIfPresent`：

- 有 `schedule` → 新格式，直接用。
- 只有 `intervalMinutes` → 按「一天的步长」从 00:00 铺开。
  间隔 240 分钟 → 00:00 / 04:00 / 08:00 / 12:00 / 16:00 / 20:00，每天 6 次，
  与旧版的次数一致，只是边界从「跟着上次发送漂移」变成对齐整点。
- 间隔小于 1 小时时按小时铺：不然 1 分钟间隔会铺出 1440 个时刻。

`CodingKeys` 要**显式写出来**：一旦提供了自定义的 `init(from:)`，
编译器就不再合成 `CodingKeys` 了（编译期报错 `cannot find 'CodingKeys' in scope`）。

### 到点判定：三个坑

`pendingSlot` 的语义最终定成这样 —— 只看**当天**、只看**运行日**里的时刻：

1. **锚点是 `max(上次成功发送, 任务创建时间)`**。只看「上次发送」的话，
   新建一条任务会立刻去补发「三天前的 20:00」—— 那不是用户要的。
   任务存在之前的时刻一律不算欠账。
2. **不补发**（用户明确要求）。应用关了好几天再打开，那期间的时刻已经作废，
   等下一个整点再说。回看 8 天的实现会把「非运行日的时刻」和「几天前就作废的
   时刻」错当成待发，所以改成只看当天。
3. **非运行日一律不发**。任务只配周一 09:00，周日打开应用不该发。

`nextSlot`（找下一个**未来**时刻）仍然回看 8 天 —— 那是必要的：
只配周一时，今天的时刻过了，下一次要等到下周同一天。

### 退避的上限跟着改了

原来「冷却上限 = 用户配的间隔」。现在没有「间隔」了，上限改成
「到下一个计划时刻的距离」：只配了早上 9 点的话，下一个时刻是明天 9 点，
距离约 24 小时 → 退避阶梯（1/5/15/30 分钟）完全生效。

### 默认请求模板

原来只有一个 `ping`。模型不知道要做什么 —— 有的回一段解释，有的反问，
消耗和延迟都不可控。改成「测试消息，直接回复'ping'即可」。

### 网关整块隐藏

用户要求「完全隐藏，用户完全不知道有的状态」。做法：

- `ToolboxTool` 删掉 `aiGateway` case；`SidebarItem` 删掉 `tokenMonitor` /
  `gateway` / `modelSwitcher` / `aiGateway`；侧边栏的「LLM Gateway」段整段移除。
- `project.yml` 里 `DeepSleep/LLMGateway` 加进 `excludes` —— **不参与编译**。
  源码仍在仓库里（36 个 swift 文件），将来决定了去留再处理。
- `ToolboxView` 里免责弹窗那一整套（`GatewayDisclaimerView`、
  `pendingSelection` 延迟跳转、`isInactive` 降级）跟着删掉 —— 没有入口了，
  那条链路走不到。

验证：`nm` 查产物 dylib，`Gateway` 相关符号 **0 个**，`KeepAlive` 1990 个。
界面文案（本地 AI 网关 / LLM 网关 / Token 用量 / 模型 Provider）也查不到。

### 保活不再依赖网关

用户明确要求：网关后续可能随时关停或彻底移除，保活不能被它绑架。

原先保活借了网关三样东西，现在全部自带：

| 原来借的 | 现在 |
| --- | --- |
| `LLMGateway/Proxy/HTTPClient.swift` | `KeepAliveHTTP.swift`（`KeepAliveHTTPClient`） |
| `LLMGateway/KeychainStore.swift` | `KeepAliveKeychain.swift`（service `com.skyc8266.deepsleep.keepalive`） |
| `LLMGateway/Database/QuotaModels.swift` 的 `LLMGatewayError` | `KeepAliveError.swift`（`KeepAliveError`） |

Keychain service 也分开了 —— 之前保活复用网关的 service
（`com.skyc8266.deepsleep.llmgateway`），网关被移除时保活的凭据会跟着失效。
分开之后互不影响。

**新增 `scripts/check-keepalive-isolation.py`** 作为这条约束的守卫：

- 扫 `DeepSleep/AIKeepAlive/` 下所有 swift 文件，出现网关类型名就失败
  （`KeepAliveHTTPClient` 里的 `HTTPClient` 用负向 lookbehind 排除）；
- 检查保活自带的那几个文件都在；
- 检查 `project.yml` 里 `LLMGateway` 在 excludes 中；
- 检查网关源码仍在仓库里（现在是「隐藏」不是「删除」）。

负向自测：把 `KeepAliveError.swift` 里的 `enum KeepAliveError` 改成
`enum LLMGatewayError`，检查器退出码 1 并指到 `KeepAliveError.swift:17`；
还原后通过。

### 自测

- `scripts/test-keepalive-schedule.swift`：85 项断言，全过。
  重写过 —— 旧的那套全是间隔语义（`clampedInterval`、`nextDueDate`），
  现在测时刻归一化、星期归一化、星期文案、到点判定、星期过滤、
  「不补发」语义、旧格式迁移。
- `scripts/test-keepalive-url.swift`：URL 拼接照旧，新增归一化与解码的断言。
- `scripts/test-keepalive-backoff-timing.swift`：18 项断言，全过。
  场景按「时刻」重写 —— 原来靠「间隔配 1 分钟把冷却上限压平」来测退避，
  那个手法在新模型下不成立了。
- `scripts/test-toolbox-layout.swift`：去掉了网关的断言，工具数从 5 变 4。
  新增一条：旧存储里的 `aiGateway` 会被归一化丢掉。
- `scripts/test-toolbox-gate.swift`：原本测「网关免责」链路，网关不可见后
  那个链路走不到了，改成测「网关确实不可见」+ 保活的持久化性质。
- `xcodebuild -configuration Debug`：BUILD SUCCEEDED，零 error。
- `python3 scripts/check-keepalive-isolation.py`：全过。

## 应用图标换成月相表盘（2026-10-27）

### 做了什么

`scripts/make-icon.py` 整个重写，构图从「月牙 + 星星」换成「月相表盘」：

- 深蓝夜空圆角方形做底，蓝色玻璃表盘偏左下，一枚金色月牙从盘后探出、压住盘缘。
- 12 根小时刻度，时针指向 10 点、分针指向 2 分。
- 配色：夜空 `#0B1132`→`#261C50`，盘面 `#94BEFF`→`#2A4294`，
  月牙 `#FFFBE9`→`#F3C66A`，指针 `#FFEAA8`。
- `docs/images/icon.png`（README 顶部那张）改由同一个脚本产出，
  与 `AppIcon.appiconset/icon_512x512.png` 逐字节一致（sha256 相同）。

### 为什么是指针指向 10:10 而不是具体时刻

最初的设计是时针指 11 点（入睡）、分针指 7 点（唤醒），想让图标本身
说出「睡眠时段由我调度」。实测下来这个想法在小尺寸下不成立：

- 两针都朝左时，32px 下读起来是一个箭头，不像钟。
- 换成 11:00 两针重叠，16px 下糊成一团。
- 10:10 的展开姿态在 16px 下两针仍分得开，一眼读成「钟」。

具体时刻交给 App 里的功能说明，图标只负责让人认出这是个管睡眠的时钟。

### 没动的与原因

- **菜单栏图标没换**，仍是 SF Symbol `moon.zzz.fill`。菜单栏按钮是
  模板图（单色，随明暗主题反色），与应用图标是两套渲染路径，
  强行统一会把菜单栏那一点位置塞进复杂图形。
- **没有单独的 Release**。这次只换图标，没有功能变化，单独发一版
  只会在更新日志里留下一条「换了张图」。图标随下一个版本一起走。

### 这次改动留下的坑 / 注意事项

- **月牙必须整体画在 824x824 圆角方形内**。第一版把月牙放在框外，
  alpha bbox 是 `(0, 0, 1024, 1024)`，导出后被系统裁掉一角。
  现在所有图层最后都与圆角方形遮罩求交，bbox 稳定在 `(47, 47, 465, 465)`。
- **发光的 alpha 必须取自挖洞之后的月牙**。直接模糊一个完整的圆，
  会在月牙缺口处残留一个灰色圆盘（深色背景上非常明显）。
  这条在旧版脚本的注释里就有，重写时保留。
- **构建产物要带 `-derivedDataPath build`**。不带这个参数时
  xcodebuild 会把产物写到别处，`build/Build/Products/` 下的
  `AppIcon.icns` 会保持旧版本，看不出图标有没有生效。

### 自测覆盖

- `python3 scripts/make-icon.py`：生成 10 张 PNG + `docs/images/icon.png`。
- 一致性：`sha256(icon_512x512.png) == sha256(docs/images/icon.png)`，
  实测均为 `fe510afe89934f46…`（前 16 位）。
- 尺寸：10 张 PNG 的实际像素与 `Contents.json` 声明逐条对上
  （16/32/32/64/128/256/256/512/512/1024）。
- alpha bbox `(47, 47, 465, 465)`，落在 824 圆角方形内。
- `xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep
  -configuration Debug -derivedDataPath build build`：BUILD SUCCEEDED。
  产物 `AppIcon.icns` 67537 字节，`iconutil -c iconset` 解出 4 张，
  尺寸 16/32/128/256，内容为新图标。
- `python3 scripts/check-docs.py`：全部一致。
- `python3 scripts/test-check-docs.py`：19 项通过，0 项失败。

### 未验证

- 没有在真实 Dock 与访达里看过。macOS 26 起系统会给应用图标叠一层
  液态玻璃材质，实际观感可能与生成图有出入，需要装到本机肉眼确认。
- 没有做深色/浅色/单色（tinted）appearance 变体。
  当前 Asset Catalog 只有默认一套，深色模式下由系统自动处理。


## 温度监控 + 风扇控制 + 自定义告警规则 + 外部磁盘防休眠 + 排定唤醒增强（2026-10-27，v1.9.0）

### 做了什么

- **温度监控页**（`DeepSleep/Views/ThermalView.swift`）。温度走 IOHID 私有温度事件通道
  （`PrimaryUsagePage 0xFF00` / `PrimaryUsage 5`），**普通用户进程就能读**，不需要特权助手。
  实测本机命中 132 个 HID 服务，其中 38 条是有效温度读数，去重后 33 个传感器名。
- **风扇控制页**（`DeepSleep/Views/FanControlView.swift`）。三种模式：交给系统 / 固定转速 /
  按规则调速。规则三要素就是用户提的三个字段：目标风扇、最低温度、最高温度
  （`FanMode.rule(targetFan:minTempC:maxTempC:)`），中间线性插值到该风扇的
  `[minRPM, maxRPM]`。
- **告警规则页**（`DeepSleep/Views/AlertRulesView.swift`）。指标覆盖 CPU 使用率、
  内存使用率、单进程内存、CPU 温度、磁盘使用率；条件连续满足设定时长才触发。
- **外部磁盘防休眠**。`AssertionKind.preventDiskIdle` → `kIOPMAssertPreventDiskIdle`。
  与其它 assertion 不同，它**不需要 root**（实测普通进程创建成功，`pmset -g assertions`
  里能看到 `PreventDiskIdle`，释放后消失）。
- **排定唤醒增强**（`DeepSleep/Core/ScheduledWakeManager.swift`）。多条一次性 + 循环排定，
  按条精确取消，不再用 `pmset schedule cancelall`。
- **90°C 强制最大转速**（用户硬要求）。应用侧与助手侧**各自独立判定**。
- **免责声明门禁**（用户硬要求）。助手侧独立持久化并拒绝一切写 SMC 的命令。

### 为什么温度不走助手

IOHID 的温度事件通道不需要 root。第一版实现走 SMC 读温度，普通进程直接
`IOServiceOpen("AppleSMC")` 会 **Bus error: 10**（实测退出码 138）——
所以 SMC 只能留在特权助手里，而温度没必要。温度留在应用侧带来两个好处：
这一页在助手没装、没启动、没授权时**完全可用**，也不会因为助手版本不匹配而没有数据。

### 为什么免责声明要在助手侧也存一份

应用侧的同意状态存 UserDefaults，拦不住「绕过界面直接构造协议包打助手」——
socket 就在 `/var/run`。风扇写入是本项目风险最高的功能（写错可能让风扇停转），
所以门禁必须落在**执行点**：助手自己持久化一份同意状态
（`/var/db/deepsleep/fan-disclaimer.json`，目录 0700、文件 0600、owner root），
每次真正写 SMC 之前自己查一遍。两条链路各存一份，互不信任。

### 90°C 兜底为什么两侧都要有

助手侧独立执行、不依赖应用是否还活着：应用崩了、被强杀、租约断了，
helper 依然能自己读温度、自己判断、自己写 maxRPM。紧急状态下**任何降速意图一律拒绝**
——包括「交回系统」「按规则调速」「更低的目标转速」。等值或更高放行
（应用可能也在按同一条规则拉满）。

温度回落到阈值以下后仍保持 60 秒再恢复原模式。冷却是为了避免温度在阈值附近
抖动导致风扇反复启停 —— 听起来像在喘气，实际也增加噪音和机械磨损。

### 没动的与原因

- **SMC 风扇写入的真实写入路径没有在真机上跑过**。`docs/SMC.md` 自己就写了
  此前从未完成过一次真实写入。本版把读写实现补齐并做了编译期与纯逻辑层验证，
  但「写下去风扇真的转」这件事仍然没有端到端验证过 —— 需要装上新版助手后手测。
- **没有把风扇规则持久化到磁盘**。`FanMode.rule` 目前只存在于运行期状态里，
  重启后规则消失。用户明确要求的三要素都在模型里，但持久化没做 ——
  这是有意留下的缺口，不是不小心。
- **没有做深色模式与 VoiceOver 的逐项核对**。界面用了语义字体与系统色，
  理论上自适应，但没有逐个控件在深色下截图确认。
- **`docs/SMC.md` 没有改动**。它是逆向分析报告，不是本项目的实现文档。

### 这次改动留下的坑 / 注意事项

- **`IOHIDEventGetFloatValue` 在 arm64 上必须按 `c_double` 读**。用 `c_float`
  会只取到 FPR 的低 32 位，所有读数变成 0 —— 表现像「传感器没数据」，
  实际是类型错。上一版 CPU 温度一直读不到就是这个原因。
- **IOHID 一次会返回 132 个服务，其中 94 条读数恒为 0**。那些是电压/电流/角度/
  加速度通道，不是温度。过滤规则是「读数 > 0.5 才算温度」，负值同理无效。
  过滤放在 `ThermalMonitor` 一处，界面不重复实现。
- **`pmset schedule cancelall` 不能用**。排定是系统共享资源，闹钟、备份工具
  都在用，取消全部会误伤别的程序。改成按「类型 + 时间」精确定位单条。
- **普通进程读 SMC 会 Bus error**。所有 SMC 读写必须留在 root 助手里。
- **`Result<T, String>` 编译不过**。`Result` 的失败类型必须满足 `Error`，
  裸 `String` 不行。排定管理器改用 `ScheduledWakeError`。
- **`AlertRule.init` 的参数叫 `comparison` 不是 `operator`** —— `operator`
  是 Swift 关键字，属性名要用反引号声明，初始化参数名则换成了 `comparison`。
- **`AlertRuleEngine.onTrigger` 只能有一个消费者**。监控协调器用它派发通知，
  告警规则页用它记历史会互相顶掉。现在引擎有独立的观察者列表
  （`addTriggerObserver` / `removeTriggerObserver`），界面走观察者。
- **`scripts/test-idle-time.swift` 的空闲阈值原来定错对象**。`idleSeconds()` 测的是
  全系统空闲，循环里一共睡了 0.5 秒，原来的 100ms 阈值会被系统噪声打中
  （实测 0.11~0.12 秒，机器一忙就红）。改成 300ms —— 仍是累加量（0.5 秒以上）的一半，
  重置坏掉照样被抓。变异测试确认过：把 `fireEvent` 改成空操作后断言报 1.2 秒，红。

### 自测覆盖

- `bash scripts/run-all-tests.sh`：**642 项断言通过，0 脚本失败**（26 个脚本）。
  其中新增：`fan-models`(35) / `fan-control`(67) / `alert-rules`(64) /
  `disk-idle-assertion`(7)。
- `scripts/test-fan-control.swift` 67 项：温度→转速线性映射、滞回、下发节流、
  90°C 兜底状态机（触发 / 冷却 / 解除 / 解除后恢复原模式）、免责声明门禁、传感器分组。
- `scripts/test-alert-rules.swift` 64 项：持续时间判定、条件中断重新计时、
  5 分钟冷却、指标缺失处理、持久化往返、契约字段名、观察者与 `onTrigger` 并存。
- `scripts/test-disk-idle-assertion.sh` 7 项：创建 → `pmset -g assertions` 确认系统登记
  → 释放 → 确认消失。
- `scripts/test-fan-models.sh` 35 项：编解码往返（含中文、`|`、`,`、`%` 转义）、
  可写风扇判定、90°C 判定边界。
- 变异测试两处：观察者派发去掉 → 告警规则测试红 2 项；
  `fireEvent` 改成空操作 → 空闲测试报 1.2 秒、红。
- `xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep -configuration Debug
  -derivedDataPath build build`：BUILD SUCCEEDED，0 error。
- `python3 scripts/check-docs.py`：全部一致。

### 未验证

- **风扇转速没有在真机上写入过**。编译通过、纯逻辑测试通过，但 SMC 写入路径
  没有端到端跑过一次。需要装上新版助手后手动验证。
- **90°C 兜底没有在真机上触发过**。触发路径是纯逻辑测的（状态机 + 写入调用），
  真机上的温度读数与写入的配合没有验过。
- **界面没有在真实窗口里逐页看过**。三个新页面是按 `docs/ui-spec-thermal-fan.md`
  写的规格实现的，规格本身没经过渲染验证。

## 应用图标重画：月相表盘 → 单体月牙（2026-10-28，v1.9.1）

### 做了什么

`scripts/make-icon.py` 整个重写，构图从「月相表盘」换成「单体月牙」：

- 深蓝紫夜空做底（`#08112C` → `#101B48` → `#26144C`），一枚冷蓝→淡紫渐变的月牙
  （`#EEF6FF` → `#9AC0FF` → `#CE92FF`）偏右居中。
- 月牙外缘一道白色亮边（`mask - 腐蚀` 求出边界环，再与「外圆减挖洞圆」求交，
  只保留外缘那一侧），月牙下方一层很淡的投影（`#050718`，模糊 26、偏移 20）。
- 背景撒三颗星，仅此而已。

### 为什么上一版「很丑」

不是配色的问题，是**放了两个主体**：

- 钟是白天的符号，月亮是夜晚的符号，语义互斥；两个大圆叠在一起没有主次。
- 月亮被钟盘的边缘啃掉一块，缺口的暗色和盘缘的蓝挨在一起，糊成一坨脏色。
- 金色指针是月亮的配色，却压在蓝色盘面上。
- 12 根刻度 + 8 颗星 + 辉光，细节太多。图标在 Dock 里只有 32~64px 可看，
  刻度会变成毛刺、指针会糊成黄斑。

图标在 Dock 尺寸下只有一个主体能活下来，所以这一版只留月牙。

### 为什么去掉光环

试过给月牙外面加一圈很淡的环。512px 下好看，32px 下糊成一圈灰边 —— 比没有更脏。
macOS 图标的体积感靠**边缘反光 + 投影**撑，不靠装饰圈。所以最后是「亮边 + 投影」。

### 试过但弃掉的方案

- **昼夜过渡圆**：上半白昼下半夜色，中间一条正弦晨昏线。渲出来像个发橙的桃子，
  完全读不出昼夜，弃。
- **暖色版**（同一构图，月牙改奶油金 `#FFFCF0` → `#FFE9BA` → `#F7C580`）：
  保留在 `make-icon.py` 的 `PALETTES["warm"]` 里，换配色只改 `DEFAULT_PALETTE` 一个常量。

### 没动的与原因

- **菜单栏图标没换**，仍是 SF Symbol `moon.zzz.fill`。菜单栏按钮是模板图
  （单色、随明暗主题反色），与应用图标是两套渲染路径。
- **`AppIcon.appiconset` 的 `Contents.json` 没动**。文件尺寸声明本来就对，
  变的只是 PNG 内容。

### 这次改动留下的坑 / 注意事项

- **月牙的 alpha 必须先挖洞再参与运算**。直接模糊一个完整的圆，会在月牙缺口处
  残留一个灰色圆盘，深色背景上非常明显。这条上一版脚本的注释里就有，保留。
- **亮边只取外缘**。`mask - 腐蚀` 得到的是整圈边界环，直接用会让挖洞那一侧
  也亮起一条边，月牙看起来像被描了双线。要再与「外圆减挖洞圆」求交。
- **`Image.load()` 的类型标注是 Optional**，Pyright 会报「Object of type None is not
  subscriptable」。加一行 `assert px is not None`。
- **构建产物要带 `-derivedDataPath build`**。不带这个参数时 xcodebuild 会把产物写到
  别处，`build/Build/Products/` 下的 `AppIcon.icns` 会保持旧版本，看不出图标有没有生效。
- **`iconutil -c iconset` 解出来只有 4 张**（16 / 32 / 128 / 256）。这是这个工程的
  正常产物形状，不是漏图 —— 上一版的 notes 里记的也是 4 张。

### 自测覆盖

- `python3 scripts/make-icon.py`：生成 10 张 PNG + `docs/images/icon.png`。
- 一致性：`sha256(docs/images/icon.png) == sha256(icon_512x512.png)`，
  实测均为 `fcea55e1aeb505dc…`（前 16 位）。
- 尺寸：10 张 PNG 的实际像素与 `Contents.json` 声明逐条对上
  （16/32/32/64/128/256/256/512/512/1024），不一致的文件数 0。
- alpha bbox `(100, 100, 925, 925)`（1024 画布），正好落在 824 内容框内；
  四个角的 alpha 为 0，中心为 255。右边多 1px 是 PIL `rounded_rectangle`
  的端点包含行为，与上一版一致。
- `xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep
  -configuration Debug -derivedDataPath build build`：BUILD SUCCEEDED。
  产物 `AppIcon.icns` 43070 字节，`iconutil -c iconset` 解出 4 张，
  逐张与 Asset Catalog 的源 PNG 比对：平均通道差 0.02、最大 3
  （PNG 重编码的舍入），与旧版图标的平均通道差是 102.93 —— 确认产物是新图标。

### 未验证

- 没有在真实 Dock 里看过。macOS 26 起系统会给应用图标叠一层液态玻璃材质，
  实际观感可能与生成图有出入，需要装到本机肉眼确认。
- 没有做深色/浅色/单色（tinted）appearance 变体。Asset Catalog 只有默认一套，
  深色模式下由系统自动处理。

## v1.9.2 — CPU 占用率的根因，以及风扇的放手机制

### CPU 占用率：不是显示 bug，是数据源错了

用户报「系统监控页 CPU 占用率显示疑似有误」。查下来是取数的地方错了。

原来的算法是把所有进程的 `cpuPercent` 加起来当整机占用，单进程的 `cpuPercent`
来自 `proc_taskinfo.pti_total_user + pti_total_system`。

**这个内核计数在本机 macOS 27.2 上是错的。** 实测（全部在本机跑过）：

| 口径 | 同一个进程烧 2.9 秒 CPU |
|---|---|
| `getrusage` / `CLOCK_PROCESS_CPUTIME_ID` | 2.867 s（真值） |
| Mach `thread_info` | 2.867 s（比值 1.000） |
| `proc_taskinfo.pti_total_user` | 0.0688 s（少 42 倍） |
| `proc_pid_rusage(RUSAGE_INFO_V4)` | 0.0688 s（跟上面一致） |

后两个一致，说明是内核这一条路径的问题，不是解码错。横向扫全机 300 多个进程，
差值在 45×–832× 之间飘，**不是固定倍率**，标定不出修正系数。

结构体布局本身没问题：`pti_virtual_size` 466 GB、`pti_resident_size` 4 MB，
跟 `ps -o vsz,rss` 完全对得上。

**改法**（`Shared/CPUAccounting.swift`）：

- 整机占用 → `host_statistics(HOST_CPU_LOAD_INFO)`，两次采样取增量。
  跟 `top` 对照：同一时刻 host_statistics 算 86.69%，top 报
  64.12% user + 24.15% sys = 88.28% 忙，一致。
- 单进程 → Mach `task_for_pid` → `task_threads` → `thread_info(THREAD_BASIC_INFO)`，
  所有线程 user+system 求和。**需要 root**（别的用户的进程拿不到 task 端口），
  所以只能在助手侧跑，应用侧进程不能自己做。
- 整机占用**不再**由各进程相加得出：内核时间（kernel_task）不属于任何用户
  进程，相加会漏；而且各进程 `cpuPercent` 口径是「占整机百分比」，相加没意义。

#### Swift 侧 Mach API 的坑（写下来免得再踩）

这个 SDK 里**没有 `Mach` Swift module**，Mach 的东西都在 Darwin 里，且几处跟 C 不一样：

- `mach_host_self()` 是真函数；`mach_task_self()` 是宏，Swift 里只有变量
  `mach_task_self_`（**没有括号**）。
- `THREAD_BASIC_INFO_COUNT` 是带 cast 的宏，Swift 导不进来，要自己算：
  `MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size`。
- `THREAD_BASIC_INFO` 在 Swift 里是 Int32，`thread_info` 要 UInt32，
  得写 `thread_flavor_t(THREAD_BASIC_INFO)`。
- `thread_info` 第三个参数是 `UnsafeMutablePointer<integer_t>`，不是 `thread_info_t`
  （那是 `integer_t *`），要用 `withMemoryRebound(to: integer_t.self, ...)` 转。

### 风扇：连续 60 秒改不动就放手

用户要求：**风扇持续 60 秒无法修改转速时（写入失败，或写后读回的实际目标转速
与预期不同），停止修改，交由系统控制；若交还控制权也失败，警告用户。**

判定逻辑抽成纯类型 `Shared/FanWriteFailureTracker.swift`（不碰 SMC，可单测）：

- 「改不动」两种都算：写入失败、写后校验不通过。
- 一次成功就清零。
- 升级条件：**距第一次失败 ≥ 60 秒** 且 **最近一次失败在 30 秒内**。
  后半条是为了区分「持续改不动」和「早先失败过一次、之后一直没再试」——
  用户把规则关掉之后，那个失败记录不该自己升级成「交还系统」。

助手侧动作（心跳每 5 秒检查一次，不依赖应用还在发指令）：

1. 标记「停止修改」→ 之后 `setSpeed`（rpm > 0）一律拒绝，返回 `fanStalled`。
   `rpm == 0`（交回系统）**始终允许** —— 那是安全方向。
2. 写模式键交回系统自动控制。
3. 交还不成功 → 记进 `releaseFailedFans`，应用侧发通知 + 界面常驻警告。

90°C 紧急兜底生效中**不**做升级交还：那时候风扇归兜底管，交回系统意味着
转速可能掉下来，而那一档是「任何规则不可覆盖」的。等兜底解除后再处理。

应用侧用回调 `FanController.onFanControlFailure` 接到 `SystemNotifier` ——
不直接调 `SystemNotifier`，免得把 UserNotifications 拖进风扇控制的依赖里
（`scripts/test-fan-control.swift` 编译的是纯逻辑子集）。

### 告警规则 90°C 限制为什么是错的

之前 `AlertRulesView` 里有一条校验：温度阈值不许 ≥ 90°C，理由是「90°C 兜底
会接管风扇」。这是把两件独立的事混成一件：

- 90°C 兜底管的是**风扇转速**（拉满），跟告警是两条路。
- 兜底生效的时候告警照样该报 —— 「温度已经到 90 了」正是最该报的时刻。

校验挪到模型上（`AlertRule.validationError`），这样能单测。风扇那条路径上的
89°C 上限**保留**：那里的区间是「规则自己映射转速的范围」，超过 90 的部分会被
兜底接管、写了也不生效，属于「配了死设置」的防护 —— 两者的性质不同。

### 顺带修的

- `FanMode` 从 `FanController.swift` 拆到 `FanMode.swift`：`FanController.swift`
  依赖助手客户端与温度监控，没法单独编译，拆出来之后「模式」这一层能脱离
  整个应用验证（`scripts/test-fan-mode-store.swift`）。
- 风扇模式不再因「风扇暂时读不到」而被清掉（`FanController.refresh` 原来会
  按当前可读风扇过滤 `modes`）。
- `AlertRuleEngine` 的观察者与 `onTrigger` 分开：之前两条消费者共用一个回调，
  后者把前者覆盖了 —— 表现为规则能触发、界面能记录，但系统通知和邮件不发。
- SMC 写后校验改成最多 8 次、每次间隔 250ms：风扇要一两秒才爬到目标，
  写完立刻读回来读到的是上一个值（用户实测「期望 1516、读回 2147」，
  2147 是写入前的旧值，实际写入是成功的）。

### 验证

- `bash scripts/run-all-tests.sh`：684 项断言，0 失败（含新增
  `cpu-accounting` 8 项、`fan-stall` 16 项、`fan-mode-store` 14 项）。
- `xcodebuild ... build`：BUILD SUCCEEDED。
- `scripts/test-cpu-accounting.sh`：Mach 路径跟 `getrusage` 比值 1.000；
  烧 4 个线程时整机占用 92.3%。
- `scripts/test-fan-stall.sh` 做了变异测试：把阈值改成 10 秒、去掉活动宽限判断，
  两种坏实现都被测试抓住。

### 未验证

- **Mach 路径只在同 uid 的进程上验证过**（自己跟自己比，比值 1.000）。
  助手是 root，对别的用户的进程能不能全部拿到 task 端口，本机没法验证 ——
  sudo 要交互输密码。批量采集时的开销也没测（非 root 下 704 个进程里只有
  2 个能拿到 task 端口，测不出 root 下的真实耗时）。
- **风扇 60 秒停摆机制没有真机触发过**。SMC 写入要靠真实硬件失败才能触发，
  本机风扇写不进的情况没出现过。判定逻辑本身有单测，但「助手心跳 → 升级 →
  交还 → 状态回传 → 应用通知」这条链没跑过。
- 90°C 强制最大转速仍未真机触发验证。

## v1.10.0 — 未响应应用误报 Telegram：判据从「问应用」改成「问系统」

### 症状

未响应应用检测一上线就反复把 Telegram 报成「未响应」，而 Telegram 用得好好的。

### 第一版为什么错：拿辅助功能去问应用

第一版判据是 `AXUIElementCopyAttributeValue(app, kAXWindowsAttribute)` 加 2 秒超时，
超时就当卡死。这条判据把两件完全不同的事混成一件：

1. 应用真的卡住，不处理消息；
2. 应用活着，只是辅助功能树响应慢或者实现得不全。

Telegram 属于第二类。它体量大、辅助功能查询经常赶不上 2 秒，
于是被反复误报。**「AX 答不上来」根本不能证明应用卡死。**

### 中间试过的一条：读内核线程状态

想过用 `proc_pidinfo(PROC_PIDLISTTHREADS)` + `PROC_PIDTHREADINFO` 读主线程
运行状态与累计 CPU 时间，只在「主线程空转」时再问应用复核。

实测（本机 macOS 27.2）：

| 场景 | 主线程 run_state |
| --- | --- |
| Telegram / 微信 / QQ / Safari / 访达（正常） | 3 = WAITING |
| `sleep` 被 SIGSTOP 挂起 | **3 = WAITING**（没变） |
| 主线程死循环的进程 | 1 = RUNNING，CPU 猛涨 |

问题是 `pth_run_state` **不反映挂起**，正常空闲和等锁死锁都是 WAITING。
这条只能证明「不正常」，证明不了「正常」，做闸门会漏掉绝大多数真卡死。
放弃了。

### 最终判据：WindowServer 自己那份状态

活动监视器（Activity Monitor）和「强制退出」窗口显示的「未响应」来自
WindowServer，用的是：

```c
CGSConnectionID cid = _CGSDefaultConnection();
ProcessSerialNumber psn;
GetProcessForPID(pid, &psn);
bool hung = CGSEventIsAppUnresponsive(cid, &psn);
```

三个符号都不是公开 API。Swift 里用 `dlsym(RTLD_DEFAULT, ...)` 取
（`GetProcessForPID` 被标成 10.9 起废弃、Swift 里直接不可用，符号本身还在，
dlsym 能拿到）。`RTLD_DEFAULT` 在 Swift 里没有常量，约定值是 `-2`。

### 实测数据

| 场景 | `CGSEventIsAppUnresponsive` |
| --- | --- |
| Telegram / 微信 / QQ / Safari / 访达 等 13 个正常应用 | 全部 `false` |
| 通过 LaunchServices 启动的 TextEdit，`kill -STOP` 之后 | **约 15 秒后转 `true`** |
| 同上，`kill -CONT` 恢复 | 半秒内转回 `false` |

那 15 秒是 WindowServer 自己的 ping 超时周期，不是我们加的延时 ——
刚卡住的十几秒里系统自己也还认为它正常。界面上要如实说明这一点。

### 附带的好处

- **不需要辅助功能授权了**。判据不经过应用，用户少勾一个系统设置。
- 「问不出结果」和「未响应」分得开：不存在的 pid 返回 `nil`，不当成卡死。
- 符号取不到时整块停用并如实显示「系统判定接口不可用」，
  **不退回猜的判据** —— 那正是 Telegram 那次误报的来路。

### 回归测试

`scripts/test-hang-verdict.swift`：符号可用性、正常应用零误报、
Deep Sleep 自己判为正常、不存在的 pid 返回 nil、批量接口一致。

真实卡死场景（SIGSTOP 一个 GUI 应用、等 15 秒）不进自动化测试 ——
光等待就 15 秒，会拖垮整个回归。这一条保留在上面的手工实测记录里。

---

## v1.10.0 — 监控曲线的两个坑：下标当 X 轴、两条线不区分 series

### 症状

系统监控页的「最近 60 秒」曲线看起来在往回倒，像乱画的；紫色那条内存线根本看不见。

### 坑一：X 轴用了数组下标

```swift
ForEach(Array(history.samples.enumerated()), id: \.offset) { index, point in
    LineMark(x: .value("秒", index), y: .value("占用", point.cpuPercent))
```

`history` 是定长 60 的环形缓冲。满了之后每采一个新点就丢最旧的一个，
**整个数组左移一格** —— 而这些点的 X 坐标是按「数组下标」算的，
于是同一个样本的横坐标从 1 变成 0、从 2 变成 1……

结果是每一帧整条曲线都被重新编号，看上去就是在往回缩、在抖动。

改：X 轴用样本自己的采集时刻（`point.timestamp`）。时间戳是绝对的，
缓冲怎么滑动都不影响已经画出来的点落在哪儿，曲线只会从左往右滑。

### 坑二：两个 LineMark 没区分 series

```swift
// 同一次循环里画两条线
LineMark(x: ..., y: .value("占用", point.cpuPercent))
LineMark(x: ..., y: .value("占用", point.memoryPercent))
```

Swift Charts 靠 `series` 区分「哪些点连成同一条线」。不传 series 时，
同一个 `ForEach` 里产生的所有 LineMark 被视为**同一条数据系列**，
于是 CPU 的点与内存的点被交替连起来 —— 画出来的是一条来回折返的锯齿，
紫线（后画）被蓝线盖住，界面上就只剩一条乱线。

改：两条线各带 `series: .value("指标", "CPU")` / `"内存"`，
插值方式也从 `.catmullRom` 换成 `.monotone` —— catmullRom 在折返数据上会
画出夸张的回头弯，monotone 不会越过相邻点。

### 验证方式：把图渲成 PNG 亲眼看

光读代码判断不了「画得对不对」。写了个探针，把修前/修后的 Chart
各渲染成一张 PNG：

- 修之前：只有一条蓝线，密集折返锯齿，紫线完全不见
- 修之后：两条平滑曲线，蓝 CPU 紫内存，方向从左往右

再用**真实采集数据**（`host_statistics64` 的 CPU ticks 差分 + `vm_statistics64`
的内存页）跑一遍，同样渲染成图确认 —— 蓝线随负载起伏、紫线平稳在 75~85%，
没有锯齿，没有回头。

### 顺带修的：同一秒内重复追加

`onAppear` 里的首次追加与定时器第一拍常常落在同一帧，两个点时间戳一模一样。
X 轴与 `ForEach` 的 id 都取时间戳，重复键会让这一帧的点被当成同一个。
加一条「距上一个点不足 0.5 秒就跳过」的守卫。

---

## v1.10.0 — AI 保活「编辑任务打开新建页」的根因

### 症状

进 AI 保活页，第一次点某条任务的编辑按钮，打开的总是**新建表单**。
关掉这个新建页，再点一次编辑，才正常进到那条任务。

### 根因：sheet 的内容闭包求值时机早于状态写入

原来的写法是两个状态：

```swift
@State private var showEditor = false
@State private var editingTask: KeepAliveTask?

// 点编辑
editingTask = task
showEditor = true

.sheet(isPresented: $showEditor) {
    KeepAliveTaskEditor(task: editingTask) { ... }
}
```

问题出在两处叠加：

1. `.sheet(isPresented:)` 的**内容闭包在 sheet 呈现的那一轮 body 求值时才被调用**，
   而不是「点击的那一刻」。这一轮里 `editingTask` 还没写进去 —— SwiftUI 的
   `@State` 写入要等下一轮渲染才生效。
2. `KeepAliveTaskEditor` 把 `task` 存成 `let task: KeepAliveTask?`，
   **构造时定型**，之后不再跟着 `editingTask` 变。

于是编辑器永远拿到第一次求值时的 `nil` —— 也就是新建页。

为什么第二次点又正常？关掉 sheet 后 `showEditor` 变 false，`editingTask` 这时
已经是那条任务了；第二次点击时 `showEditor` 从 false 变 true，触发的求值里
`editingTask` 有值了，所以编辑器拿到正确的任务。**第一次点击写进去的值被
「下一次求值」消费掉了，所以要两次才成。**

### 实测复现

写了个最小 SwiftUI 程序，把旧写法与新写法各跑一遍，打印编辑器 `onAppear`
时拿到的 task：

```
[OLD] click edit: editingTask=TASK, showEditor=true
[OLD] editor onAppear, task=nil          ← 旧写法拿到 nil
[NEW] click edit: target.task=TASK
[NEW] editor onAppear, task=Optional("TASK")   ← 新写法正确
```

旧写法稳定复现「拿到 nil」，新写法稳定拿到正确值。

### 改法：`.sheet(item:)`

```swift
struct KeepAliveEditorTarget: Identifiable {
    let id = UUID()
    let task: KeepAliveTask?
}

@State private var editorTarget: KeepAliveEditorTarget?

.sheet(item: $editorTarget) { target in
    KeepAliveTaskEditor(task: target.task) { ... }
}
```

`.sheet(item:)` 的内容闭包拿到的是**那个 item 本身**，不是外部的
`@State`。点击时把 task 装进 target 里一并交出去，闭包求值时手里就有值。

每次点击都造新的 target，`id` 随之变化 → sheet 内容重建 → 表单不会残留
上一条任务填过的字段。旧写法「关掉再点才正常」的副作用（表单状态残留）
也一并没了。

### 这条坑的通用形状

**`@State` + `.sheet(isPresented:)` + 子视图把参数存成 `let`** —— 这三样
同时出现时，内容闭包拿到的是「上一轮」的值。凡是要把「当前选中的那一条」
传进 sheet，都该用 `.sheet(item:)`，不要用两个状态拼。

## v1.9.3 — 温度监控「不刷新」的根因：校准参考通道

用户报「温度监控疑似无法正常刷新」。查下来采集链是好的，**坏的是取最高温
这件事本身** —— 界面上那个数字被一个恒定值钉死了，看起来就像不刷新。

### 采集链是活的（先排除这条）

- 助手日志 `/var/log/com.skyc8266.deepsleep.helper.log`：502 次
  `getTemperatureSnapshot` 请求里 478 次间隔正好 10.0 秒，没有断流。
- 直连助手 socket 连采 13 次，每次都拿到 36 个传感器；`PMU tdie*` /
  `PMU2 tdie*` / `PMU tdev*` 全部在动（65 秒内 31 条通道里 27 条变了，
  幅度 0.1–1.8°C）。
- 结论：请求发出去了、助手回了、数据是真的。

### 真正的病根：`tcal` 校准参考通道参与取最高温

`PMU tcal` / `PMU2 tcal` 是 IOHID 报出来的**校准基准**，不是实时温度 ——
本机实测它们恒为 51.85°C，几十分钟一动不动。而 `maxCelsius` 原来直接
`readings.map(\.celsius).max()`，把这两条算进去了，于是：

- 496 条历史采样里 **483 条**的「最高温度」都是 51.85°C；
- 13 次连采里，含 tcal 只有 2 种不同的最高值，去掉 tcal 有 12 种。

真实 die 温度在 45–53°C 之间浮动，但只要 tcal 的 51.85 压在上面，
界面上的「最高温度」就永远不变。**用户看到的「不刷新」是这个。**

修法（`Shared/FanModels.swift`）：

- `TemperatureSnapshot.isReferenceSensor(_:)` —— 名字含 `tcal` 即校准参考；
- `maxCelsius` 与 `triggersEmergency` 改用 `liveReadings`（去掉校准通道）；
- 界面上仍显示它们，但单独归到「校准参考」组并说明不参与判定 ——
  用户有权知道这台机器报了什么，只是不该让它冒充最高温。

`ThermalSensorGroup` 新增 `.reference` case。**分类顺序要 tcal 最先判**：
`PMU2 tcal` 也含 "pmu2"，晚判会被 SoC 组吞掉。

### 顺带订正的：温度到底走不走助手

v1.9.0 那节写的是「温度不走助手」（IOHID 通道普通进程就能读）。**实际实现
不是这样** —— `ThermalMonitor` 一开始就调助手的 `getTemperatureSnapshot`。
`Shared/FanModels.swift` 与 `ThermalMonitor.swift` 的文件头注释都写着这个
决定，界面文案却还写着「不需要特权权限」，两处对不上。

现在统一成走助手，理由是应用侧与助手侧需要**同一份数据源**：助手要在应用
退出后独立做 90°C 兜底，两边读数不一致会出现「应用说没超、助手说超了」
或反过来。`ThermalView` 的注释与界面文案一并改正。

### 顺带修的：同名通道没合并

`gas gauge battery` 一次会来 6 条（实测 31.0 ×4、29.6、29.0）。
`ThermalView` 的副标题写着「同名通道已合并，显示其中的最高值」——
但 `ThermalMonitor.apply()` 里**根本没做合并**。文档承诺了没实现。

新增 `TemperatureSnapshot.mergingDuplicates()`，同名取最大值（保守方向：
宁可显示偏高一档，也不漏掉偏热的那一路），保留原始顺序。

### 顺带修的：「N 秒前更新」自己不走

`updatedText` 按当前时间算，但视图只在 `@Published` 变化时重算 ——
采样周期 10 秒，所以这个计时器平时一直停在「刚刚更新」，反而加重了
「没在刷新」的观感。改用 `TimelineView(.periodic(from: .now, by: 1))`，
每秒自己走一次。

### 验证

- `scripts/test-fan-models.swift`：新增 13 项断言（tcal 识别、最高温排除、
  校准超阈不触发兜底、同名合并规则、合并后顺序与时间戳）。
- `scripts/test-fan-control.swift`：新增 2 项断言（tcal → 校准参考组）。
- `bash scripts/run-all-tests.sh`：全绿。
- `xcodebuild -configuration Debug`：BUILD SUCCEEDED。

### 未验证

- **界面上「最高温度」会不会真的跳动，没在真机上看过**。判定逻辑与数据
  都验过了（12/13 次采样最高值不同），但 SwiftUI 层的实际刷新表现要用户
  打开温度监控页确认。
- 90°C 兜底判定改成只看真实传感器后，**没有真机触发过**（本机跑不到
  90°C）。校准通道本来也到不了 90°C，所以这条改动对兜底行为的影响是
  「理论上不变」，但没实测。

## v1.9.3 — 系统监控页接回温度（同一件事故的另一半）

上一节修的是「温度页显示的最高温不动」。这一节修的是**另一处**：系统监控页
上的 CPU 温度那一格，从 v1.7.4 起一直写着「等待后续更新」。

### 为什么是「等待后续更新」

不是没做完，是**做不了**。v1.7.3 那版 CPU 温度走 SMC
（`DeepSleepHelper/SMCTemperature.swift`），Apple Silicon 上 firmware 根本不
回 SMC 温度 key —— 实测 `dataSize = 0`，读出来永远是空。

v1.7.3 的对策是「读到空采样 → 自动把 `cpuTempEnabled` 写成 false 并落盘」，
v1.7.4 干脆把界面上那个开关锁成 `.constant(false)` + `.disabled(true)`，
文案改成「等待后续更新」。功能就这么下架了。

### 但用户存档里的 false 是自动写进去的

本机 `monitorConfig.v1` 实测（升级前）：

```json
{ "cpuTempEnabled": false, "cpuTempHighCelsius": 90,
  "ramHighPercent": 95.52, "cpuHighPercent": 95.75,
  "singleProcessRAMBytes": 8589934592, "sampleIntervalSeconds": 5, ... }
```

`cpuTempEnabled: false` **不是用户关的** —— 那版界面上它是锁死的，用户改不了。
是这个 false 一路躺在存档里，等着功能回来时被一起带上。

所以光改代码不够：光改代码的话，升级后开关还是关的，功能等于没接回来。

### 迁移：为什么用独立 key，而不是加个版本字段

最自然的做法是给 `MonitorConfig` 加一个 `schemaVersion: Int`。**不能这么干** ——
`MonitorConfig` 的 `Codable` 是合成出来的，加一个非可选字段会让**所有老存档
解码失败**（缺 key → decode 抛错 → `load()` 回落 `.default`），等于把用户改过
的 RAM/CPU 阈值、单进程阈值、采样间隔全冲成默认值。

改用独立的 UserDefaults key `monitorConfig.migrated.cpuTempIOHID` 存迁移标记：

- 不碰存档格式，老配置照常读；
- 标记落盘后不再重复执行 —— 用户之后自己把开关关掉，`load()` 不会改回来；
- **只动 `cpuTempEnabled` 一个字段**，其余用户改过的值原样保留。

迁移挂在 `MonitorConfig.load()` 上（`SystemMonitor.start()` 和系统监控页都走它）。

### 取数：订阅 `ThermalMonitor`，不再自己读

`SystemMonitor` 原来在 `tick()` 里每 5 个 tick 调
`ProcessStatsProvider.shared.fetchCPUTemperature()`（SMC 那条死路）。现在改成
订阅 `ThermalMonitor.shared.$hottestCelsius`。

**为什么用 Combine 订阅，而不是直接读 `ThermalMonitor.shared.hottestCelsius`**：

`ThermalMonitor` 是 `@MainActor` 上的单例，`SystemMonitor.tick()` 跑在**自己的
串行队列**上。跨队列同步读 MainActor 隔离的状态有死锁风险 —— 而
`SystemMonitor.liveSnapshot()` 里已经有 `queue.sync`，两条路撞上就是死锁。

订阅拿到的回调天然在 MainActor 上（`@Published` 变化在主线程发出），回调里把
判定投递到自己的队列，和 `tick()` 互斥。

温度来源与 90°C 兜底**同一份数据**（助手侧 IOHID 私有温度事件通道），应用侧
和助手侧读数不会打架。

### 判定逻辑抽到 Shared/

阈值和冷却是这块唯一会「静默出错」的地方：阈值取错 → 正常温度下弹窗轰炸；
冷却写错 → 温度在阈值附近抖动时反复告警。两者都不 crash，只让人觉得「这功能
有问题」，很难定位。

新增 `Shared/CPUTemperatureAlert.swift`（纯逻辑，只依赖 Foundation）：

- `decide(observedCelsius:now:isEnabled:)` 返回 `.belowThreshold` /
  `.suppressedByCooldown` / `.report`；
- **判定本身不改状态**，`markReported(at:)` 显式调用 —— 这样「更新冷却时间戳」
  这一步是显式的，不会在一次纯判定里悄悄改了状态。

### 顺带修的：测试在改用户自己的配置

`scripts/test-monitor-config.swift` 原来用 `UserDefaults.standard` 读写
`monitorConfig.v1` —— **跑一次测试就把用户真的监控配置改了**（阈值、采样间隔
全丢）。这是既有行为，不是这次引入的，但迁移逻辑会往真实偏好域里写标记，
必须隔离。

改法：测试注入独立的 suite。存储位置通过环境变量
`DEEPSLEEP_MONITOR_CONFIG_SUITE` 传 —— 因为 `MonitorConfig` 的存储位置是
`static let`，**类加载时只算一次**，测试代码在运行时改不了它，环境变量是唯一
能在进程启动前定好它的入口。

跑完确认过真实域没被碰：`cpuTempEnabled` 仍是 false、没有迁移标记。

### 验证

- `scripts/test-cpu-temperature-alert.swift`（新，15 项断言）：阈值判定、冷却
  边界（299 秒压住 / 300 秒放行）、读数缺失、开关关闭、阈值为 0、判定不改状态。
- `scripts/test-monitor-config.swift`：新增 9 项断言（迁移把开关还回去、不碰
  其它阈值、标记落盘、用户主动关掉后不改回）。
- **变异测试 3 处，全部被抓住**：迁移不还开关 → 红；迁移顺手重置 RAM 阈值 →
  红；标记判断写反 → 红。源码已恢复。
- `bash scripts/run-all-tests.sh`：769 项断言全过，0 失败。
- `swiftc -typecheck`：`MonitorConfig.swift` + `CPUTemperatureAlert.swift` 干净。

### 未验证

- 界面上温度数字会不会真的跳动，仍要用户打开系统监控页确认。
- 迁移只在**本机这份存档**上验过（单元测试用的是构造出来的老存档）。真机
  上跑一遍迁移、确认用户改过的阈值还在，才算端到端验过。

## v1.9.3 — 工具箱三个新工具的落地与实测坑

三个工具（图片超分 / lsof 查询 / Shell 配置）由三个工程师并行实现。
验收时逐个跑真实路径，抓到几个**不跑就发现不了**的问题。

### lsof：退出码非 0 不等于「没找到」

**现象**：查一个明明在监听的端口，界面显示「没有占用」。

**根因**：lsof 在**混合查询**时，只要有一个分支没匹配上就返回退出码 1，
但另一个分支的结果照常输出到 stdout。实测 `-iTCP:49217 -iUDP:49217`
（TCP 有、UDP 没有）：退出码 1、stderr 空、**stdout 里有 9 行有效记录**。

原实现是「退出码非 0 且 stderr 空 → 返回空列表」，正好把有结果的查询
报成「没找到」。

修法（`LsofService.interpret(_:)`）：**先看 stdout**。stdout 有内容就照常
解析，stdout 空才看 stderr 决定是「没找到」还是「真出错」。

改成独立的纯函数是为了能单独测 —— 原来的 `query` 是 private 且要真的跑
lsof 才能触发。

### lsof：错误文案是系统那句废话

`LsofError` 只实现了 `CustomStringConvertible`，没实现 `LocalizedError`。
`error.localizedDescription` 给的是系统默认的
"The operation couldn't be completed. (… error 0.)" —— 用户看到的是
一个错误码，不是「端口号必须是 1–65535 之间的整数」。

补上 `LocalizedError` + `errorDescription`。

### CoreImage 没有独立的 bicubic / nearest 缩放滤镜

**现象**：双三次和最近邻放大出来的图**全黑**。

**根因**：CoreImage 里没有 `CICubicTransform` 和 `CINearestNeighborScale`
（实测 `CIFilter(name:)` 都返回 nil）。`applyingFilter` 对不存在的滤镜名
**静默返回空图**，不报错 —— 于是放大结果一片黑，界面上还显示「成功」。

CoreImage 缩放类滤镜只有 `CILanczosScaleTransform`。所以：

- Lanczos → `CILanczosScaleTransform`；
- 双三次 → CoreGraphics 的 `kCGInterpolationHigh`；
- 最近邻 → CoreGraphics 的 `kCGInterpolationNone`。

后两条直接 `CGContext.draw(_:in:)`，不经过 CoreImage。

**「滤镜名写错不报错」这件事本身值得记** —— 以后用 `applyingFilter`
拼字符串滤镜名，务必先确认它存在。

### CIContext 没有「渲到 CGContext」的重载

`CIContext.render` 只有 `toBitmap:` / `toCVPixelBuffer:` / `toIOSurface:` /
`toMTLTexture:`，没有直接渲到 `CGContext` 的。

Lanczos 那条路走 `CVPixelBuffer` 中转（CIImage → BGRA pixel buffer →
CGImage）。这跟 VideoToolbox 那条路共用一套像素缓冲代码 —— 两条路都用
`kCVPixelFormatType_32BGRA`。

### 读像素别用手搓的 CGBitmapContext

**现象**：测试里读放大图的像素，红区读出来是 `(255,255,51)`（黄），
蓝区读出来是 `(4,51,255)` —— 颜色明显串了。

**根因**：`premultipliedLast + byteOrder32Little` 这个组合在 CoreGraphics
里语义很别扭 —— 写入时颜色被预乘过，读回来时又按另一套解释，还带一堆
舍入残渣（红像素读成 `(255,38,0,255)`、蓝像素读成 `(4,51,255,255)`，
那 38/51/4 全是预乘舍入残留）。用它写断言就变成在测舍入误差。

改用 CoreImage 的 `CIFormat.RGBA8` 读 —— **非预乘、字节序确定的 RGBA**，
读出来就是通道本身。

### 纯色分块图区分不了插值核

第一版测试用「左半红右半蓝」的图，断言「放大后颜色没串」。这个断言能抓
通道错位，但**抓不到用错插值核**：纯色区里任何插值方式输出都一样。

实测把最近邻换成双三次，纯色分块图的断言**全绿**。

改成再加一张**渐变图**，数「连续三像素值完全相同」的次数：

| 算法 | 三连相等处数 / 256 像素 |
|---|---|
| Lanczos | 2 |
| 双三次 | 10 |
| 最近邻 | 64 |

最近邻是阶梯（每个源像素放大成一整块），高质量插值是平滑过渡。这个
指标能分辨三者。

### 神经网络超分的实际限制

`VTSuperResolutionScalerConfiguration`：

- `init()` 不可用，必须用 `initWithFrameWidth:frameHeight:scaleFactor:inputType:usePrecomputedFlow:qualityPrioritization:revision:`，返回 nullable；
- `scaleFactor` 只读；
- `configurationModelStatus` 在 **configuration** 上，不在 `VTFrameProcessor` 上；
- 图片输入的**边长上限 1920**（视频输入宽 1920、高 1080）；
- 只支持 4 倍（`supportedScaleFactors` 可查）；
- 模型没下载完时 `configurationModelStatus == .downloadRequired`，此时应该早退
  并提示用户，而不是硬跑。

### 图片超分的验证

- `scripts/test-image-upscaler.swift`（新，84 项断言）：四种算法 × 各支持倍数
  的真实放大，断言输出尺寸、像素总数、**像素颜色没串**、竖直方向没串；
  渐变图区分插值核；神经网络超分的超限报错、倍数报错；PNG 读写往返。
- **变异测试 3 处，全部被抓住**：最近邻→双三次（红）、Lanczos→最近邻（红）、
  pixel buffer 格式搞错（9 项红）。
- lsof 的变异测试 2 处：退回旧退出码语义（3 项红）、去掉 `LocalizedError`
  （8 项红）。

### Shell 配置：真实文件确认没被碰

跑完整测试前后对比 `~/.zshrc` / `~/.zprofile` / `~/.zshenv` 的 md5 与
修改时间：**三个文件的指纹完全没变**，也没多出新的备份文件。

这条是这个工具最该验的 —— 它直接动用户的启动文件，测试跑一次就改一次
用户配置的话，这个工具本身就是危险的。

## v1.11.0 — 界面整体重做：设计系统、信息架构，以及几个踩到的坑

这一版只动界面，功能、协议层、特权助手一行没改。改动铺开在 27 个视图文件上，
做法见 `docs/ui-spec-2026-refresh.md`。

### 为什么要先立一层设计系统

改之前统计过一遍：视图里的圆角有 12 种取值（2/3/4/6/7/8/9/10/12/14/16/18），
水平内边距散着 6 种（4/7/9/10/12/14）。这种状态下「统一一下圆角」这种需求
根本没有落点 —— 改一处要在 27 个文件里改，改漏一个页面就更不齐了。

所以第一步不是改页面，是加 `DeepSleep/Views/DesignSystem.swift`：间距刻度
（2/4/8/12/16/20/28）、圆角（控件 8 / 小标签 12 / 卡片 16 / 焦点卡 20）、
语义色（好 / 注意 / 危险 / 中性 / 强调）全放一处，页面只准用 `DS.*`。

改完的验收方式是 grep：视图里 `cornerRadius: 数字` 与
`padding(.horizontal, 数字)` 应当**一处都不剩**。目前是 0。

### 组件签名必须向后兼容

`SectionCard` 之类是几十个页面共用的。给它加「标题栏右侧的操作」很容易，
但**加参数的位置有讲究**：`content` 必须是最后一个参数，否则所有
`SectionCard(...) { ... }` 这种尾随闭包调用点会全部错位到新参数上，
编译错误会散落在几十个文件里。所以新能力走带默认值的可选参数，
`accessory` 放在 `content` 前面。

### Table 放进 ScrollView 里必须自己给高度

`NavigationSplitView` 的 detail 列是一个 `ScrollView`，页面内容都在里面滚动。
把原生 `Table` 放进 `ScrollView` 而不给固定高度，表格会自己撑开、把外层的
滚动条顶掉。进程优先级、lsof、监控进程排行、运行日志、快速退出名单这几页
都踩到了，解法是给表格一个确定高度常量（`processTableHeight` /
`logListHeight` / 420pt 之类），让它自己内部滚动。

### Table 在 macOS 26 上的两个 API 变化

- `Table` 现在要求 rows 闭包，`TableColumn` 的构造方式和旧版不同。
- `Slider` 变成泛型了，`Slider(value:in:)` 在推断不出类型时会报错，
  需要显式给 `Double`。

### 玻璃不是越多越好

macOS 26 的 `glassEffect` 很好看，但整页都用会互相干扰：卡片之间没有主次，
所有东西都在抢注意力。最后只用在**焦点元素**上 —— 总览页的状态卡，
以及少量浮层；普通内容卡用材质 + 细描边（`glassCard`）。

### 同一状态不要出现两次

总览页原来有个结构性问题：同一个状态在屏幕上出现三遍 —— 顶部胶囊说「几项生效」，
侧边栏底部说「完全控制已启用」，下面的「保持清醒」卡里又列一遍开关。
现在顶部一张玻璃状态卡说清「现在是什么状态 + 下一次动作」，侧边栏底部只留
一行「保持清醒中」，其余交给总览页。**页面职责要分层**：侧边栏给全局摘要，
详情页给全局详情。

### 状态一律「颜色 + 文字」双编码

温度分档原来只靠颜色区分正常 / 偏高 / 过高 / 紧急。色弱用户看不出来，
截图转发到别人那里也不知道是哪个档。现在每一档都带文字，颜色只是辅助。
这条对所有状态都适用：告警级别、断言是否生效、风扇模式、助手是否就绪。

### 并行改 27 个页面的做法

六个 worker 各自负责一组页面，每人**在自己的沙箱副本里**改并编译
（`rsync` 到 `/tmp/ds-xx`，在副本里 `xcodegen generate` + `xcodebuild`），
编译通过后只把自己那几个文件拷回主仓库。好处是每个 worker 拿到的是干净的
基线，不会被别人正在改的文件干扰；坏处是要多做几次编译。

**沙箱有个坑**：`rsync --exclude 'build*'` 会把 `scripts/build-release.sh`
一起排除掉 —— `build*` 这个模式匹配所有层级，不只是根目录。症状是
`check-docs` 负向测试误报失败，看起来像改了文档校验器，其实是沙箱缺文件。

### 三处新增的交互（不是纯换皮）

1. 进程优先级页：nice 值改成步进器，点一下就写一次特权请求，不再等「应用」。
2. 网络唤醒页：新增手动填 MAC 地址的发送入口，不用先扫到设备。
3. 挂起检测页：直接列出检测结果并可忽略 / 强制退出；电源设置页开关写入后
   回读一次真实值，取消授权时开关会弹回实际状态。

这三处都只调已有的公开接口，Core 没动。

### 没做的

- 侧边栏快捷键（⌘1–⌘9 直达页面）：还没做，等确认了现在的分组顺序再定，
  免得键位跟页面位置对不上。
- 视觉验收：这一版只做了编译与逻辑回归，没做离屏渲染截图。密度、行高、
  卡片在 760pt 内容宽下的表现，要人眼过一遍。

## v1.11.1 — WOL 拿不到 MAC 的根因：arp -a 对第三方二进制返回空

### 现象

网络唤醒页扫得到设备 —— ping 回应了 9 台，列表里也有 9 行 —— 但每一行的
MAC 地址那一列都是空的。设备行里写着「没有 MAC，发不了」，勾选框是灰的，
「发送魔术包」按钮点不动。用户看到的就是「扫到设备了，但一台都唤醒不了」。

### 根因

两件事叠在一起。

一，`DeepSleep/Core/WakeOnLANService.swift` 里读 MAC 的主路是
`/usr/sbin/arp -a`（外加 macOS 26 起的 `arp -l -a` 邻居表）。这个命令在
Deep Sleep 这样的第三方二进制里派生的进程里**返回 0 行、退出码 0、没有
stderr** —— 不报错，就是空的。同一台机器上用 Apple 自带的
`/usr/bin/python3` 派生同一个命令，能出 286 行。

所以第一遍、第二遍 ARP 读到的表都是空的，ping 扫出来的在线设备全都只剩
IP。合并时没有 MAC 的条目照样进列表（不隐藏设备是对的），但每一台都
发不了魔术包。

二，`DeepSleep/Resources/Info.plist` 里没有 `NSLocalNetworkUsageDescription`。
macOS 15 起，访问局域网要声明这个用途；没声明时系统**静默拒绝**（不弹窗，
没有日志），第三方二进制读邻居缓存这类操作就会变成空结果。声明补上后，
系统会在第一次访问时弹窗询问「是否允许 Deep Sleep 访问本地网络」。

### 修法

三处：

1. `DeepSleep/Resources/Info.plist` 加 `NSLocalNetworkUsageDescription`：
   「需要访问本地网络才能扫描同一网段里的设备并发送网络唤醒包。」
2. `DeepSleep/Core/WakeOnLANService.swift` 加一条 MAC 后备路径。
   ~~ARP 表里没有 MAC 的在线 IP，逐个跑 `/sbin/route -n get <ip>`，从输出里的
   `lladdr:` 行取链路层地址~~ —— **这条已经删掉了**：macOS 26 上
   `route -n get` 根本不输出 `lladdr:` 那一行（终端 shell 里跑也不输出），
   留着只会让界面白等一轮（最多 64 次进程启动、10 秒预算）还拿不到结果。
   现在改成请 root 的特权助手代读邻居表，详见下面
   「网络唤醒扫得到设备却发不了包」一节。
   - 解析仍然是纯函数（`NetworkScanner.parseClassicARP(_:)` /
     `parseNeighborTable(_:)` / `parseNetstatNeighbors(_:)`，参数是文本），
     回归测试在 `scripts/test-wol-neighbor-table.swift`。
3. 界面把三种情况分开说，不再静默：
   - (a) 扫到设备且有 MAC → 可唤醒；
   - (b) 扫到设备但没有 MAC → 设备列表上方写一行「有 N 台设备在线，但没
     拿到 MAC 地址，发不了唤醒包」，并指向「系统设置 → 隐私与安全性 →
     本地网络」；设备行的结果列也标「没拿到 MAC，发不了」；
   - (c) 一台都没扫到 → 仍是「未扫到设备」，空态文案里补上「可能被系统
     拒绝了本地网络访问」这条可能。
   区分靠 `WoScanSummary`（有 MAC 的台数 / 缺 MAC 的台数），是个纯结构体，
   可单测。

「扫描中 / 未扫描 / 未扫到设备」这三个状态没动，后备路径不参与状态判断。

### 本地网络权限

macOS 15 起，任何要访问局域网的 App 都得在 Info.plist 里写
`NSLocalNetworkUsageDescription`，并在首次访问时由用户授权。授权入口在
「系统设置 → 隐私与安全性 → 本地网络」，列表里能看到 Deep Sleep 的开关。

没授权时的症状是**静默**的：不弹窗、不报错、命令返回空。用户只能看到
「扫不到设备」或者「拿不到 MAC」，所以界面上必须把这句写出来 ——
不然用户会一直以为是网络本身的问题。

授权后如果还是拿不到 MAC，那是内核路由缓存里本来就没有这条邻居记录
（设备挡了 ICMP、又没和这台 Mac 通过信），这时只能手填 MAC。

## v1.11.1 — 设备诊断扩项：新增了哪些检查、怎么读数据、哪些项在普通用户下拿不到

设备诊断原来一次跑二十来条命令，覆盖机型、内存、温度、卷空间、电池、系统版本、
电源断言、代理、防火墙这一圈。用户说「太少了」，这一版把覆盖面扩到 **21 项新检查**，
分成四个新分组。全部只读，没有一条写操作，也没有一条要管理员权限。

### 新增了什么

**硬件与固件**（`system_profiler SPHardwareDataType` / `SPDisplaysDataType` / `SPStorageDataType`）

- 系统固件版本：Apple Silicon 机型能装哪些系统版本由它决定。
- CPU 核心构成：把「8 核」拆成「4 性能 + 4 能效」，能效核才是省电的关键。
- 内存构成：容量 + 插槽数。Apple Silicon 是统一内存，没有插槽，界面上直接写明
  「统一内存（无独立插槽）」，不编一个插槽数出来。
- 显卡：型号、GPU 核心数、显存（Intel 独显才有显存这个字段）。
- 磁盘 SMART 状态：逐块物理盘看自检结果，不是「已验证」就报需要注意。
- SMC 温度传感器：只判断控制器在不在位。温度读数本身要走特权助手，
  所以这里写明「读数见「最高传感器温度」」，不重复报一个数。

**能耗与电源**（`pmset -g batt` / `pmset -g` / `pmset -g sched` / `top -l 2`）

- 电源来源与电量：交流电还是电池、当前百分之多少。
- 阻止自动睡眠的进程：`pmset -g` 里 `sleep 1 (sleep prevented by ...)` 那一段。
  **powerd、coreaudiod 这类系统组件常驻在里面**，只有第三方程序才值得提醒，
  界面会把两者分开写（「1 个第三方程序正在阻止睡眠」，详情里列出全部）。
- 定时唤醒计划：`pmset -g sched`。没有输出就是「没有定时唤醒计划」，
  这是一个有效结论，不是「读不到」。
- CPU 占用 Top 5：用 `top -l 2` 取最后一次采样的瞬时值。
  `ps -o %cpu` 算的是进程启动以来的平均值，拿它报「当前谁在烧 CPU」会误导，
  所以没用 ps。

**系统状态与日志**

- 时区：从 `/etc/localtime` 指向的 zoneinfo 路径里读，不需要任何权限。
- 网络时间同步：`systemsetup -getusingnetworktime`。见下面的「拿不到」。
- 启动模式：`SPSoftwareDataType` 的 `Boot Mode`。安全启动（Safe Mode）标成需要注意 ——
  很多「一重启就好」的毛病就是安全启动模式造成的。
- 当前用户与权限组：`id -Gn`。是否属于 admin 组写进值里。
- 磁盘 inode 使用：`df -i /`。空间还够但 inode 用光是另一种「写不进去」。
- 崩溃与内核转储报告：读 `~/Library/Logs/DiagnosticReports` 与
  `/Library/Logs/DiagnosticReports`，数 `.panic`（内核崩溃）与总份数，给出最近一份。

**扩展与加固**

- 第三方系统扩展：`systemextensionsctl list`，去掉 Apple 自带的，
  列出名字、bundle id、启用状态。
- 安全虚拟内存（交换空间加密）：关了会报需要注意 —— 睡眠时内存内容明文落盘。
- 激活锁：没绑 Apple ID 的机器转手后会被别人锁住。
- hosts 生效条目：去掉注释与空行后的真实条目数。
- 第三方开机项：`~/Library/LaunchAgents`、`/Library/LaunchAgents` 与两个 Daemons 目录里
  非 `com.apple.*` 的 plist（原来只有数量，现在给出名字与路径）。

### 怎么读的数据

- 全部命令走 `DeviceDiagnostics.runShell` 这一个封装：后台队列跑、管道并发读、
  超时杀掉、不留僵尸进程。**没有另起一套进程逻辑。**
- 新增命令的超时收到 3~5 秒（比原来 10 秒的默认更紧），免得一个慢命令把整轮拖长。
  实测：`system_profiler` 约 0.3 秒，`top -l 2` 约 1.8 秒，其余都在 0.1 秒内。
- 13 条新命令互不依赖，一起并发跑，整体仍在 10 秒以内。
- 解析与判定放在 `DeepSleep/Core/DiagnosticsExtras.swift`（纯逻辑，只依赖 Foundation），
  采集仍在 `DeepSleep/Core/DeviceDiagnostics.swift`。这样判定层能被
  `scripts/test-diagnostic-rules.swift` 单独编译起来跑断言，不用启动 App。
- 新增类型一律 `Dg` 前缀（`DgExtraFacts`、`DgHardwareProfile`……），避免跟别的并行改动重名。

### 哪些项在普通用户下拿不到

| 检查项 | 现象 | 原因 |
| --- | --- | --- |
| 网络时间同步 | 「无法读取（systemsetup 需要管理员权限，诊断不请求提权）」 | `systemsetup` 只允许管理员跑。诊断坚持不请求提权，所以如实说读不到。 |
| 最高传感器温度 | 「无法读取（特权助手未运行或不支持温度快照……）」 | 走特权助手；助手没起来就是读不到。 |
| 内存占用 Top 10 | 「无法读取（读取进程快照失败……）」 | 同上，进程快照需要助手。 |
| SMC 温度读数 | 只报控制器在不在位 | Apple Silicon 的温度读数要特权助手，普通用户拿不到具体数值。 |
| 内存插槽数 | Apple Silicon 上没有这个字段 | 统一内存架构本来就没有插槽，界面写明「无独立插槽」，不是失败。 |

**读不到就是读不到**：这些项在报告里是「无法读取（原因）」，严重度仍然是「正常」，
不会混进「需要注意」里。判定层有一条断言专门守这件事：所有读不到的项都必须是
正常项、都不能带处理建议。

### 顺带修掉的三个解析坑

1. `df -i` 的**表头里也有 `%iused` 这一列**。按列号直接取会把表头当数据，
   现在先定位表头再取下面第一行。
2. `pmset -g batt` 的电量行上面那行有 `(id=9109603)`，里面也有数字。
   直接取全文第一个数字会拿到电池 id 而不是电量，现在只取带 `%` 的那一行。
3. `SPStorageDataType` 里同一块物理盘会被多个卷重复列出来，还混着 `Disk Image`
   （挂载的磁盘镜像，不是真盘）。现在按「盘名 + 介质类型」去重并跳过镜像 ——
   否则 SMART 会误报成「3 块盘没通过自检」。

### 回归

`scripts/test-diagnostic-rules.swift` 从 84 项断言加到 167 项，覆盖：
每个解析器「有输出时能解析」「没输出时是 nil / unavailable」，
以及新条目的严重度判定（SMART 没通过、安全启动、安全虚拟内存关闭、
激活锁关闭、第三方程序阻止睡眠、内核崩溃、占满一整核 → 需要注意）。

## v1.11.1 — NPU / GPU 使用率：能读到什么、读不到的是什么、为什么

结论先说：**GPU 能读到，NPU 读不到**。GPU 走 IOKit 的 `IOAccelerator` 性能计数器，
普通用户进程就能读，不需要特权助手；NPU 在 macOS 上根本没有暴露给应用的接口，
界面上如实写「不可用」并说明原因，没有拿 0 冒充。

### GPU：读得到，且是系统自己报的数

来源是 IORegistry 里 `IOAccelerator` 服务的 `PerformanceStatistics` 属性。
命令行看到的原始形态：

```
$ ioreg -r -d 1 -w 0 -c IOAccelerator
+-o AGXAcceleratorG14G  <class AGXAcceleratorG14G, id 0x100000375, registered, matched, active, busy 0 (10433 ms), retain 109>
    {
      "model" = "Apple M2"
      "gpu-core-count" = 10
      "PerformanceStatistics" = {"In use system memory (driver)"=0,"Alloc system memory"=4071260160,"Tiler Utilization %"=32,"recoveryCount"=0,"lastRecoveryTime"=0,"Renderer Utilization %"=32,"TiledSceneBytes"=950272,"Device Utilization %"=33,"SplitSceneCount"=0,"Allocated PB Size"=79691776,"In use system memory"=478560256}
      ...
    }
```

三个百分比计数器（`Device Utilization %` / `Renderer Utilization %` /
`Tiler Utilization %`）就在这一行里。同一台机器连着读几次，值是会变的：

```
$ for i in 1 2 3; do ioreg -r -d 1 -w 0 -c IOAccelerator | grep -oE '"(Device|Renderer|Tiler) Utilization %"=[0-9]+' | tr '\n' ' '; echo; sleep 2; done
"Tiler Utilization %"=10 "Renderer Utilization %"=9 "Device Utilization %"=10
"Tiler Utilization %"=0 "Renderer Utilization %"=0 "Device Utilization %"=0
"Tiler Utilization %"=10 "Renderer Utilization %"=9 "Device Utilization %"=10
```

应用侧不 shell out 调 `ioreg`，而是直接用 IOKit 读同一个属性
（`DeepSleep/Core/NgAcceleratorReader.swift`）：`IOServiceMatching("IOAccelerator")`
拿到服务，`IORegistryEntryCreateCFProperty` 读 `PerformanceStatistics`。
解码出来的字典长这样：

```
Alloc system memory = 4035936256   [number]
Allocated PB Size = 68026368   [number]
Device Utilization % = 10   [number]
In use system memory = 471252992   [number]
In use system memory (driver) = 0   [number]
Renderer Utilization % = 9   [number]
SplitSceneCount = 0   [number]
TiledSceneBytes = 557056   [number]
Tiler Utilization % = 10   [number]
lastRecoveryTime = 0   [number]
recoveryCount = 0   [number]
```

端到端跑一遍应用自己的读取代码（`NgAcceleratorReader.read()`），两次采样：

```
gpuDevicePercent   = 19      gpuRendererPercent = 18     gpuTilerPercent = 19
gpuDevicePercent   = 4       gpuRendererPercent = 3      gpuTilerPercent = 4
```

**为什么不用特权助手：** 这一路是普通用户进程就能读的（实测 uid 501 直接读到），
走助手反而要求用户先装上新版助手才能看到这一格。不需要提权的数据不该被提权通道卡住，
所以协议里**没有**新增命令，`HelperCommand` 枚举一个字没动。

### NPU：读不到，而且不是「还没找对方法」

M2 确实带神经引擎（16 核），但 macOS 没有把它的**使用率**暴露给应用。
实测过程：

```
$ ioreg -r -d 1 -w 0 -c IOANEDevice     # 无输出
$ ioreg -r -d 1 -w 0 -c AppleANE        # 无输出
$ ioreg -r -d 1 -w 0 -c AppleANEDevice  # 无输出
```

再用 IOKit 把整棵 IOService 树扫一遍（1312 个服务），找 class 名或 IOName 里
带 ANE / NEURAL / NPU 的节点：

```
=== 全树扫描 class 名含 ANE/NEURAL/NPU ===
IOService 全树 kr=0
   扫过 1312 个服务，命中 0 个
```

也就是说：**注册表里根本没有 ANE 设备节点**，自然也没有使用率计数器。
界面上这一格显示「不可用 · 系统没有暴露 NPU 设备节点」。

`powermetrics` 确实会报 ANE 的**功耗**（`-ANE` 相关采样器），但那要 root，
而且报的是估算功耗不是使用率百分比，拿它当「NPU 使用率」是错的，
所以没有采用（也符合本仓不依赖 root 工具的既有做法）。

代码里保留了 NPU 的读取路径（找 `IOANEDevice` / `AppleANE` / `AppleANEDevice`
三类节点，再在里面找名字带 Utilization / Usage 的数字计数器），
是为了将来 macOS 真把接口放出来时能直接用上。现在它返回的是
`nil` + 原因 `.noANEDevice`，界面上据实说明。

### 界面与节奏

- 系统监控页「系统状态」卡里新增 GPU、NPU 两格，各用 `MetricTile`，
  间距圆角全走 `DS.Space` / `DS.Radius`。
- **GPU 读不到时**那格显示「不可用」，副标题写「不可用 · 这台机器没有 GPU 性能计数器」
  （Intel Mac 没有 `IOAccelerator` 服务时就是这个状态）。
- **NPU 读不到时**那格显示「不可用」，副标题按原因分两种说法：
  系统里没有 ANE 设备节点 / 有节点但没有使用率计数器。
- 只有显示，没有告警：不加阈值、不进自定义告警规则。GPU 的状态词因此不写
  「正常 / 偏高」，只写「已读数 · 渲染 18% · 分块 19%」。
- 采样节奏跟着 `MonitorConfig.sampleIntervalSeconds`（默认 3 秒）走，
  不跟着面板的每秒采样跑，也没有新起一条轮询。

### 回归测试

`scripts/test-npu-gpu-metrics.swift` 覆盖解码层的三类输入：有值（用上面实测到的
真实键名与数值）、无值（字典为空 / 键缺失 / 键名拼错）、畸形输出
（非数字、空串、负数、大于 100、NaN / Inf、带单位、小数、前后空格）。
已登记进 `scripts/run-all-tests.sh`。

## v1.11.1 — 自动更新：承诺与代码不一致，以及「每一步都要看得见」

这一版只动自动更新这条链路：`DeepSleep/Core/UpdateManager.swift`、
新加的 `DeepSleep/Core/UpdateFlow.swift`、`DeepSleep/Views/UpdateView.swift`，
以及回归脚本 `scripts/test-update-flow.swift`。

### 根因：自动检查在下载之前就 return 了

`checkForUpdates(automaticallyInstall:)` 里有这么一句：

```swift
guard automaticallyInstall || !asksBeforeInstalling else { return }
await downloadAndPrepare(release)
```

问题出在两个默认值上：

- `automaticallyInstall` 默认是 `false`；
- 「安装前先询问」这个开关默认是 `true`。

自动检查走的是 `autoCheckIfDue()` → `checkForUpdates()`，参数取默认值 `false`。
于是 `false || !true` = `false`，**每次自动检查都在下载之前 return 了** ——
一个字节都没下过。界面上那行字写着「发现新版本时会自动下载并校验」，
这句话描述的是代码里**不存在**的行为。

手动点「立即检查」是同一个毛病：默认参数同样是 `false`，所以走 `.available`
就停了。用户看到「发现新版本」，包没下，也没法装。

那句 guard 的本意是「不自动触发时别自己装」，但它同时把**下载**也一并挡掉了
—— 挡错了位置。要挡的只是「装」，不是「下」。

### 第二个缺陷：装不上的时候没人知道

更新器脚本用 `mv -f "$TARGET" "$OLD"` 把应用挪走再放新的。如果应用装在
`/Applications` 且归 root 所有，这一步会失败。脚本里有回滚分支，
所以应用本体不会坏 —— 但**失败原因没有回传给应用**：用户只看到应用闪一下
又起来了，不知道是权限问题，还是以为「更新完了但版本号没变」。

### 这次的改法

1. **链路接通**：`检查 → 发现新版本 → 自动下载 → 校验 →（按开关）安装`。
   提前 return 的那句 guard 没有了。装不装由「装之前先问我一句」决定：
   开着就停在「已就绪」等用户点，关着就校验通过直接装并重启。
   `automaticallyInstall` 参数保留，语义改成「这一次调用是不是自动触发的」
   （自动检查 = true，手动点 = false）—— 它只影响日志措辞与重试行为，
   **不决定要不要直接装**：用户在界面上的显式选择优先于调用方的默认值。

2. **判定抽成纯逻辑**：新增 `DeepSleep/Core/UpdateFlow.swift`。
   「下一步该做什么」「要不要提权」「结果文件怎么解析」「脚本长什么样」
   全在这里，不碰网络、不碰磁盘、不碰进程，所以能被 `scripts/test-update-flow.swift`
   在没有网络的情况下直接回归。`UpdateManager` 只负责执行。

3. **结果要回传**：更新器脚本把这一轮的结果写进
   `~/Library/Application Support/DeepSleep/update-result.txt`
   （`status=` / `version=` / `message=` 三行）。应用退出前读不到没关系 ——
   启动时如果发现「上一轮真的动过手」的标记，就去读那个文件，
   然后把「上次更新：成功 / 失败」显示在更新页上。
   **用户只有重启之后才知道这次更新成没成**，所以这个显示是必须的。
   读不出结果时显示「不知道」，不猜 —— 猜错的代价是让用户以为更新成功了。

4. **权限要说清楚**：替换目标目录当前用户不可写时（典型是 /Applications），
   走 `osascript -e 'do shell script "…" with administrator privileges'`
   要一次性管理员授权，界面提前写明「需要一次管理员授权」。
   授权被拒就把原因说清楚，应用继续跑，文件一个没动。

### 为什么提权落在 App 侧而不是特权助手

`DeepSleepHelper` 已经有 `HelperSelfUpdate`（助手替换自己）这个成熟先例，
给助手加一条 `installAppUpdate` 命令当然更优雅。但这一版没走那条路，
两个原因：

- 助手不一定装了 —— 用户可能没启用「完全控制」。osascript 这条路没有任何
  前置条件，装不装助手都能用；
- 助手那条命令要改 `DeepSleepHelper/main.swift`，而这个文件同时有别人在改，
  撞车了不好合并。

代价是每次更新都要输一次密码（助手那条路不用）。这个代价换的是
「不依赖任何前置条件」，划算。

### 教训

**开关的文字必须和代码路径对齐。** 「会自动下载并校验」这句话写下去的时候，
就该有人去代码里确认这句话成立。写界面文案的时候顺手看一眼那条路径，
比事后回头查便宜得多。

**自动化链路里的每一步都要能被用户看见。** 「自动」不等于「无声」。
下载要有进度，校验要有状态，装不上要有原因，装完要有结果 ——
一条链路上只要有一段是黑箱，用户就永远不知道该不该信它。
这次的「上次更新结果」就是补最后那一段：应用是在退出之后才被替换的，
不把结果留下来，用户重启后面对的就是一片沉默。

**别让「自动」的语义写在文档里而不是代码里。** 之前那句 guard 的注释
（「准备好后不等用户确认直接安装」）和它实际挡掉的东西对不上 ——
它挡的是下载。注释和代码不一致的时候，代码通常才是那个真的。

### 没验证的

- **没有在真实的 `/Applications` 上端到端试装过。** 替换流程是在 `/tmp` 下的
  假目录里跑的（`scripts/test-update-flow.swift` 里那一段）：成功路径、
  目标目录不可写时的回滚路径都验证过，但真机上 `/Applications` 的
  权限、`mv` 的实际行为、root 写出的结果文件属主，都没在真实环境里试过。
- **管理员授权对话框没有在真机上点过。** `osascript` 那条路的语法与
  「后台执行避免死等」的写法是照着 `DeepSleep/Privileged/HelperInstaller.swift`
  里现成的做法推的，没有实测过一次真实的授权往返。
- **真实网络下的下载与校验没有跑过。** 校验顺序（摘要 / bundle id / 版本号 /
  codesign）一行没改，但这一版没有连网跑过一次完整的检查→下载→校验。

## v1.11.1 — 网络唤醒扫得到设备却发不了包：读邻居表被本地网络隐私挡住了

### 根因

现象是：扫描能列出设备，但每台设备只有 IP、没有 MAC，魔术包发不出去。
一开始怀疑是「ARP 表里没有这台设备」，但真机排查下来不是 —— 是
**`arp -a` 在 Deep Sleep 这个进程里根本读不到邻居表**。

本机实测（macOS 27.2 / Mac14,7 / 192.168.1.x 网段），同一台机器、同一条命令：

| 场景 | `arp -a` 行数 | `netstat -rn -f inet` 行数 / 动态邻居条目数 |
| --- | --- | --- |
| 终端 shell 里直接跑 | 366 | 381 / 329 |
| `/usr/bin/python3` 跑 | 366 | — |
| `/usr/bin/osascript`（do shell script）跑 | 366 | — |
| 第三方编译出的裸二进制跑 | **0** | **14 / 0** |
| 同上，经 `/bin/bash -c`、`/usr/bin/python3 -c` 中转 | **0** | — |
| 同上，用 `posix_spawn` 直接起（不经 Foundation Process） | **0** | — |
| 同上，子进程 stdout 重定向到文件（不经管道） | **0** | — |
| 同上，在 launchd 上下文里跑（`launchctl submit`） | **0** | — |

读得到读不到，取决于进程所处的**本地网络隐私上下文** ——
也就是「谁是这个进程的归属应用」。Apple 平台程序（bash / python3 /
osascript，经系统服务执行）读得到；归属某个 App 的裸二进制读不到。
注意返回的是 **0 行、退出码 0、不报错** —— 命令「成功」了，只是没内容。

排除掉的原因（都实测过）：

- 不是环境变量差异（`env -i` 也一样空）；
- 不是 Foundation `Process` 的问题（`posix_spawn` 直接调也一样空）；
- 不是管道 / 重定向 / stdio 的问题（写文件也空）；
- 不是子进程启动方式（bash 中转也一样空）；
- 不是本机网络不通：同一个二进制里 `ping 192.168.1.1` **成功**；
- 不是 `arp` 二进制被换掉（shell 里 `type arp` → `/usr/sbin/arp`，同一个文件）。

顺带查清了两条死路，别再往里走：

- **`route -n get <ip>` 拿 `lladdr:`** —— macOS 26 上它**根本不输出 `lladdr:` 那一行**，
  在终端 shell 里跑也不输出。所以任何基于它的解析都是死路。仓库里原来有一版
  基于它的实现（`parseRouteLLAddr` / `fillMissingMACs`），这次删掉了：
  它只会让界面多等一轮（最多 64 次进程启动、10 秒预算）还拿不到结果。
  （内核其实知道这些设备的链路层地址 —— 同一个二进制里 `route -n get` 的
  `flags:` 带着 `WASCLONED`；路由套接字返回的 `sockaddr_dl` 里 MAC 是
  `02:00:00:00:00:00` 占位符。缺的不是数据，是「让这个进程看见」。）
- **路由套接字（PF_ROUTE / RTM_GET）** —— 能通，但拿回来的 MAC 是占位符。

### 修法

**主路**：App 进程自己读 `arp -a` + `arp -l -a`（原样保留）。

**兜底**：主路拿到的表**缺少在线设备的 MAC** 时，请 root 的特权助手再取一次。
助手是 root 的 LaunchDaemon，不在 App 的本地网络隐私上下文里，能读到。

- 协议新增一条命令 `readNeighborTable`（`Shared/HelperProtocol.swift`），
  **纯只读**：只跑 `/usr/sbin/arp -a`、`/usr/sbin/arp -l -a`、
  `/usr/sbin/netstat -rn -f inet` 这三条读命令，不写文件、不改系统状态。
- 助手**只取原文、不解析**。解析全部在应用侧
  （`DeepSleep/Core/WakeOnLANService.swift` 的 `parseClassicARP` /
  `parseNeighborTable` / `parseNetstatNeighbors`），三个函数都是纯函数，
  能被普通权限的单测直接覆盖 —— 不需要 root，也不需要网络。
- 助手回传三段原文（payload `arp` / `neighbor` / `routes`）。协议帧上限是
  4MB（`Shared/UnixSocket.swift`），本机实测三段加起来约 80KB，
  **不需要分块**；助手侧留了 256KB / 段的上限，防止某个来源异常把帧撑爆。
- 旧版助手不认识这条命令，会回 `unknown command`。应用侧按
  `ThermalMonitor` 对温度命令的同款写法降级：记一笔、以后不再白跑一趟，
  本地读到多少算多少，界面上说清楚。
- 合并规则：**本地已有的 MAC 不被助手覆盖**（本地表是这一轮刚读的，更贴近当下），
  只补空缺；助手表里多出来的 IP 也一并收进来。
- 界面需要的两条信息由 `WoScanSummary` 暴露（新增字段都有默认值，
  现有调用点零改动即可继续编译）：
  `helperFallbackAttempted`（**有没有试过**助手）与
  `helperFallbackRecoveredCount`（助手**补到了几条**）。
  这样界面能区分「还没试过助手」和「试过了、助手也没帮上忙」。
  `NetworkScanner` 上也有对应的 `lastHelperFallbackAttempted` /
  `lastHelperFallbackRecoveredCount`。

解析上要挡住的坑（都是 macOS 26 的真实格式）：

- 经典 `arp -a`：`? (192.168.1.1) at ec:e7:c2:9f:49:a1 on en0 ifscope [ethernet]`；
  带主机名的 `router.lan (192.168.1.2) at a4:83:e7:11:22:33 on en0 ifscope [ethernet]`；
  解析失败的 `? (192.168.1.9) at (incomplete) on en0 ifscope [ethernet]` —— 必须跳过。
- 新版邻居表 `arp -l -a`：表头 `Neighbor  Linklayer Address  Expire(O) ...`
  加一行 `192.168.1.1  3c:22:fb:aa:bb:cc  1180  1180  en0  1`。
- `netstat -rn -f inet`：第 2 列是 MAC 的邻居行
  `192.168.1.1        ec:e7:c2:9f:49:a1  UHLWIir               en0   1180`；
  第 2 列是 `link#21` 的行（`192.168.1.2        link#21            UHLWIg   bridge100   !`）
  必须跳过；第 1 列带斜杠的 `192.168.1.1/32` 和网段行 `192.168.1` 都不是 IP，
  不能被当成设备地址写进表里。
- MAC 大小写混写要归一化成一致格式（用 `WakeOnLAN.normalizedMAC`）。

### 回归

新增 `scripts/test-wol-neighbor-table.swift`（纯解析，不需要 root、不需要网络），
覆盖上面列的全部真实样本格式，重点是 `(incomplete)` 必须跳过、`link#21`
不是 MAC、`192.168.1.1/32` 不是 IP、大小写混写归一化、空输入 / 只有表头 /
畸形行都不崩，外加助手兜底的三种结果（没缺 MAC 时不打扰助手、缺了但助手
帮不上忙、缺了且助手补上了）与两表合并规则。

另外把三个解析函数拿本机**真实**的 `arp -a`（366 行）、`arp -l -a`（367 行）、
`netstat -rn -f inet`（381 行）跑过一遍：解析出 11 / 11 / 9 条，
合并后 11 个唯一 IP，`192.168.1.1` 的 MAC 是 `EC:E7:C2:9F:49:A1`，
含斜杠的 IP 一条都没有。

### 没验证的

- **助手那条路没有端到端验证过。** 本机没装特权助手（也不该为了这次改动
  装一个），所以「root 助手读到的邻居表能不能真的补上 MAC」只在**代码层面**
  是清楚的（命令是纯只读的、回传的是原文、解析与主路同一套函数），
  没有在真机上跑过一次完整的「App 读不到 → 助手读到 → MAC 补齐」。
  单测里能覆盖的只有「助手不可用时优雅降级」这一半。
- **「root 助手不在本地网络隐私上下文里」这个前提没有实测。** 那是根据
  「Apple 平台程序读得到、裸二进制读不到」这条证据推出来的：助手是
  launchd 拉起的 root 守护进程，归属不是某个 App，按这条推理应该读得到。
  但这条推理本身没在本机的助手进程里验证过。
- **`arp -l -a` 在没有该子命令的系统上的行为没测**（本机有）。
- 界面上怎么显示「哪一路拿到了 MAC」由界面那侧改，这次只在
  `WakeOnLANService.swift` 里把信息暴露出来，界面本身没动。

## v1.11.2 — 安装助手报「Bootstrap failed: 5: Input/output error」的根因

现象：点「安装助手」、管理员授权通过之后立刻失败，错误是
`0:520: execution error: Bootstrap failed: 5: Input/output error （5）`。
前面的步骤全过了 —— 二进制复制、`chown root:wheel`、plist 写入、
`plutil -lint` 都正常，只有 `launchctl bootstrap system` 这一步挂掉。

根因不在脚本，在 launchd 的 disabled overlay：

```
$ launchctl print-disabled system | grep deepsleep
		"com.skyc8266.deepsleep.helper" => disabled
```

被标记为 disabled 的 label，直接 `bootstrap` 必然返回 5（EIO）。那个 5 会让人
往「文件读不到 / 权限不对 / 签名无效」三个错方向排查，实际跟这三样都无关。
必须先 `launchctl enable system/<label>` 把标记清掉。实测 `enable` 之后
同一条 `bootstrap` 立刻成功，进程直接起来。

顺带查出第二个问题：从 Keka 解压的 Release zip 拖进 /Applications 的 app
带着 `com.apple.quarantine: 01c2;00000000;Keka;`，`cp -f` 到
`/Library/PrivilegedHelperTools` 之后属性跟着走 —— 等于把一个受隔离的文件
交给 launchd。这不影响这次的失败，但没必要留着。

修了三处：

- `install-helper.sh`：bootstrap 前无条件 `launchctl enable`；`cp -f` 与写
  plist 之后各加一次 `xattr -c`；bootstrap 失败时额外打印该 label 的 disabled
  状态，免得下次又在「5」这个数字上猜。
- `uninstall-helper.sh`：bootout 之后同样 `enable`。卸载不能在 overlay 里留标记，
  留了下次装不上，而且症状跟这次完全一样 —— 这条是「可重复安装」的前置条件。
- 已经装到 `/Applications/Deep Sleep.app` 的一份、以及 `build-*` 下的几份副本
  都同步了新脚本，清了 app 的 quarantine，重做了 ad-hoc 签名。

### 回归

- `launchctl print system/com.skyc8266.deepsleep.helper` → `state = running`，pid 起来了
- socket `/var/run/com.skyc8266.deepsleep.sock` 就绪
- 启动 app 后助手日志收到 `releaseFanControl`、`listScheduledEvents`，
  app ↔ 助手的 socket 通路端到端通
- 两个脚本 `sh -n` 过

## v1.11.2 — 界面文案：少讲实现，多讲用户会看到什么

一轮通读之后整理的取向，后面改文案照这个来。不是风格偏好，是几种具体毛病：

- **subtitle 别交代机制。**「打开后会持续向系统申请对应的电源 assertion」
  改成「打开后 Mac 不会因为空闲睡过去」。用户要知道的是结果，不是 pmset 干了什么。
- **术语不进 UI。** assertion / 断言 / 保持状态这类词，界面上统一说成
  「阻止睡眠的请求」「拦着睡眠的进程」。同一页里标题和空状态必须用同一套词，
  一边「断言」一边「请求」是最容易露馅的地方。
- **一句话一件事。** 用分号串三四个分句的句子全部拆开。典型：
  「空白名单表示任何 uid 都可改（默认开放）。填入 uid 后只有白名单内的用户能改
  Hosts 与本白名单。uid 与用户名两组是独立的：……」—— 这一句讲了两件规则、
  三个字段语义，读的人记不住。
- **不可用的原因不往下抛。**「不可用：读不到 vm_statistics64」改成「读取不可用」。
  符号名对用户没有信息量。
- **斜杠不加空格。**「1 开启 / 0 关闭」改成「1 开启，0 关闭」；
  「PNG / JPEG / TIFF」改成顿号。中文里 `/` 读出来是没有停顿的，顿号或逗号才是停顿。
- **长破折号用逗号替。**「不会出现在下面的列表里 …… 但它们会直接改系统电源设置
  —— 和 Deep Sleep 互相覆盖」这种连挂，读起来像断气。
- **实现类命令不进用户文案。** 关闭页里原本把重启用的整条 shell 命令写在说明里，
  改成「到点会直接重启 Mac，届时请先保存工作」。用户不需要看到那条命令。

改了 39 处，覆盖 17 个视图文件。`scripts/run-all-tests.sh` 全绿（1512 项断言，
0 脚本失败），Debug 与 Release 均编译通过。Release 二进制里核对过新串存在、
旧串已消失（中文字面量用字节匹配核对，`grep -a` 在 UTF-8 上不可靠）。

### 没动的

- 免责声明全文、卸载页的三步清单、认证授权对话框 —— 这些是要用户逐字读完再点
  「同意 / 继续」的，措辞按原样保留，没有跟着这一轮一起改。
- 工具箱里偏开发者向的页面（lsof、shell 配置、hosts）保留了命令示例，
  那些页面本身就是给要看命令的人用的。

## v1.11.2 — 钥匙串每次更新都要重新授权：ad-hoc 签名没有稳定的身份

### 现象

用户反馈：**AI 保活每次更新之后，都要重新输入一次钥匙串密码，才能读到 API Key 发请求。**
弹框文案是「Deep Sleep 想要访问钥匙串中的密钥」，输入一次密码之后就不再问 ——
直到下一次更新。
### 根因：ad-hoc 签名没有稳定的身份

钥匙串判断「来读的是不是同一个应用」，靠的是那个应用的**代码签名身份**。

Deep Sleep 没有 Developer ID 证书，用的是 ad-hoc 签名（`project.yml` 里
`CODE_SIGN_IDENTITY: "-"`）。ad-hoc 签名的 designated requirement 默认是：

```
designated => cdhash H"ac3f9cee6c6739fce0036b603fb0504912153f16"
```

**cdhash 是可执行文件的哈希。** 也就是说「这个 App 是哪个 App」这件事，
每次重新构建答案都不一样。于是：

1. 用户在 v1.11.1 下授权过一次，钥匙串记住了「当时那个签名的 app」；
2. v1.11.2 重新构建 → cdhash 变了 → 身份变了；
3. 钥匙串一比对，对不上 → 拒绝 → 弹框要密码；
4. 用户输密码 → 系统把新签名加进信任列表 → 这一版能用了；
5. 下次更新，cdhash 又变 → 回到第 3 步。

**不是钥匙串 API 用错了，是「同一个应用」这件事的判定依据不成立。**

### 实测（本机，macOS 26）

写了几轮探针复现整条链路。**先说结论：能复现，但绕不过去。**

| 实验 | 结果 |
| --- | --- |
| 默认 ad-hoc 签名，两个内容不同的二进制 | requirement 不同（都是 cdhash） |
| 条目 ACL 显式绑定创建者，**另一个签名的 app** 读 | **进程挂起，等钥匙串弹框要密码**（复现用户现象） |
| 同一个 app 原地替换成新二进制后读 | **同样挂起**（这就是「每次更新都要授权」） |
| 只取 item ref（`kSecReturnRef`，不取数据） | **成功，不触发授权** |
| 用 `SecKeychainItemSetAccess` 改写 ACL | **触发授权，需要密码** |
| DP keychain（`kSecUseDataProtectionKeychain`） | **-34018 缺 entitlement** |
| ad-hoc + `keychain-access-groups` entitlement | **launchd 拒绝启动（code 163）** |
| **两个 app 的 designated requirement 完全相同（都是 identifier），互相读对方写的条目** | **照样挂起要密码** |

最后一行是关键的否证实验。

**探针本身也有讲究**：早期用命令行二进制放在 .app 里跑，条目 ACL 是空的，
怎么读都不弹框 —— 复现不出用户现象。改成真正走 `NSApplication` 生命周期
（GUI App 形态）之后，钥匙串才认得出「创建者身份」，弹框立刻出现。
**复现钥匙串这类问题时，探针必须跟被测对象身份一致**，否则会得出
「根本不会弹框」的错误结论。

### 走不通的那条路：固定 designated requirement

第一反应是「requirement 跟着 cdhash 变，那就把 requirement 固定成 bundle id」。
实现上完全可行：

```sh
codesign --force --sign - --preserve-metadata=entitlements \
    --requirements "=designated => identifier \"$APP_IDENTIFIER\"" "$APP"
```

签名里确实写进了 `designated => identifier "com.skyc8266.deepsleep"`，
`codesign -d -r-` 读出来也是它，重新签名多少次都不变。

**但它不解决问题。** 上面表格最后一行：造两个二进制完全不同、
requirement 完全相同的 app，A 写条目、B 读 —— **B 照样被拦下挂起**。

原因：**钥匙串匹配 trusted application 时看的不是 designated requirement
的声明，而是「代码签名身份」本身**。对 ad-hoc 签名来说这个身份就是 cdhash，
`--requirements` 只是改了一句「声明」，改不了「身份」。

所以这一版把 `build-release.sh` 里的 requirement 固定保留下来（它无害，
而且将来换成正式签名时正好用得上），但**不能宣称它解决了问题**。

### 真正剩下的路：只有三条，各有代价

1. **正式签名（Developer ID 证书）** —— 唯一既能免密码、又能保持钥匙串
   访问控制原样的办法。证书要自己申请（Apple 自助，个人账号每年 99 美元）。
   有了证书之后：requirement 天然稳定 → 更新后钥匙串认得出是同一个应用 →
   不用再输密码；还能顺带用上 DP keychain（条目本来就不弹交互框）。
2. **把 API Key 存成不绑定应用身份的形式** —— 比如钥匙串里用「不限制访问」
   的条目，或者自己加密后存文件。立刻免密码，但同一台机器上的其它程序
   也能读到这把 key。**这是拿安全性换便利，要用户自己拍板。**
3. **维持现状** —— 每次更新后输一次密码，但不反复弹。

**没做决定之前不动手。** 用户明确表示没有开发者证书，所以默认走第 3 条。

### 实际做的：别再反复弹框

第 3 条能做的部分做足了 —— 既然「每次更新后要输一次」避免不了，
那就让它**只在明处输一次**，而不是每次定时任务都骚扰：

1. **记住授权失败，不再重复弹。** 新增 `KeepAliveKeychainAccess`：
   一旦某个 account 确认被钥匙串拒绝，就把它记下来；后续调度**读之前**
   就短路掉，一个字都不问钥匙串。
   这条是关键 —— 保活任务是定时触发的，不短路的话用户每隔一段时间
   就要输一次密码，比「每次更新输一次」还糟。
2. **说清楚要做什么。** 保活列表页顶部出现提示条，写明「有 N 条任务的
   API Key 需要重新输入一次」，任务行上标「需重新授权」；编辑器里把
   「留空表示不修改原 Key」换成「必须重新输入一次」。
   失败日志也不再是笼统的「读取 API Key 失败」，而是写明钥匙串拒绝了访问、
   该去哪里重新输入。
3. **错误分类。** `KeepAliveKeychainError` 按 OSStatus 区分「钥匙串拒绝授权」
   （errSecAuthFailed）/「需要交互」（errSecInteractionNotAllowed）/「数据损坏」，
   不再一律报「读取失败」。

### 回归

- `scripts/test-keepalive-keychain-access.swift`（19 项断言）：标记 / 清除 /
  查询、空 account 被忽略（不然一个空串会把所有任务都算成需要重新授权）、
  读之前的短路语义、并发读写。
- `scripts/test-code-sign-identity.swift`（9 项断言）：差分验证 requirement
  的性质（不加 `--requirements` 时两个不同二进制得到不同 requirement，
  加上之后得到同一个；同一个 app 重新签名后 requirement 不变；
  固定后 `codesign --verify --deep --strict` 仍然通过）。
  **注意这条测试锁的是「requirement 的声明」这一层，不是「钥匙串会不会认」**
  —— 后者实测不成立，别把它当成钥匙串行为的保证。
- `scripts/test-keychain-auth-behavior.swift`（6 项断言）：**把上面那个否证
  实验固化成测试** —— 造两个二进制不同、requirement 完全相同的 app，
  A 写条目、B 读，断言 B **挂起**（挂起 = 钥匙串在等弹框要密码），
  同时断言「同一个 app 读自己写的条目能读到」作为对照。
  这条测试的作用是：哪天有人又想「固定 requirement 就能解决」，
  跑一下就知道不成立，不用再从头做一轮实验。
  它会在钥匙串里建一条**临时条目**（service 带随机后缀），跑完删掉。

### 没验证的

- **没在真机上跑过完整的「更新 → 读 → 弹框 → 输入密码 → 再更新」循环。**
  本机复现了「不同签名的 app 读被 ACL 拦下并挂起等密码」以及
  「requirement 相同也一样挂起」，但没有在真机上确认修复后的实际体验。
- 第 1、2 条路没做，等用户决定。
- 如果以后拿到了 Developer ID 证书，改成正式签名即可 —— 正式签名的
  requirement 天然稳定，还能顺带用上 DP keychain（条目不弹交互框）。
  打包脚本里那一步届时可以简化，但**不要删**，除非确认正式签名的
  requirement 同样稳定。

---

## v1.11.3 — 界面瘦身：把「机制说明」整类拿掉

### 起因

用户对界面提的三条：

1. 概览页要做到「一览全局」，同时美观、简洁大气。
2. 「把机制说明都删掉，没有必要。那些不仅 AI 味很浓，而且用户也不会太仔细去看。」
3. 「交互逻辑该优化的也优化一下。」

第 2 条是关键：**这类说明一旦删掉，就没人再盯着了**。下次谁觉得
「这里不写清楚用户会不懂」，就又加回来，而且加回来的还是同样的语气。
所以这一版的重点不只是删，还要**把「不许回来」写成断言**。

### 判据：什么算「用户需要」，什么算「机制」

删之前先定一条线，否则会凭感觉删：

- **删**：原理、内部实现、边界说明、「这个工具不会做什么」、
  用户读完也不知道该干什么的对比说明。
- **留**：空态提示、错误警告、影响判断的事实、**需要用户完成某个动作**的引导。

最后一条最容易误判。比如：
- Hosts 页「原文备份在 `/etc/hosts.deepsleep.bak`」—— 这是事实，用户会去看，
  留。
- Hosts 页「改了 Hosts 后浏览器没变化，运行 `sudo dscacheutil -flushcache`
  刷新 DNS 缓存」—— 这是**用户要动手才能解决**的事，留。
- 完全控制页「安全设计：UNIX socket 权限 / getpeereid / pmset 白名单 /
  不执行外部 shell」—— 纯内部实现，删。

按这条线清下来的量：13 个页面、21 张说明卡、56 条 BulletLine。

**保留的三处 BulletLine 全部并进了所属的主卡**，不再单独占一张卡：

| 页面 | 保留的内容 | 原来在哪 |
| --- | --- | --- |
| HostsView | 备份位置、刷新 DNS 缓存 | 独立的「注意事项」卡 |
| ShellConfigView | 改完怎么生效 | 独立的「生效方式」卡 |
| PowerSettingsView | 睡眠设为 0 的后果、临时保持清醒去哪 | 独立的「提示」卡 |

并卡的理由：独立成卡会让人以为它是「可选阅读区」，点击率更低；放回
它所属的那张卡（比如备份信息放在 Hosts 编辑器下面），用户改这块设置时
正好会看到。

### 概览页重做

目标是「一屏装得下」。改了三处：

- **主操作并进顶部状态卡右栏。** 原来「立即睡眠 / 释放全部」自己占一整块，
  用户要滚过一屏才能看到这一页最该点的东西。
- **倒计时从「一行三个控件」改成一个菜单。** 点开选时长直接开始；
  倒计时进行中才出现「取消倒计时」。原来那个时长 Picker + 开始按钮 + 取消
  按钮占掉一整行，而它只是偶尔用一次。
- **环境状态与最近事件并排。** 原来这两块各占一整行，纵向要滚三屏才到头。

另外「释放全部」改成**只在真的有保持项时出现** —— 平时占着位置但按了没用。

### 交互优化

**删除类操作全部加二次确认。** 新增 `TlDeleteRequest` + `deleteConfirmation(...)`
（`DeepSleep/Views/Components.swift`），接到六处：

| 位置 | 删掉的是什么 | 提示里说清的后果 |
| --- | --- | --- |
| AI 保活 | 保活任务 | 钥匙串里的 API Key 也会一并删除 |
| 自动化 | 规则 | 规则生效时删除会立刻释放保持状态 |
| 自动化 | 定时命令 | 系统里对应的定时任务也会取消 |
| 自动化 | 重启监听目标 | 它退出后不会再按命令重启 |
| 告警规则 | 告警规则 | 之后这条条件不再触发告警 |
| Quarantine | 清除全部 | 会扫描整个目录，没法撤销 |
| 快速退出 | 清空名单 | 之后「立即退出全部」不再结束它们 |
| 运行日志 | 清空日志 | N 条日志会被删掉 |

保活那条尤其要紧：删除会**连带删掉钥匙串里的 API Key**（`KeepAliveEngine.remove`
里 `try? KeepAliveKeychain.delete(account:)`），删了用户得重新填一次。
这在界面上看不出来，所以必须问。

**没有给「释放全部保持项」加确认弹窗** —— 它是可逆的（再点开关就恢复），
而弹窗会把一个常用操作变得啰嗦。改成在按钮的 help 里写清
「会连自动化规则维持的那些一起放掉」。

**删除/编辑按钮的点击热区从图标大小（~16pt）加大到 24×24**，
加了 `.contentShape(Rectangle())` —— 否则小图标很难点中。

### 删完之后：找了一轮误删

删完自己看一遍不够 —— 派了个独立审查去逐条比对 `git diff` 的删除内容，
按同一条判据判断「这条是机制说明还是用户需要的信息」。结果找出 **6 条误删**：

| 位置 | 被误删的 | 为什么用户需要 |
| --- | --- | --- |
| ServerModeView | 「手动关闭或退出时 disablesleep 自动恢复为 0」 | 用户开服务器模式跑长任务，关掉应用后 Mac 又睡过去，会以为「永不睡眠」是系统级设置会留着 |
| KeepAliveView | 「请求固定 max_tokens=1，消耗极低，但仍会记入用量统计」 | 订阅制用户对额度敏感，怕保活请求算进用量 |
| WakeOnLANView | 「macOS 上发广播包可能被防火墙拦掉，包根本没出网卡，但界面仍显示已发送」 | 显示「已发送」但机器不醒，用户反复重发且不知包没出网卡 |
| ThermalView | 「校准参考组的读数长期恒定，不参与最高温与 90°C 兜底判定」 | 用户看到「校准参考」恒定 65°C 而顶部最高温 45°C，会以为应用算错 |
| AlertRulesView | 「这些规则与系统监控页的固定阈值相互独立，两者都生效」 | 两边配了同一阈值会收到两次通知，或以为关掉监控页阈值就不再告警 |
| ExternalActivityView | 「这些程序自己不拦睡眠，所以不会出现在下面的列表里」 | 同一页两张表，用户以为列表出错 |

全部按大白话补回，并写进护栏测试（`mustKeep` 那组断言）——
**留下的东西要锁住，不然下一轮清理还会再删一次。**

审查还发现一处**口径冲突**：AutomationView 原来写「由规则维持，关掉规则才会释放」，
但总览页的「释放全部」会把规则维持的一起放掉（`SleepController.releaseAllAssertions()`
里清 `ruleAssertions`）。两句互相打架。查代码确认后，改成
「规则条件成立时自动维持保持状态。总览页的「释放全部」会连这些一起放掉。」

**教训**：判据写在纸上不够，**要有一双没参与删除的眼睛再看一遍**。
自己删的东西自己很难看出问题 —— 删的时候已经在「这条没用」的语境里了。

### 踩到的坑

**判据不能用「文案长度」。** 一开始想用「超过 60 个字符的字面量就算说明」
来卡，结果误报一堆：正常的错误提示、状态文案（比如「改了 Hosts 后浏览器 /
`ping` 没变化，运行 `sudo dscacheutil -flushcache` 刷新 DNS 缓存。」）
全被算进去。误报多了这个测试就没人看了。
改成两条更准的判据：① **被删掉的机制说明原文不许再出现**（列了 16 条
具体句子当锚点）；② **用户可见文案里不许出现实现术语**
（assertion / pmset / IOPMAssertion / plist）。
「钥匙串」「root」「cron」「launchd」不在禁词表里 —— 前两个是用户本来就要
打交道的东西，后两个只在确实需要说明的地方出现。

**扫描用户可见文案必须只扫字符串字面量。** 按整行查会误伤
`controller.activeAssertions` 这种代码 —— 它是接口名，不是用户能看到的字。
而且插值 `\( ... )` 里的代码也要跳过，否则
`Text("生效 \(controller.activeAssertions.count) 项")` 会把
`controller.activeAssertions.count` 当成文案收进来。

### 新增护栏

`scripts/test-ui-cleanup.swift`（405 项断言）：

- 说明卡不许回来：`title: "说明"` / `"机制说明"` / `"安全设计"` / `"权限边界"`，
  逐个文件查。
- 带 BulletLine 的文件只能是 Hosts / ShellConfig / PowerSettings 三个，
  且每个不超过 3 条；这三个页面不许再有独立的「注意事项」「生效方式」「提示」卡。
- 六个删除位置每个都要有 `TlDeleteRequest` + `.deleteConfirmation(`。
- 通用组件本身要有 `role: .destructive`（用户看得出不可逆）和 `role: .cancel`。
- 被删掉的 16 条机制说明原文不许再出现。
- 用户可见文案里不许有实现术语。

挂进 `scripts/run-all-tests.sh`。

### 没改的

- **业务逻辑、状态字段、协议层、`Core/`、`Shared/`、`Privileged/` 一行没动。**
  这一版只改显示与调度。
- **完全控制页的「权限与确认」只留两步。** 第 3 步「可随时完全回退」删掉了
  —— 卸载弹窗里有一模一样的文案（`ControlView` 里那个 `.alert("停用完全控制？")`
  的正文就写着「系统回到安装前状态」）。第 1、2 步（授权时会发生什么）
  是用户决定要不要授权的唯一依据，必须留。

---

## v1.11.3 — 回归里有个测试会弹钥匙串授权框，把用户烦着了

### 发生了什么

v1.11.3 这轮做界面改动，跑全量回归时带上了
`scripts/test-keychain-auth-behavior.swift`。那个测试**每跑一次就弹一次
钥匙串授权框**，要用户输密码才能继续。

这轮为了确认改动没破坏东西，回归跑了好几轮，还单独重跑了那个测试三次 ——
等于让用户连着输了六次长密码。用户直接说了：**「我密码很长，所以每次出这个
弹窗，我都要输很长很长的密码。所以，你后面这些密钥的访问我都拒绝了。」**

用户开始拒绝授权之后，测试的行为就变了：读条目不再挂起等框，直接返回
`-128`（`errSecUserCanceled`）。判据是「有没有在短时间内返回」，
所以测试报失败 —— 但那个失败其实是**用户拒绝之后的正常结果**，不是代码坏了。

### 根因

这个测试**本质上必须弹框** —— 它要观察的现象就是「挂起等授权」。
所以不能简单地「让它别弹框」，只能「不让它随便弹」。

它混进常规回归是设计上的疏忽：写它的时候（v1.11.2）只是想「把否证实验
固化成测试」，没想到它有交互代价。

### 改了什么

1. **从 `scripts/run-all-tests.sh` 里移出去**，并注释说明为什么。
2. **脚本自己判环境变量**：`DS_KEYCHAIN_AUTH_TEST=1` 才真跑，
   否则打印「已跳过」直接退出（退出码 0，不算失败）。
3. **文件头部写清楚**：什么时候才该跑、跑之前要跟用户打招呼、
   跑完怎么确认没留下临时条目。
4. **收尾改成「删完回读确认」**。原来只调一次 `SecItemDelete` 就算数，
   但删除同样要授权 —— 用户点了拒绝，它返回 -128，条目就留在钥匙串里了。
   现在删完再读一次，读得到就是没删干净，会把 service 名字打出来让人手动清。

### 残留清掉了

跑了 7 轮，钥匙串里留下 7 条 `com.skyc8266.deepsleep.kcauth.exp.*` 临时条目。
已全部用 `security delete-generic-password -s <service> -a acct1` 删除，
`security dump-keychain | grep -c kcauth` 现在是 0。
Deep Sleep 自己的三条（`com.skyc8266.deepsleep.email` / `.ka` / `.keepalive`）
没被误删。

### 教训

**测试有交互代价时，它就不该待在默认回归里。**

跟「不要拿用户真实账号跑测试」是同一条线：那次是别拿真实账号提交成绩，
这次是别拿用户的钥匙串弹框。**默认跑的东西，必须是对用户零打扰的。**

判据很简单 —— 跑回归之前先问一句：**这一步会不会在用户屏幕上弹东西？**
会的话，就不该在默认路径上。

顺带记一条实测：**用户拒绝授权之后，钥匙串不再弹框，直接返回
`errSecUserCanceled`（-128）**。所以「挂起等密码」和「用户点了拒绝」
是两种不同的现象，测试要分得清 —— 把两者混为一谈会把「用户拒绝」误报成
「代码坏了」。

---

## v1.11.4 — 「整个未响应」根因：全局 dispatch 队列被自己的等待逻辑占满

用户报：扫了一次 WOL 之后，整个程序未响应。

### 复现与证据

用**真实源码**写探针跑 `NetworkScanner.performScan`（不是抄一份逻辑），
180 秒没跑完。`sample` 抓下来：

```
Dispatch Thread Soft Limit: 64 reached in 2033 of 2033 samples
-- too many dispatch threads blocked in synchronous operations

64 个 Thread_xxx  DispatchQueue_16: com.apple.root.user-initiated-qos (concurrent)
  + specialized static NetworkScanner.runBlocking(_:_:_:) + 2276
    + _dispatch_group_wait_slow
      + _dlock_wait
        + __ulock_wait
```

64 条线程**全部**卡在 `runBlocking` 里的 `group.wait()`，一个都没跑起来。
utility 队列上的线程数是 **0** —— 读管道的任务一个都没被调度。

### 根因

旧实现把「等命令结束」放在 `DispatchQueue.global()` 的线程上，
**同时**把读管道的任务派到**同一个**全局队列：

```swift
DispatchQueue.global(qos: .userInitiated).async {
    group.wait()          // ← 阻塞占住这条全局队列线程
}
DispatchQueue.global(qos: .utility).async {
    outPipe.fileHandleForReading.readDataToEndOfFile()   // ← 排在同一个队列
    group.leave()
}
```

扫 /24 是 64 路 ping 并发，正好等于 libdispatch 根队列的 **64 个线程软上限**：

- 64 条线程全卡在 `group.wait()` 上等读管道；
- 读管道的任务排在同一个队列里，**拿不到线程**；
- 双方互等 → **死锁**。

后果不限于这一页：全局队列是整个 App 共用的，
`HelperClient.send`（助手通信）、温度监控、系统监控、界面刷新全靠它。
全局队列一停摆，**整个程序看起来就没响应了** —— 正是用户报的现象。

同样的写法在 `LsofService.executeBlocking` 与
`DeviceDiagnostics.runShellBlocking` 里各有一份。设备诊断用 `async let`
并发跑十几条命令，同样会撞上，所以三处一起改。

### 修法

新增 `DeepSleep/Core/ExternalCommand.swift`：跑外部命令的统一封装，
**全程不占 dispatch 线程**。

- 等进程退出走 `terminationHandler`（回调），不用 `waitUntilExit()`；
- 输出走临时文件，不用管道 —— 免掉「读端 / 写端」这层麻烦，
  也免掉子进程写满管道缓冲区卡在 write 上的死锁；
- 超时用**专用串行队列**定时，不碰全局队列 —— 全局队列被占满时
  派到它上面的定时器会跟着停摆，正好是最需要它的时候；
- 状态机保证 continuation **只恢复一次**（`terminationHandler` 与超时
  定时器谁先到都行）。

三处调用点全部切过去，旧的 `runBlocking` / `executeBlocking` /
`runShellBlocking` 与随之无用的 `DataBox` 一并删掉。

### 实测

同一份探针（真实源码），修复前后：

| | 修复前 | 修复后 |
| --- | --- | --- |
| 结果 | 180 秒超时未完成 | **36.2 秒跑完** |
| 峰值线程数 | 64（全部卡死） | **11**（基线 1） |
| 扫到设备 | 无结果 | **8 台** |

### 回归测试

`scripts/test-external-command.swift`：基本功能 + 超时 + **并发不死锁**。

并发那条的判据是「扫描期间全局队列还能调度任务」—— 用一个每 100 毫秒
记一次的心跳任务来量。**不能直接数心跳次数**：扫描只花 0.06 秒时，
心跳当然跳不满 3 次，那是测试自己写错了。正确判据是相对基准 ——
同样时长里扫描期的心跳次数不能塌掉。

### 变异测试（这条最重要）

「测试绿了不代表它在测东西」。把实现换回旧写法再跑：

| 实现 | 结果 |
| --- | --- |
| 新实现 | 16 项断言全通过，0.06 秒跑完 |
| 旧实现 | **直接挂死，20 秒超时跑不完** |

旧实现的失败形态就是真实故障形态（卡死，不是报错）——
所以变异测试的判据是「超时 = 变异被抓住」。
这一条当时固化进了 `scripts/run-all-tests.sh`，2026-11-26 随变异测试一起移出。

### 顺带：ping 并发 64 → 16

本机 Little Snitch 在跑，它按**目标地址**判定是否放行，换一个 IP 就可能
触发一次拦截。扫 /24 最多 254 个不同目标，64 路并发会一次性弹出几十个
授权对话框，用户来不及点，被拦的 ping 就一直挂着 —— 界面上同样表现为
「扫描卡住」。16 路并发时弹窗节奏跟得上。

### 走过的弯路：原生 ICMP socket

试过用一个 `socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)` 发完整个网段
（不 fork 进程，快得多）。**结论：不能用。**

Little Snitch 会拦截未签名二进制的出站 ICMP 包，`sendto` 一直阻塞到
用户点授权为止，扫一整轮根本跑不完。`/sbin/ping` 是 Apple 签名的系统
二进制，不受这个影响。

教训：探针本身也会被防火墙类软件拦。**「探针卡住」有两种可能 ——
代码有 bug，或者环境在拦。** 分不清的时候，先换一个不依赖被拦路径的
实现去对照，而不是继续在同一个路径上猜。

（对照证据：`/sbin/ping` 连发 20 个不同地址用了 24 秒，而同一个地址
重复 ping 只要 0.01 秒 —— 差别全在「换目标地址触发 Snitch 判定」。）

---

## v1.11.4 — 界面改造

### 液态玻璃：统一档位，不让页面直接调玻璃 API

新增 `DeepSleep/Views/GlassDesign.swift`，定义了 `GlassLevel` 四档：

- `.hero` —— 大面积容器（总览页主卡）
- `.card` —— 常规卡片
- `.panel` —— 面板 / 浮层
- `.button` —— 按钮

页面只引用档位，**不直接调 `glassEffect`**。理由：玻璃 API 的参数
（`in:` 形状、tint、interactive）如果散落在各个页面里，改一次视觉就得
翻遍全仓库。收口到一处之后，档位含义变了只改一个文件。

`DesignSystem.glassCard()` / `glassSurface()` 是老代码进玻璃层的唯一入口，
改这两个函数，全 App 卡片一起变。

### 玻璃 API 的真实位置

`glassEffect` **不在 SwiftUI 主接口里，在 SwiftUICore**。
`Glass.regular` / `Glass.clear` / `Glass.identity` / `Glass.tint(_:)` /
`Glass.interactive(_:)` / `glassEffect(_:in:)` / `GlassEffectContainer` 都是。

写之前用 SDK 的 swiftinterface 查过签名，没凭记忆写。

### 页面路由：菜单栏在视图之外，怎么切页

菜单栏是 AppKit 对象，拿不到 SwiftUI 的 `selection`（`@State` 只在视图
内部可写）。解法是一个单例中转 `PageRouter`：

- 外部请求切页 → `pageRouter.request(item)`，`revision` +1
- 内容视图订阅 `revision`，把它写进自己的 `selection`
- 界面内部换页 → `noteLocalNavigation(item)` 同步回路由

订阅 `revision` 而不是 `page`：**连续两次请求同一个页面时目标值没变**，
订阅 `page` 不会被唤醒。窗口被 SwiftUI 销毁重建时，新建的视图在
`onAppear` 里读 `router.page`，回到用户最后看的那一页。

`showMainWindow(selecting:)` 的顺序是**先切页再显示窗口**。反过来窗口会
先显示旧页面然后再跳过去，用户看到闪一下。

### 系统监控卡片：单位陷阱

`DashboardSystemCards.swift` 里三个数据源单位不一样：

- `memoryDetail.usedPercent` 是 0–100
- `ramPercent` 是 0–100
- 卷的 `usedFraction` 是 0–1，要 ×100
- `MetricTile` 的 `progress` 参数要 0–1

混用会得到「内存 4800%」这种值。

### 「不可用」不能显示成 0

读不到数据的 tile 显示「不可用」，status 显示「无数据」。
显示 0 会被读成「确实是 0」——用户看不出是没采到还是真的空闲。

### ViewBuilder 里不能裸调返回 Void 的函数

```swift
TimelineView(.periodic(from: .now, by: 1)) { _ in
    SystemMetricsCollector.shared.start()   // ❌ type '()' cannot conform to 'View'
    let _ = SystemMetricsCollector.shared.start()   // ✅
}
```

ViewBuilder 闭包里只有 View 表达式能成立。返回 `Void` 的副作用函数要用
`let _ =` 明确丢弃返回值，否则编译报「类型 () 不能符合 View」。

### 菜单栏图标跟着状态走

图标语义由**形状**承担，颜色留给菜单里的状态点：模板图会被系统按明暗
主题反色，上色会被吃掉。

- 允许睡眠 = `moon.zzz.fill`
- 保持清醒 = `cup.and.saucer.fill`
- 已禁止睡眠 = `exclamationmark.octagon.fill`

刷新时机用 `objectWillChange` + `Task` 推到下一轮主线程：
`objectWillChange` 在赋值**之前**发出，直接刷新读到的是旧值。

状态一律「颜色圆点 + 文字」双编码，不靠颜色单独区分。

---

## v1.11.4 — API Key 一键授权

### 问题

Deep Sleep 用 ad-hoc 签名（没有 Developer ID 证书），签名身份就是可执行
文件的 cdhash，**每次重新构建都会变**。钥匙串条目的 ACL 里记的正是
`cdhash:xxxx`（实测，见条目 ACL 里那条 `Partitions` 描述），所以每次更新
之后，新版本读旧条目都会被当成陌生应用，弹框要密码。

原来的解法是「点编辑、把 API Key 重新填一次」—— 有 N 条任务就要填 N 次。

### 解法

`KeepAliveKeychainAuthorizer`：一次点按，把 N 条全部触发一遍授权，
用户在每个框上点「始终允许」，之后这个版本就不会再弹。

**不发任何网络请求**，只读钥匙串。

### 判定「始终允许」还是「仅此一次」

这是整个功能里最容易写错的地方。

**不能靠「再读一遍成功」判断**：用户点「仅此一次」之后，同一个进程在本轮
生命周期内再读同一条不会再弹框（系统记住了这次会话的授权）。两个选项都会
让第二次读取成功。

**唯一可靠的判据是 ACL 里受信任应用的数量**：

- 「始终允许」把当前 cdhash 追加进 ACL → 数量 +1
- 「仅此一次」不碰 ACL → 数量不变

所以授权前记一次、授权后再记一次，**变多了才是真的始终授权**。

计数用 `SecKeychainItemCopyAccess` → `SecAccessCopyACLList` →
`SecACLCopyContents`，统计所有 ACL 里 `SecTrustedApplication` 的总数。
这三个 API 在 macOS 10.10 就标了 deprecated（`SecKeychain` 整体被 `SecItem`
取代），但实测在 macOS 26 上仍然可用、能读到真实数据。这里用它是因为
**没有替代品**：新的 `SecItem` API 完全不暴露 ACL。

### 判定逻辑抽成纯函数

`decide(before:after:elapsed:)` —— 完整路径要弹系统授权框，没法自动化测；
而阈值和 nil 分支才是最容易写错的地方。抽成纯函数后能穷举覆盖。

耗时只作为辅助判据（用户点一下至少一秒，0.5 秒内返回说明没弹过框），
**主判据永远是 ACL 数量变化**。当时把这个判据放宽成
`after >= before` 看测试会不会红 —— 会红。

### 授权成功后要解除「跳过」标记

`KeepAliveKeychainAccess` 记着哪些 account 已知授权失败、调度时直接跳过。
一键授权成功后必须 `clear(account)`，否则调度器仍然主动跳过，等于白授权。

### 能自动化验证到哪一步

- 判定逻辑：22 项断言，全部可自动跑（`scripts/test-keychain-authorizer.swift`）
- ACL 读取：真实钥匙串里自建条目 → 读到受信任应用 → 删掉（`DS_KEYCHAIN_AUTHORIZER_TEST=1` 才跑）
- **「用户点始终允许」那一下没法自动测**，必须人工点。所以真实场景的
  完整验证由用户手测完成。

---

## 本机能编 ≠ CI 能编（SDK 版本差）

v1.11.4 第一次推 tag 时 CI 构建挂了，本机却编得好好的：

    error: value of type 'NSMenuItem' has no member 'preferredImageVisibility'

原因：**本机 Xcode 27.2（SDK 27.2），CI 用 Xcode 26.6（SDK 26.5）**。
`preferredImageVisibility` 是 macOS 27 新增的属性，26.5 SDK 里没有这个符号。

原代码写的是：

```swift
if #available(macOS 27.0, *) {
    item.preferredImageVisibility = .visible   // ❌ 26.5 SDK 编译失败
}
```

**`#available` 只保护运行时，不保护编译期符号是否存在。** SDK 里没有这个
符号，包在 `#available` 里也一样报「没有这个成员」。

### 规矩

用到任何比 CI 更新的 API 时，**必须走运行时探测**，不能靠 `#available` 兜：

```swift
guard item.responds(to: NSSelectorFromString("setPreferredImageVisibility:")) else {
    return  // 老系统本来就没这问题
}
item.setValue(1, forKey: "preferredImageVisibility")
```

枚举值要靠 SDK 头文件查实数，不要猜：
`NSMenuItemImageVisibility` 是 Automatic=0 / Visible=1 / Hidden=2
（`MacOSX27.2.sdk/.../NSMenuItem.h`）。

### 排查手法

CI 报错只有一个文件时，说明**其它文件都过了 26.5 的编译** ——
Swift 是整模块一次性编译，报出的错就是全部错。所以不用疑神疑鬼，
照报错的文件改就行。

本机只装了 Xcode 27，没法切 26.5 SDK 做对齐验证。这种情况只能：
1. 代码层面确认没有引用比 CI 更新的符号（`grep` 一遍 `#available(macOS 27` 之类）
2. 推上去看 CI

### 发版流程上的处理

这次 v1.11.4 的 build job 挂了，**publish job 没跑，release 根本没建出来**
（`gh release view v1.11.4` 返回 "release not found"）。

所以删 tag 重打是干净的 —— 没有任何用户能下载到那个版本。
判断依据是「有没有已发布的产物」，不是「tag 推没推」：

- release 已发出来 → 不能复用 tag，开新版本号（v1.11.4 → v1.11.5）
- release 没发出来（构建失败）→ 可以删 tag 重打同一个版本号

---

## v1.12.0 — 音频控制（实验性）

### macOS 没有 per-app 音量 API

先说结论：**macOS 不提供原生的逐应用音量控制**。系统设置里没有，
公开 SDK 里也没有。这不是「没找到」，是「不存在」。

试过并否掉的路线：

| 路线 | 结果 |
| --- | --- |
| `kAudioProcessPropertyVolumeScalar` | 属性不存在，读不到也写不了 |
| process object 上的任何音量 selector | 即便进程正在出声也不存在 |
| `kAudioDevicePropertySubVolumeScalar` | 对聚合设备返回 `2003332927`（`who?`，四字码表示未知属性） |
| `kAudioHardwarePropertyProcessIsAudible`（`pmut`） | 系统对象上可写，element 可以是 PID，但**写一个 PID 会同时影响所有 PID** —— 是全局开关，不是 per-app |
| per-process 默认输出设备（`sys-obj / dOut@Global / element=pid`） | 写入返回 `noErr`，读回**值没变** —— 被静默忽略 |

所以唯一可行的路是**自己接管音频路径**。

### 最终架构：tap + 聚合设备 + IOProc

参考 `vorssaint/vorssaint-utils` 的 `AppVolumeMixer`（它的注释直接写着
*"Per-app volume control, something macOS does not offer natively"*）：

```
目标进程 ──► tap（mutedWhenTapped）──┐
                                     ├──► 聚合设备 ──► IOProc（vDSP 乘增益）──► 真实输出设备
真实输出设备（作为 sub-device）──────┘
```

四个关键点：

1. **tap 的 mute behavior 必须是 `.mutedWhenTapped`**
   被 tap 的进程声音不再直接走硬件，改由聚合设备的 IOProc 重渲染回去。
   `.muted` 会让进程永远不出声；`.unmuted` 会造成双重播放。

2. **聚合设备的 sub-device 列表放真实输出设备，taps 列表放 tap**
   搞反的话（tap 当主 sub-device）聚合设备能建、能启动，但
   `buffers=0` —— tap 只提供输入，没有输出流。

3. **三个 UID 键不能混用**
   - `kAudioAggregateDeviceUIDKey` — 聚合设备自身
   - `kAudioSubDeviceUIDKey` — 真实输出设备
   - `kAudioSubTapUIDKey` — tap

4. **不需要改系统默认输出**
   聚合设备是 private 的，真实输出设备仍��系统默认。CoreAudio 在设备层混音，
   多个引擎可以同时往同一个物理设备送。

### 为什么音量上限锁在 1.0

增益曲线是平方：`gain = volume²`（0.5 → 0.25，1.0 → 1.0），感知音量才线性。

**上限锁死 1.0，不允许放大**。放大需要限制器（limiter）来防削波，
那是实时线程里最复杂的一块（vorssaint 为此引入了 Boost 的 lookahead limiter
和一个限幅回退路径）。功能需求明确说了「不支持附加音效」，那就不要削波风险，
只做衰减。少一个实时线程里的复杂状态 = 少一类崩溃。

`scripts/test-audio-control.swift` 里有一条断言专门守着这个：
全量程增益不得超过 1。

### 踩过的坑

**tap 的 UUID 拿不到**
`kAudioTapPropertyUID` 读出来是空的。原因是 `CATapDescription` 在
Swift 里的属性名被 `NS_REFINED_FOR_SWIFT` 改过：
`isMono` / `isExclusive` / `isMixdown` / `isPrivate` / `isProcessRestoreEnabled`，
不是 `mono` / `exclusive` / `mixdown` / `privateTap` / `processRestoreEnabled`。

**Swift closure 不能直接当 C 函数指针**
`AudioDeviceIOProc` 是 C 函数指针类型，闭包捕获上下文就编不过
（`a C function pointer cannot be formed from a closure that captures context`）。
解法是把上下文塞进 `AudioDeviceCreateIOProcID` 的 `clientData` 参数，
用 `Unmanaged.passUnretained` 传裸指针，IOProc 里再取回来。

**`AudioBufferList.mBuffers` 不是数组**
它是 C 的柔性数组成员，Swift 里 `mBuffers[i]` 编不过。
用 `UnsafeMutableRawPointer(&abl.pointee.mBuffers).assumingMemoryBound(to: AudioBuffer.self)`
自己算偏移。直接 `&abl.pointee.mBuffers` 还会触发 `TemporaryPointers` 警告
（取的是临时值的地址）。

**`AudioObjectGetPropertyData` 读 CFString 不用 `takeRetainedValue()`**
读 `CFString?` 属性时，`AudioObjectGetPropertyData` 直接填 CFString 引用，
不需要 `takeRetainedValue()`（那是 `Unmanaged<CFString>` 才有的方法）。
写成 `uid.takeRetainedValue()` 编不过。

**`UserDefaults.double(forKey:)` 对缺失键返回 0**
「从没设置过音量」会被误判成「静音」—— 用户打开应用发现所有 app 都没声音。
`storedVolume` 用 `defaults.object(forKey:) != nil` 区分「没设过」与「设成了 0」。

**采样率不匹配导致 tap 采不到音频**
tap 要用**目标进程实际在用的设备**建，不能用系统默认输出的设备。
本机默认输出是蓝牙耳机（44100Hz），而目标进程可能走内置扬声器（48000Hz），
不匹配就是一路零。tap 的 deviceUID 和 stream 要按进程实际的 `kAudioProcessPropertyDevices` 来取。

### 稳定性设计

- **退出路径必须显式 stop**
  tap 是 muted-when-tapped。Deep Sleep 进程死掉时，tap 与聚合设备随之消失，
  被 tap 的应用会**一直哑掉**直到 coreaudiod 清掉残留。
  所以 `applicationShouldTerminate` 里必须调 `shutdownForAppExit()`。

- **IOProc 里不许有锁、分配、Swift 堆操作**
  实时线程上一旦有阻塞就是爆音或丢帧。IOProc 里只做
  `vDSP_vsmul`（vDSP 是无分配的）。

- **实验性功能默认关闭**
  `isEnabled` 存 UserDefaults，默认 false。用户显式开启才建引擎。

- **引擎只在音量 ≠ 100% 且进程在出声时创建**
  音量 100% 的 app 完全不碰 —— 零开销、零风险。

### 没有验证的部分

- **IOProc 的实际增益效果没有在真机上量过。** 链路（tap → 聚合 → IOProc → 输出）
  逐段验证过：tap 建得起来、聚合设备 48kHz/2ch/float、IOProc 能启动并回调
  （实测 141 次回调）、系统默认输出切换成功又恢复成功。但**没有拿到
  gain=1.0 与 gain=0.0 的 RMS 对比数据** —— 探针跑的时候目标进程选错了
  （选到了没真正出声的 `CoreSpeech`），tap 输入是零。
- **蓝牙耳机 / AirPlay 输出未验证。** 本机默认输出是 Redmi Buds 6（44100Hz），
  而 tap 按 48000 建。设备枚举在那轮测试里也出了问题（CoreAudio 只返回
  麦克风），需要重启 coreaudiod 才能复测。
- **多应用同时调节未验证。** 每个 app 一个独立聚合设备、全部指向同一个物理输出设备，
  理论可行（CoreAudio 设备层混音），但没有实测两个引擎同时跑。

### 排查方法留下的痕迹

反复创建 + 销毁聚合设备会把 coreaudiod 的 HAL 状态搞坏 ——
之后 `kAudioHardwarePropertyDevices` 只返回麦克风，`system_profiler` 却仍显示
扬声器正常。是**客户端枚举卡住**，不是硬件坏了，重启 coreaudiod 即可恢复。

调试这类问题时别直接断定「系统音频坏了」：
先对比 `system_profiler SPAudioDataType`（走另一条路径，仍能看到扬声器）
和 CoreAudio 枚举（卡住），两者不一致就说明是 HAL 客户端状态问题。

---

## v1.12.0（续）— 菜单栏入口与音频链路自愈

### 菜单栏入口

音频管理是一个**独立的 `NSStatusItem`**，由设置里的 `menuBar` 开关控制，默认关。
不开的时候菜单栏里不多任何东西，也不会建任何 tap。

- 开关与音量落在同一个 suite：`UserDefaults(suiteName: "com.skyc8266.deepsleep.audio.v1")`，
  键是 `enabled` / `menuBar` / `volume:<bundleID>`。没有另起一套配置。
- 打开菜单栏开关会连带把功能总开关打开 —— 否则菜单里没有任何能调的东西。
- 菜单每次弹出都重建，行是 `NSMenuItem.view` 自定义视图（`AudioMenuRowView`）：
  应用图标 + 名称 + 0–100% 滑杆 + 静音按钮。拖动过程中就生效（`isContinuous`），
  松手才改的话用户听不出哪一档是对的。
- 三种空/异常态：没有 app 在出声、没授权（带「去系统设置授权」一行）、
  授权被撤销后自动回到空态。
- 单独占一格而不是塞进原来的右键菜单：开着时用户要的是抬手就调，
  关掉时不该在菜单栏留东西。

### 补掉的五个洞

| 洞 | 改法 | 为什么 |
| --- | --- | --- |
| 信 `desc.uuid` | 建完 tap 后读 `kAudioTapPropertyUID`（`'tuid'`） | HAL 回写 description 是未文档化行为；Apple 示例读的是属性。旧代码还多建了一个根本没用上的 description |
| 没授权时全零、无错误码 | IOProc 里用 `vDSP_maxmgv` 量**增益之前**的输入峰值；每 6 秒一个窗口，全零且目标 `'piro'`=1 → 拆掉重建一次，再全零就判未授权 | 没授权时 `CreateProcessTap` / 聚合设备 / `AudioDeviceStart` / IOProc 全部 `noErr`，数据全零，没有任何 API 会报错 |
| 上一轮音频残留 | 进 IOProc 第一件事：把所有 out buffer `memset` 成 0 | 没有 tap 数据的周期直接 return 会把硬件缓冲里上一轮内容重复播放，听感是卡带式重复 |
| 按 PID 建 tap，进程换 PID 就断 | `desc.bundleIDs = [bundleID]` + `desc.isProcessRestoreEnabled = true` | app 退出重开换 PID 时 tap 自己跟；有 bundleID 的引擎不再因进程变化重建，少一次断音 |
| ad-hoc 签名导致每次升级重弹授权 | **本轮不改构建配置**，只记结论（见下） | 下面单说 |

授权被撤销的处理：拆掉**所有**引擎。没授权时 tap 照样把 app 从系统混音里摘走了，
数据却是零 —— 留在那儿就是把这个 app 静音了。拆掉声音立刻回来，然后每 6 秒
建一个 1.5 秒的「金丝雀」tap 探一次，探到峰值就自动恢复用户调过的音量。
金丝雀不能常驻：没授权时它会让目标 app 静那 1.5 秒。

### 签名：自签证书，别用 ad-hoc（本条没动构建配置）

实测同一份代码的 designated requirement：

```
ad-hoc 签名   → designated => cdhash H"c901eed7..."              ← 每次构建/每个版本都变
自签 ECC 证书 → designated => identifier "com.x.y" and certificate leaf = H"b1fe859d..."   ← 稳定
```

TCC 按 designated requirement 记账。用 ad-hoc 就是**每发一个版本，用户都要重新
授权一次「录制系统音频」**；用自签证书，只要证书不变，授权跟着 bundle id 跨版本保留。
不需要开发者账号（openssl 现造一张 ECC 证书即可）。

副作用：自签证书不进系统信任链，用户的 Gatekeeper 流程仍是「右键打开」，
和现在 ad-hoc 一样，没变差。

### 异常恢复

| 事件 | 监听 | 动作 |
| --- | --- | --- |
| coreaudiod 重启（`killall`、系统更新、Audio MIDI 设置崩） | `kAudioHardwarePropertyServiceRestarted`（`'srst'`） | 硬失效：先 `stop()` 全量拆，再全量重建，重新挂监听。旧 id 一律不复用 |
| 默认输出设备变化（插 AirPods / HDMI / 手动切） | `kAudioHardwarePropertyDefaultOutputDevice` | 重建聚合设备，tap 的 `deviceUID` 跟着换；否则 tap 抓的是旧设备的流，全零 |
| 设备被拔 | `kAudioDevicePropertyDeviceIsAlive` 掉 0、`kAudioHardwarePropertyDevices` 变化 | 先 `AudioDeviceStop` → 拆聚合设备 → 销毁 tap。**中间不留「tap 活着但没人读」**：`mutedWhenTapped` 期间目标 app 已被摘出混音，读端没了就是真静音。等默认设备回来再建 |
| 目标 app 退出/重开 | `processRestoreEnabled` + 2 秒一轮的进程列表刷新 | 有 bundleID 的 tap 自己跟；无 bundleID 的按 pid 重建 |
| tap 建成功但不出声 | IOProc 峰值 + 6 秒窗口 | 拆掉重建一次，两次全零 → 判未授权，引导去系统设置 |
| 用户中途关掉授权 | 无通知，只能探活 | 6 秒一次窗口 + 金丝雀探测，见上 |
| DeepSleep 自己崩/被杀 | — | tap 是 `isPrivate` 且随进程销毁，音频自动回流，不需要 watchdog。前提是**不能**用 `CATapMuted`（必须是 `mutedWhenTapped`） |

两条实现约束：

- **所有重建走同一个串行队列**（`com.skyc8266.deepsleep.audio.rebuild`），
  队列里只放 CoreAudio 的建与拆，状态只在主线程改。两个聚合设备同时挂同一个
  物理设备会把 coreaudiod 的 HAL 状态搞坏。
- **`AudioDeviceStop` 省电**：目标安静满 8 轮刷新（约 16 秒）就停 IOProc，tap 与
  聚合设备留着。不定成 1 轮 —— 通知音这类间歇出声的 app 会被反复停/启，每次都
  有一个可听的断点。

### 一个不在原清单里的坑：IOProc 上下文悬垂指针

旧实现在 init 里 `var ctx = IOProcContext(...)`，把 `&ctx` 交给
`AudioDeviceCreateIOProcID`。那个 struct 在 init 的栈帧上，init 一返回指针就
指向已回收的栈 —— IOProc 每帧读到的是随机值。现在整块放堆上
（`RenderContext` 类 + `Unmanaged`），生命周期跟着引擎。

顺带：`AudioDeviceCreateProcessTap` 之后 `kAudioTapPropertyUID` 读不到就直接
失败，不再拿 `desc.uuid` 兜底。

### 一处防自激

`kAudioHardwarePropertyDevices` 在我们自己建/拆聚合设备时也会发。无脑全量重建
就成了无限重建，所以那个监听只做一件事：比对当前默认输出设备的 UID 与引擎指着
的是不是同一个，不一样才重建。

### 本轮验证到哪一步

已验证：Debug 编译通过；`scripts/test-audio-control.swift` 44 项全过；
当时的变异脚本 6 个变异点全部被抓住（该脚本 2026-11-26 随变异测试一起移出）。

没验证（本机没有替用户点授权，也没有可听的比对）：
点过「允许」之后增益是否真的生效、已授权时是否还会重复弹窗、
蓝牙/AirPods 切换时的断音与重建耗时、多个引擎同时跑时的混音。
这几条只能在授权后由人耳确认。

---

## 2026-11-16 ~ 2026-12-20 实施记录（2026-12-21 从 notes.md 移入）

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
