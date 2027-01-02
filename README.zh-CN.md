# Deep Sleep

> **[English README](./README.md)** | 中文

<p align="center">
  <img src="./docs/images/icon.png" width="128" alt="Deep Sleep 图标">
</p>

![Platform](https://img.shields.io/badge/Platform-macOS%2026%2B-blue.svg)
![Swift](https://img.shields.io/badge/Swift-5.9-orange.svg)
![License](https://img.shields.io/badge/License-MIT-yellow.svg)
![Release](https://img.shields.io/github/v/release/Mofan2020/DeepSleep)
![Downloads](https://img.shields.io/github/downloads/Mofan2020/DeepSleep/total)
![Stars](https://img.shields.io/github/stars/Mofan2020/DeepSleep)

[在 X 上分享这个项目](https://twitter.com/intent/tweet?text=Deep%20Sleep%3A%20a%20native%20macOS%20sleep%20and%20power%20manager%20in%20Swift&url=https%3A%2F%2Fgithub.com%2FMofan2020%2FDeepSleep)

原生 Swift 写的 macOS 睡眠管理器。用来保持清醒、彻底禁止休眠，也能定时睡眠与计划唤醒。

- **Bundle ID**：`com.skyc8266.deepsleep`
- **应用名**：Deep Sleep
- **最低系统**：macOS 26.0
- **语言 / 框架**：Swift 5、SwiftUI + AppKit、IOKit、LocalAuthentication
- **当前版本**：2.0.1

## 安装

```sh
brew install mofan2020/tap/deepsleep
```

或者从 [Releases](https://github.com/Mofan2020/DeepSleep/releases) 下载 `DeepSleep.zip`，
解压后把 `Deep Sleep.app` 放进 `/Applications`。

应用是 ad-hoc 签名，首次打开若被系统拦下，到「系统设置 → 隐私与安全性」里点「仍要打开」。
想自己构建见下文。

## 功能

### 保持清醒

| 能力 | 说明 | 需要授权 |
| --- | --- | --- |
| 阻止空闲睡眠 | 等同 `caffeinate -i`，系统不再因无操作而睡眠 | 否 |
| 保持屏幕常亮 | 显示器不因空闲关闭 | 否 |
| 阻止系统睡眠 | 合盖也不睡 | 是（完全控制） |

### 完全控制

一次管理员授权装上特权助手，之后这些能力长期可用，不再要求管理员密码：

- 阻止系统睡眠（含合盖）：由助手持有 `PreventSystemSleep` 断言
- 完全禁止系统睡眠：写入 `pmset -a disablesleep 1`，重启后依然生效
- 电源设置读写：`sleep`、`displaysleep`、`disksleep`、`hibernatemode`、`powernap`、
  `womp`、`ttyskeepawake`、`lowpowermode`、`autorestart`、`lidwake` 等
- 计划唤醒：`pmset schedule wake`，由系统电源服务执行

「停用并卸载」会把 `/Library` 下的文件与 launchd 任务全部移除，系统回到安装前的状态，
也可以手动执行 `DeepSleep/Resources/uninstall-helper.sh`。

### 自动化规则

规则由「触发条件」和「要保持的状态」组成，引擎每 5 秒评估一次：

- 时间段：工作日 09:00–18:00 保持清醒，支持跨零点区间
- 电源状态：接入电源时 / 使用电池时
- 应用运行中：指定的应用正在运行时
- 应用在前台：指定的应用处于前台（当前获得焦点）时
- 电池电量低：内置电池电量低于阈值时
- 低电量模式：开启或关闭时
- 外接显示器：连接或未连接外接显示器时
- CPU 负载高：1 分钟平均负载折算成百分比超过阈值时

动作可以组合：叠加保持状态、触发时发邮件、跑一次智能进程调度，以及一次性动作（发系统通知、立即睡眠、执行一条已配置的定时命令、启动或停止某个开发者工具服务、打开链接或应用路径）。

规则只表达意图，申请与释放由控制器统一处理，所以规则和手动开关不会互相打架。

### 交给系统自动化

| 通道 | 怎么用 |
| --- | --- |
| Siri | 说「用 Deep Sleep 保持清醒」「用 Deep Sleep 查询睡眠状态」，完整短语用 `--automation` 查看 |
| 快捷指令 | 「快捷指令」App 里直接有 Deep Sleep 的动作，可以拼进任何自动化流程 |
| 自动操作 / AppleScript / shell | 调用 `deepsleep://` URL，见下文 |
| 聚焦 / 控制中心 | 上面的动作也会出现在这里 |

### 快速退出

指定一个全局快捷键（默认 **⌥⇧⌘H**，可在界面里重新录制），按下就把选定的应用连同全部子进程一起结束。

- 这是强制结束，不等待保存，也不给应用收尾的机会
- 系统进程有硬编码名单保护（Finder、Dock、WindowServer、powerd、tccd 等，
  完整清单见 [docs/architecture.md](docs/architecture.md) 第六节）。命中的进程连同整棵子树一起跳过，没有开关能绕过
- 需要 root 的进程交给特权助手；助手不可达时退回本进程权限，并在结果里说明
- 名单里的应用没在运行时，结果会写「未在运行」
- 「演练一次」只列出会结束哪些进程，不动手

### 其他

- 倒计时睡眠
- 诊断与修复（左侧「维护」分组）：设备诊断全面检查硬件、系统与配置并给出结论与处理建议；开发者工具诊断检查目录权限、软件包、服务配置、端口、站点证书与 hosts 同步，可逐项确认后修复
- 总览：卡片可拖动排序、显示或隐藏，并一键恢复默认布局；除保持清醒、系统监控、环境与最近事件外，另有定时与唤醒、服务器模式、自动化、温度与风扇、开发者服务、Mini Uptime 卡片
- 工具箱：所有工具收在一页，卡片可置顶（进程优先级 / Hosts 编辑 / Quarantine / AI 保活 / 音频控制 / 图片超分 / 权限工具 / 代码签名与签名管理 / lsof 查询 / Shell 配置 / DDNS / 证书中心 / 照片管理 / TrustMe），另有「开发者」分组管理本地软件包、服务、网站、日志、运行环境与部署数据；左侧「维护」分组的「诊断与修复」把设备诊断与开发者工具诊断合在一起
- 音频控制（实验性）：单独调节不同应用的音量，不改系统主音量。默认关闭，在工具箱里开启。列表按「应用名」列出，同一个应用有多个进程时写成「应用名/进程名」（比如 `SkycMedia/GPU`），DeepSleep 自己的进程不列、不给调。
- 未响应应用检测：自动发现卡死的应用，从菜单栏位置弹出提示，可选忽略 / 强制退出 / 重启
- AI 保活：每天固定时刻给订阅制 AI 服务发一条极短请求，让使用窗口别闲置到点重置
- 菜单栏常驻：左键打开主界面，右键弹出快速设置，Control + 左键等同右键
- 关掉所有窗口后隐藏 Dock 图标，应用继续在菜单栏后台运行
- 活动页：外部活动、服务日志、运行日志集中在「活动」页的三个页签里；运行日志按条数与天数自动裁剪
- 应用与特权助手都能自我更新

### 系统监控

- **实时监控面板**：CPU 与内存的历史曲线、每核心占用、内存明细（应用 / 联动 / 压缩 / 缓存 / 交换空间）、所有磁盘卷用量、网络上传下载速率、负载均值、开机时长、热压力。Top 进程扩到前 10 名，可按 CPU 或按内存排序。
- **开机自启**：默认开，写入 `~/Library/LaunchAgents/com.skyc8266.deepsleep.plist`；
  「完全控制」页可关。用户主动退出后不会被强行唤起。
- **CPU / RAM 过载告警**：连续 N 秒超过阈值时提示前三大占用的进程，
  用户可冻结（SIGSTOP）或结束（SIGKILL），也可忽略。
- **单进程 RAM 超阈告警**：任一进程 RSS 超过设定值立刻提示（不等持续）。
- **CPU 温度告警**：系统监控页显示实时温度，任一传感器达到设定阈值就发通知与邮件（不发进程冻结，温度问题不是杀进程能解决的）。阈值 40–105°C 可调。温度读数与「温度监控」页同源，都走特权助手的 IOHID 私有温度事件通道。
- **温度监控**：新增「温度监控」页，列出 SoC、电池、存储等传感器的实时读数。走 IOHID 私有温度事件通道，由特权助手读取（与 90°C 兜底同一数据源，助手不可用时该页显示温度不可用）。同一传感器的多条通道合并成一行，取其中最高值。
- **风扇控制**：新增「风扇控制」页，三种模式 —— 交给系统、固定转速、按规则调速。规则需要三个参数：目标风扇、最低温度、最高温度，低于最低温度用最低转速，高于最高温度用最高转速，中间随温度线性变化。固定转速与规则调速需要完全控制权限，并需先同意免责声明。
- **90°C 强制最大转速**：任一传感器达到 90°C，所有风扇立即拉到各自最大转速，压过你设置的任何模式与规则。温度回落后仍保持 60 秒再恢复原模式。
- **自定义告警规则**：新增「告警规则」页，可自定指标、比较方式、阈值、持续时间和动作。指标覆盖 CPU 使用率、内存使用率、单进程内存、CPU 温度和磁盘使用率。条件连续满足设定时长才触发。规则只发告警，不结束进程。
- **阻止外部磁盘空闲休眠**：电源设置页的高级选项。外置硬盘不会因为长时间无操作转入低功耗状态，避免传输中断与唤醒延迟。不阻止系统睡眠，也不能阻止电池耗尽时关机。
- **完全卸载**：撤销所有断言，恢复 disablesleep，清理配置（Preferences / Caches / Application Support / Saved State / Logs），卸载助手，删除自启 plist，删除 .app 包。侧栏「卸载 Deep Sleep」项入口。

## 命令行接口

Deep Sleep 可以被脚本调度：

```sh
open -a "Deep Sleep" --args --hold idle-system,display
open -a "Deep Sleep" --args --release
open -a "Deep Sleep" --args --status
```

| 参数 | 说明 |
| --- | --- |
| `--hold <kinds>` | 逗号分隔。接受 `idle-system` / `display` / `system` / `disk-idle`，以及 `idle`、`screen`、`lid`、`all` 等别名 |
| `--release` | 释放全部保持 |
| `--status` | 输出当前状态，含 `powerWatcher=`、`audits=` 等诊断字段 |
| `--wait <秒>` | 与 `--status` 配合，等一段时间后再报告（用于验证对账频率） |
| `--enable-full-control` | 触发一次性管理员授权安装特权助手，等价于界面按钮 |
| `--disable-full-control` | 卸载特权助手并恢复系统原状 |
| `--window-self-test` | 自检窗口显示与 Dock 图标策略（关窗 → 隐藏 Dock → 重开 → 恢复） |
| `--blockers` | 列出当前所有在阻止休眠的进程 |
| `--changes` | 列出检测到的电源设置改动（区分自身与外部） |
| `--rivals` | 列出其他会修改电源设置的程序 |
| `--helper-version` | 显示特权助手的版本状态（与内置那份的摘要比对结果） |
| `--helper-update` | 手动检查并按内置的那一份更新助手（与界面「立即检查并更新」同一条路径） |
| `--update-check` | 立即检查应用更新并输出结果 |
| `--update-script` | 打印将要执行的更新器脚本（只打印，不执行；用于人工审查） |
| `--quick-quit` | 立刻执行一次快速退出（结束选定的应用及其全部子进程） |
| `--dry-run` | 与 `--quick-quit` 配合：只列出会结束哪些进程，不动手 |
| `--automation` | 打印 Siri 短语与 `deepsleep://` 的命令清单 |
| `--hotkey-status` | 打印快速退出快捷键的注册状态（排查「按了没反应」） |
| `--autostart` | 由 LaunchAgent 自启动时传的参数：不抢主窗口焦点，仅跑菜单栏与监控 |
| `--server-mode <0\|1>` | 开启或关闭服务器模式（系统永不睡眠 + 定时关屏锁屏） |
| `--audio` | 打印音频控制状态（开关 + 各应用音量） |
| `--audio on\|off` | 开启或关闭逐应用音量控制 |
| `--audio set <应用> <音量>` | 设置某个应用的音量（0–1，或 0–100 的百分数） |
| `--nice <pid> <value>` | 把 pid 的 nice 设为 value（[-20, 19]）；系统进程会被助手拒绝 |
| `--hosts <sub>` | Hosts 编辑：list（白名单）/ read（打印原文）/ write <file>（用文件覆盖）/ allow [uids=...] [names=...]（更新白名单） |
| `--quarantine <sub>` | Quarantine 属性：scan <dir>（列出带属性的文件）/ clear <dir>（清除），支持 `--no-recursive` / `--no-hidden` |

> `--hold` 与 `--release` 作用于启动它的那个实例。macOS 是单实例机制，
> 对已经在运行的实例再传参不会生效。需要脚本持续控制时，请用下面的 URL 或自动化规则。

### `deepsleep` 命令行工具

应用里随包提供独立的命令行工具 `Contents/MacOS/deepsleep`，通过控制 socket 连接正在运行的 Deep Sleep，覆盖 MCP 暴露的全部控制方法。

```sh
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" status
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" blockers
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" --json blockers
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" methods log
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" describe log_read
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" call log_read --count 20
```

全局选项：`--json` 输出 JSON，`--app <路径>` 指定另一个应用包，`--timeout <秒>` 设置 socket 超时，`--no-launch` 在应用没运行时直接报错、不自动拉起。完整命令列表见 `deepsleep help`。

### `deepsleep://` URL 接口

```sh
open "deepsleep://hold?kind=idle-system,display&minutes=60"
open "deepsleep://release"
open "deepsleep://quick-quit?dry-run=1"
```

URL 每次都会送到正在运行的那个实例，所以比命令行参数更适合重复调用。
AppleScript 用 `open location "deepsleep://release"`，自动操作用「打开 URL」动作。
完整的命令表与参数见 [docs/architecture.md](docs/architecture.md) 的「URL 命令一览」。

## 服务器模式

让一台 Mac 当服务器用：系统永不睡眠，空闲到设定时长就关屏锁屏。
屏幕关掉之后倒计时停在零，不再反复关屏；你回来操作后重新开始计。

开启服务器模式本身不会立刻关屏，是等真正空闲到设定时长才关。
你在开启前已经离开多久都不影响：计时从开启那一刻起算。

```sh
open "deepsleep://server-mode?value=1"
```

实现要点：

- 系统不睡通过 `pmset disablesleep=1` + 特权助手持有的 PreventSystemSleep 断言双重落实，与「完全禁止睡眠」共用对账层。
- 关屏走 `pmset displaysleepnow`。**锁屏依赖系统设置 → 锁屏 → 立即要求密码**：勾上之后，关屏即等同 macOS 要求输入密码（Deep Sleep 不写 `~/Library/Preferences/com.apple.screensaver.plist`，所以不会偷偷改你的偏好）。
- 服务器模式期间系统监控若启用：仅告警，不弹冻结 / 终结对话框。
- 退出时 `disablesleep` 自动恢复为 0。

参数：

- 空闲多久后关屏：默认 10 分钟，UI 可调 1–60 分钟。
- 空闲检测方式：默认「内核空闲计时」，不需要任何系统授权；另有「事件监听」可切换，那条路需要「辅助功能」授权。

可用入口：侧边栏「系统控制 → 服务器模式」、`deepsleep://server-mode?value=1|0`、
Siri「用 Deep Sleep 开启/关闭服务器模式」、`--server-mode 0|1`。

## 重启后接着上次的状态

退出再打开（包括重启电脑）不需要重新设一遍。下面这些会自己回来：

- 风扇控制开关。调速规则本来就有单独存档，一起回来。
- 手动打开的保持（阻止空闲睡眠、保持屏幕常亮、阻止系统睡眠、阻止磁盘空闲休眠）。
- 「保持 N 分钟后自动释放」的约定。没过期就按原来的到点时间继续，过期了就不再恢复。
- 「完全禁止系统睡眠」开关。
- 服务器模式，以及它的空闲时长和检测方式。
- 每个应用的音量。

恢复时会先等环境就绪：特权助手要应答，风扇引擎要先清完上次残留，
音频设备要枚举出来。任何一项等不到就跳过，并在日志里写清原因；
只恢复了一部分时顶部会有一条提示，全部成功则只写日志。

目标应用没在运行、或者缺少某个授权时，对应那一项不会被恢复，
也不会因此改坏别的设置。

## 进程优先级（nice）

查看与调整任何非系统进程的 nice 值。

```sh
open "deepsleep://nice?pid=1234&value=5"
```

nice 是 POSIX 的 CPU 调度建议值：`-20` 最优先，`+19` 最让权，`0` 是默认。

- **正值（>0）也必须走 root**：POSIX 的硬约束，应用层无特权也不能调高。
- **改错值会让系统变卡**：负值会跟系统进程抢 CPU；系统进程一律被 Deep Sleep 拒绝。
- **极端值（≤ -10 或 ≥ +15）需要二级确认**：给一句"仍然继续"才生效，由用户自己拍板。负值会让进程跟系统抢资源、正值会让进程几乎拿不到 CPU 时间片。
- 本工具等价于 `sudo renice <value> <pid>`。

被拒绝的目标：pid 1、内核任务、`launchd` / `WindowServer` / `powerd` 等系统进程、
bundle id 在保护名单里的 Apple 应用、可执行文件落在 `/System/Library/` /
`/usr/libexec/` / `/usr/sbin/` / `/usr/bin/` / `/bin/` / `/sbin/` 下的任何进程。

可用入口：侧边栏「工具箱 → 进程优先级」、`deepsleep://nice?pid=<pid>&value=<v>`、
Siri「用 Deep Sleep 调整进程优先级」（提供 pid + value 两个参数）、
`--nice <pid> <value>`。

页面分页：默认每页 20 个进程，可在顶部 / 底部 Stepper 调 10–30。改后落到 `monitorConfig.v1`，下次打开自动恢复。

## Hosts 编辑

读写 `/etc/hosts`，管理「谁能改 hosts」白名单。

写 hosts 必须 root，所以这条路径走特权助手：

- 助手收到 `writeHosts` 后会先检查调用方 uid 是否在 `hosts.editors` 白名单内（白名单为空时放行任何 uid）；
- 写之前备份原文到 `/etc/hosts.deepsleep.bak`；
- 写完后强制把 owner 设回 `root:wheel`、mode `0644`，不让任何调用方把 hosts 变成可执行。

白名单改动本身也走助手（`setHostsEditors`），且只有当前白名单内的 uid 才能改它 —— 避免普通 uid 加自己。

```sh
open "deepsleep://hosts-read"           # 读全文
open "deepsleep://hosts-editors?uids=501,502&names=mofan"  # 改白名单
```

可用入口：侧边栏「工具箱 → Hosts 编辑」、`deepsleep://hosts-read|hosts-write|hosts-editors`、
`--hosts list|read|write <file>|allow [uids=...] [names=...]`。

## Quarantine 属性管理

macOS 给下载下来的文件打 `com.apple.quarantine` 扩展属性，双击时 Gatekeeper 会弹「未知开发者」提示。本工具扫目录、批量去掉这个属性，让文件下次双击走「非隔离」分支（不绕过签名校验、不绕过公证）。

- 不动 symlink：源文件的隔离标记属于它真正的来源，不是当前扫描目录的判定范围；
- 只删 `com.apple.quarantine`，不动其他扩展属性；
- 单个属性删除是 libc 级原子操作，不存在「删了一半」状态；
- 整个流程走本进程 xattr，不需要完全控制。

```sh
open "deepsleep://quarantine-scan?path=~/Downloads"
open "deepsleep://quarantine-clear?path=~/Downloads"
```

可用入口：侧边栏「工具箱 → Quarantine」、
`deepsleep://quarantine-scan|quarantine-clear`、
`--quarantine scan|clear <dir> [--no-recursive] [--no-hidden]`。

## 工具箱

所有工具收在一个页面上。侧边栏只有一个「工具箱」入口，每个工具是一张卡片。
点卡片进入该工具，点图钉把卡片置顶，「重置排序」恢复默认顺序。
置顶的工具单独排在最前，其余工具按类型分组：系统工具、网络与监控、优化与诊断、AI 与自动化。

| 卡片 | 做什么 |
| --- | --- |
| 进程优先级 | 查看与修改任何非系统进程的 nice 值 |
| Hosts 编辑 | 读写 `/etc/hosts`，管理「谁能改 hosts」白名单 |
| Quarantine | 扫描目录，清除文件上的 `com.apple.quarantine` 属性 |
| AI 保活 | 每天固定时刻给订阅制 AI 服务发一条极短请求 |
| 图片超分 | 把一张或一批图片放大 2 到 4 倍，神经网络超分 / Lanczos / 双三次 / 最近邻；队列按算法自动分配同时跑几张 |
| 权限工具（chmod） | 按需算出权限值，同时显示八进制与符号形式，写到指定文件或目录，每一步都能撤销 |
| 代码签名与签名管理 | 检查 app 或可执行文件的签名（有效性、标识符、团队、证书链、权限），或用钥匙串里的证书重新签名；签名管理里可查看每个签名身份的证书主体、签发者、序列号、有效期、公钥、用途与指纹等详细信息，避免选错身份 |
| lsof 查询 | 查端口或文件被哪个进程占用，按端口、PID、路径查 |
| Shell 配置 | 编辑 `.zshrc` 等启动文件，保存前备份并做语法检查 |
| 网络唤醒 | 扫描局域网设备，向选定设备发送 WOL 魔术包 |
| DDNS | 保存 DNS 服务商 API Key（Cloudflare / 阿里云 DNS / DNSPod / 腾讯云 DNSPod / DigitalOcean / Porkbun / GoDaddy / NameSilo / deSEC / dynv6 / ClouDNS / Vercel / NS1 Connect / Gcore / Spaceship，只存 macOS 钥匙串），列出已有 DNS 条目，按规则获取本机公网 IPv4 / IPv6 并自动创建或更新域名的 A / AAAA 记录 |
| 证书中心 | 一键生成自签 CA 并写入系统信任，用它签发电邮、文档、代码与 SSL/TLS 证书；自定义主题、有效期与续期时间，支持自动续期；每个 CA 与证书都可打开详细信息（主体、签发者、序列号、有效期、签名算法、公钥、用途、SAN 与指纹等），概览会统计已过期与即将过期的数量；导出固定为一个 ZIP 压缩包（含私钥、CA，以及签发证书时的证书本体；导出 CA 时不重复放证书），也支持整体备份，并能导入已有的自签 CA 继续管理 |
| TrustMe | 把 Deep Sleep 用到的签名证书加入系统信任；所有凭据集中在同一个钥匙串条目里（旧版分散条目会在授权时自动并入）。打开页面会一次性自动检查证书信任、实际读取钥匙串内容验证 Deep Sleep 是否有访问权，并检查系统权限（系统音频录制、屏幕与系统音频录制、完全磁盘访问、照片图库写入、麦克风、相机、辅助功能、输入监控、桌面 / 文稿 / 下载文件夹）；无法读取或未授权时点顶部「开始授权」，一次完成全部钥匙串读取与系统权限请求，逐项显示结果，需手动开启的权限可直接打开对应系统设置页 |
| 照片管理 | 可同时监听多个文件夹（含子文件夹，可随时添加或移除），新放入的图片与视频自动、静默导入系统「照片」的默认图库，不保留文件夹结构；开始监听前已有的文件不导入，导入成功后默认把源文件移到废纸篓（可关闭），导入记录按每页 20 条分页显示。使用前请阅读界面上的数据丢失警告与免责声明，建议复制文件而不是移动原文件 |
| 开发者工具 | 由 Deep Sleep 自己下载、安装和管理的本地开发工具包管理器，不依赖 Homebrew：PostgreSQL、MySQL、Mailpit、llama.cpp、MLX、Nginx、Caddy、Apache、Cloudflare Tunnel、frp、PHP、Node.js、Go、.NET、Python、Redis 与 dnsmasq，另有 Deno、Bun、pnpm、GitHub CLI、ripgrep、fd、bat、zoxide、fzf 等命令行工具，32 种软件包共 272 个版本，每一种、每一个版本都提供源码编译选项。PHP 预编译包包含 sodium 扩展，源码编译可自选 25 个扩展（sodium、openssl、curl、mbstring、pdo_mysql、pdo_pgsql、pgsql、mysqli、sqlite3、pdo_sqlite、fileinfo、bcmath、exif、ftp、pcntl、sockets、gd、zip、intl、soap、calendar、shmop、sysvmsg、sysvsem、sysvshm），列表之外的扩展可在自定义编译参数里直接填写，所需依赖库自动编译；下载在 SuperDownloadManager（SDM）后端可用时默认走 SDM 多线程下载，连续失败两次后回退到内置下载器；命令行工具新增 acme.sh。可选预编译包、国内镜像或源码编译（安装前逐条列出源码编译依赖并标明已安装、未安装还是安装时自动下载），点安装后可查看推荐线路与其他可选线路并自行选择，所选线路失败时自动换下一条。软件包可按 Web 服务器、内网穿透、编程语言、邮件、DNS、数据库（另附本地模型）分类筛选；下载或安装进行中可取消，并清理未完成的临时文件。支持启动、停止、重启服务，端口被占用时可在错误旁强制退出占用进程（先确认，再请求正常退出，5 秒后仍未退出则强制结束，并显示进度），编辑结构化配置或生成后的配置文件，查看日志（可直接在系统「控制台」里打开日志文件实时查看）；侧边栏只有一个「开发者工具」入口，页面顶部用页签切换软件包、服务、网站、服务日志、运行环境、部署、内网穿透、数据库管理、数据与目录页面（原「端口与进程」页已删除，查端口与进程请用工具箱的 lsof 或服务页；原「诊断与修复」页并入维护分组）；卸载软件包前会弹出确认框；源码编译对话框内容可滚动并支持自定义编译参数，软件包页的齿轮打开开发者工具设置；软件包版本列表从上游（GitHub Releases、官方索引与下载页）自动获取并组合成新的版本目录，默认每 24 小时自动刷新一次（可在设置里关闭，也可在软件包页手动刷新）；可视化配置本地网站（静态、PHP 并可选 PHP 版本、反向代理、重定向），自选 Web 服务器、域名、HTTP/HTTPS 端口、CORS、从内置规则文件选择的站点重写规则（默认 PHP、WordPress、Discuz!、ThinkPHP、Laravel 等），可选择 nginx 由助手转发 80/443 或经特权助手直接监听 80/443，与证书（选证书中心里已签发的证书，或自动签发并可选 CA），也可切到手动模式直接编辑原始配置，并可浏览站点目录、编辑文本文件、新建、导入、重命名与删除；内置 Adminer 在浏览器里管理 MySQL 与 PostgreSQL；查看或修改 root / postgres 密码，保存前需要 Touch ID 或登录密码确认（只存 macOS 钥匙串），MySQL 还支持创建用户、管理与删除权限（同样需要生物识别确认）；数据库、PHP、Mailpit、Web 服务器、Adminer 等服务的运行状态在重新打开 Deep Sleep 时按退出前状态恢复（运行中的自动重新启动，已停止的保持停止）；通过特权助手转发 80/443 端口。 |
| 备份 | 自定义备份内容：应用设置、应用数据、证书中心（含私钥备份）、开发者工具配置、网站文件、数据库数据与已安装软件包；支持手动备份、每天或每周定时备份、按份数自动清理旧备份，支持导出与导入备份 ZIP 并恢复。备份或恢复数据库类内容前会自动暂停运行中的 PostgreSQL、MySQL、Redis，备份完成后恢复；恢复开发者工具内容前会停止正在运行的服务。 |

## MCP 服务

Deep Sleep 内置 MCP 服务器（`deepsleep-mcp`，随应用放在 `Contents/MacOS/`）。侧边栏「工具」组里的「MCP 服务」页可以一键把它接进 12 个常见的 AI agent：Hermes Agent、OpenClaw、Claude Code、Claude Desktop、Cursor、Windsurf、Codex CLI、Gemini CLI、VS Code、Cline、Zed 与 opencode。

| 做什么 | 说明 |
| --- | --- |
| 一键接入 | 页面列出每个 agent 的配置文件路径与接入状态。点「接入」把 `deepsleep` 条目合并进它的 MCP 配置并保留原有内容；点「移除」只删这一条。 |
| 手动配置 | 每个 agent 都有复制配置片段的按钮，页面底部还有通用的 `mcpServers` JSON 片段，可以粘贴进任何支持 MCP 的客户端。 |
| 能做什么 | 工具覆盖 Deep Sleep 界面里的全部操作：保持清醒、电源与计划、自动化规则、服务器模式、散热与风扇、告警规则、系统监控、快速退出、外部活动、未响应检测、音频控制、进程优先级、Hosts、Quarantine、AI 保活、开发者工具（软件包、服务、站点、数据库、部署、内网穿透）、证书中心、签名管理、TrustMe、DDNS、Mini Uptime、网络工具、图片超分、Plist 编辑器、Shell 配置、诊断与修复、网络唤醒、智能进程调度、照片管理、日志、更新、备份与卸载。 |
| 怎么执行 | agent 通过 stdio 启动 `deepsleep-mcp`，它把调用转给正在运行的 Deep Sleep，应用没在运行时会自动拉起。需要用户在界面里点击、输入管理员密码或 Touch ID 的操作不会静默执行，会返回提示说明要去哪个页面完成。 |

## AI 保活

订阅制 AI 服务（Claude、Codex、Gemini、DeepSeek 这类）通常有一个「从你上次使用开始算」
的滚动使用窗口。放着不用，窗口到点重置。

AI 保活在你设定的时刻，给你指定的服务发一条极短的请求，让窗口一直续着。

每天发几次、在哪几天发，都由你定。时刻精确到分钟，按本机时区算。

每条任务要填这些：

| 字段 | 填什么 |
| --- | --- |
| 服务地址 | 服务端地址，例如 `https://api.anthropic.com`。末尾有没有 `/v1` 都行 |
| 请求格式 | `OpenAI`（Bearer 认证，`/v1/chat/completions`）或 `Anthropic`（`x-api-key`，`/v1/messages`） |
| 模型名 | 服务支持的模型即可。「刷新模型列表」从服务端拉名字，也能手填 |
| API Key | 存在 macOS 钥匙串里，不写进偏好设置，不出现在日志中 |
| 发送时刻 | 一天里的几个时刻。默认 09:00 与 14:00 |
| 运行日 | 每周哪几天跑。默认周一到周五 |
| 请求内容 | 发出去的文本。默认让模型回一句 `ping`。「恢复默认模板」可以还原 |

几点说明：

- 每条请求只要求 1 个 token 的输出，消耗极低，但仍会记进该服务的用量统计。
- 滚动窗口怎么重置由服务端决定。Deep Sleep 按计划把请求发出去，
  窗口能不能因此续住，看服务自己的规则。
- 没选中的那几天不发请求，那几天的窗口会自然重置。
- 到点时 Deep Sleep 没开着，这个时刻就跳过，下一个时刻重新开始。
- Deep Sleep 退出后保活就停了。

## 外部活动

电源控制往往是几个程序在抢，Deep Sleep 只保证自己那一份。

```sh
open -a "Deep Sleep" --args --blockers   # 谁在阻止休眠
open -a "Deep Sleep" --args --changes    # 谁改了电源设置
open -a "Deep Sleep" --args --rivals     # 谁在跟 Deep Sleep 抢
```

`--blockers` 直接向内核取所有电源断言，按进程分组，并标出 Deep Sleep 自己。
`UserIsActive` 这类表示「用户正在操作」的断言不计入。

`--changes` 每 6 秒对 `pmset -g` 做一次快照比对，能给出改了什么、从什么变成什么、
什么时候，以及是不是 Deep Sleep 自己改的。macOS 没有公开 API 能查出是哪个进程写进去的，
所以这里不猜进程名。

`--rivals` 扫描正在运行的非 Apple 应用，在二进制里找 `disablesleep` /
`SleepDisabled` 字符串，用来找出那些直接改系统设置的程序，例如 AlDente。
读不到文件一律当作「不是」，宁可漏报也不误报。

检测到冲突只把事实列出来，不会去关掉别的程序。

## 权限与安全

真正彻底的睡眠控制都需要 root，所以这里用「一次性安装、长期驻留」的助手，避免每次操作都弹密码框：

1. 在「完全控制」页点「启用完全控制」，系统弹出一次管理员授权
   （已录入 Touch ID 的机器可以直接用指纹确认）
2. 授权用于把助手二进制写入 `/Library/PrivilegedHelperTools/`，
   并注册一个 launchd LaunchDaemon 让它常驻
3. 之后的提权操作只需要 Touch ID / 登录密码做本地确认，再经 UNIX socket 交给助手执行

助手侧的防护：

- socket 在 `/var/run/com.skyc8266.deepsleep.sock`，归当前登录用户所有，权限 `0600`
- 每个连接都用 `getpeereid()` 校验对端 uid，非登录用户直接拒绝
- 可写入的 `pmset` 键有白名单，取值必须是纯数字
- 只接受固定的命令枚举，不执行任何外部传入的 shell 字符串
- 必须以 root 运行，否则直接退出

## 更新

两条互不影响的更新路径。

**应用自己。** 启动 15 秒后拉取 Release 列表，取版本号最高的一条（跳过草稿，
保留预发布），下载其中名为 `DeepSleep.zip` 的资产。只有版本号严格更高时才更新，
版本号解析失败按「没有更新」处理。

安装前要过这几道检查，任何一步不过就放弃：

| 检查 | 排除的情况 |
| --- | --- |
| zip 能解开 | 中断的下载 |
| 里面的 `.app` 的 bundle id 是 `com.skyc8266.deepsleep` | 拿错了东西 |
| 版本号与 Release 声称的一致 | 版本错配 |
| 通过 `codesign --verify` | 包结构损坏 |
| Release 附了 `DeepSleep.zip.sha256` 时比对摘要 | 内容被改动 |

替换由临时目录里的独立脚本完成，脚本先等应用退出，再「挪走旧的、放入新的」，
任一步失败都回滚。可以先用 `--update-script` 把脚本打印出来人工审查。

**特权助手。** 助手装在 `/Library/PrivilegedHelperTools/`，可能落后于应用内置的那一份。
它是 root 常驻，能自己替换自己（`updateSelf`），所以更新不需要再授权一次。

- 应用启动后自动检查一次，两份内容不同就地替换；失败时本轮不再试，原因显示在「更新」页
- 也可以在「更新」页点「立即检查并更新」：先检查，有差异会弹框说明并询问，确认后更新
- 判据是两份二进制的内容摘要，不是版本号。只改了应用、没动助手时摘要不变，助手不会白重启一遍
- 旧版助手不认识 `updateSelf`，会返回解码错误而不是崩溃。这种情况需要重新授权安装一次

## 已知限制

- 合盖时能否被定时唤醒取决于机型与电源状态，Apple Silicon 机型合盖时通常不会被唤醒
- 取消唤醒会清掉所有由 `pmset` 排定的唤醒任务，包括别的程序排的
- 分发版本需要自己的开发者证书，ad-hoc 签名只适合本机使用

## 自己构建

需要 Xcode 26 以上（含 macOS 26 SDK）与 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```sh
brew install xcodegen

cd DeepSleep
xcodegen generate                     # 由 project.yml 生成 DeepSleep.xcodeproj

xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep \
           -configuration Release -derivedDataPath build build

open "build/Build/Products/Release/Deep Sleep.app"
```

构建时会自动把 `deepsleep-helper` 嵌进
`Deep Sleep.app/Contents/Library/PrivilegedHelperTools/`。
`project.yml` 里配置的是 ad-hoc 签名，本机可以直接运行。

## 项目结构

```
DeepSleep/
├── project.yml                     XcodeGen 工程定义
├── Shared/                         两个 target 共用的代码
│   ├── HelperProtocol.swift        命令 / 响应 / 常量定义
│   ├── UnixSocket.swift            UNIX socket 封装（长度前缀分帧）
│   ├── PMSetOutput.swift           `pmset -g` 解析（app 与助手共用一份）
│   ├── Version.swift               版本号解析与比较（自动更新的判断依据）
│   ├── ProcessInventory.swift      进程枚举与进程树（快速退出用）
│   ├── ProcessSnapshot.swift       进程统计快照（RSS / CPU% / 启动时间）
│   ├── ProcessStats.swift          进程快照的共享编解码
│   ├── ProcessGuard.swift          强杀保护名单与「该杀谁」的裁决
│   └── TerminationReport.swift     强杀结果的结构与编解码
├── DeepSleep/                      主应用
│   ├── DeepSleepApp.swift          App 入口（主窗口场景）
│   ├── AppDelegate.swift           生命周期 + 命令行接口 + URL 入口
│   ├── Windows/
│   │   ├── MenuBarController.swift 菜单栏图标：左键打开 / 右键设置
│   │   └── WindowCoordinator.swift 主窗口显示与 Dock 图标策略
│   ├── Core/
│   │   ├── AssertionKind.swift     断言类型定义（能力清单）
│   │   ├── SleepController.swift   核心状态机：意图合并 → 实际持有
│   │   ├── PowerWatcher.swift      电源事件监听（睡前拦截 + 唤醒对账）
│   │   ├── PowerActivityMonitor.swift  外部活动：谁在阻止休眠 / 谁改了设置
│   │   ├── UpdateManager.swift     应用自更新：检查、校验、替换
│   │   ├── HelperVersionManager.swift  助手版本检测与自我更新
│   │   ├── AutomationRule.swift    自动化规则模型
│   │   ├── AutomationEngine.swift  规则求值引擎
│   ├── QuickQuit.swift         快速退出引擎（目标名单 → 进程树 → 强杀）
│   ├── GlobalHotkey.swift      全局快捷键（Carbon，不需要辅助功能权限）
│   ├── URLCommands.swift       `deepsleep://` 命令表与解析
│   ├── AutoStartManager.swift  LaunchAgent plist 读写（开机自启）
│   ├── SystemMonitor.swift     CPU/RAM 过载 + 单进程 RAM 阈值采样循环
│   ├── ProcessStatsProvider.swift  应用侧的进程统计 / 挂起 / 杀进程入口
│   ├── MonitorConfig.swift     配置持久化（UserDefaults JSON）
│   ├── AlertWindowController.swift 红字置顶对话框
│   ├── SystemNotifier.swift    UserNotifications 封装（含可点 action）
│   ├── MonitoringCoordinator.swift  SystemMonitor → Alert/Notifier 接线
│   └── Uninstaller.swift       完全卸载编排
│   ├── Intents/
│   │   ├── DeepSleepIntents.swift      App Intents（Siri / 快捷指令 / 聚焦）
│   │   └── DeepSleepAppShortcuts.swift App Shortcuts：说出口的短语
│   ├── Privileged/
│   │   ├── HelperClient.swift      socket 客户端
│   │   └── HelperInstaller.swift   一次性安装 / 卸载
│   ├── Auth/BiometricAuth.swift    Touch ID 授权封装
│   ├── Views/                      SwiftUI 界面（MonitoringView / UninstallView / AutoStartSettings / 快速退出页 QuickQuitView.swift）
│   └── Resources/
│       ├── Info.plist              （含 `deepsleep://` 的 CFBundleURLTypes）
│       ├── install-helper.sh       以 root 运行的安装脚本
│       └── uninstall-helper.sh     以 root 运行的卸载脚本
└── DeepSleepHelper/
    ├── main.swift                  特权助手守护进程
    └── SelfUpdate.swift            助手替换自己（权限最高的一条路径）
```

`scripts/` 下是配套工具：`build-release.sh` 打包发布用的 zip 与摘要，
`check-docs.py` 检查文档与代码是否一致，`test-check-docs.py` 验证前者真的会拦，
`test-pmset-parse.swift` / `test-version-compare.swift` / `test-selfupdate.swift` /
`test-process-guard.swift` / `test-process-stats.swift` / `test-process-snapshot.swift` /
`test-auto-start-manager.swift` / `test-helper-update.sh`
是回归与端到端测试，
`helper-probe.py` 直接与特权助手对话，`probe-unknown-command.py` 验证助手对未知命令的反应，
`make-icon.py` 生成应用图标。

## 开发文档

改代码之前先读 [docs/](docs/README.md)。那里写的是「为什么长这样」和「改动时要注意什么」，
这两件事代码本身说不清楚。

| 文档 | 内容 |
| --- | --- |
| [docs/README.md](docs/README.md) | 索引、五分钟跑起来、文档保鲜机制、硬约定 |
| [docs/architecture.md](docs/architecture.md) | 架构与运作逻辑：权限模型、三层防护、对账范围、两套更新机制 |
| [docs/maintenance.md](docs/maintenance.md) | 常见改动怎么做、怎么验证、调试工具 |
| [docs/release.md](docs/release.md) | 发布流程与检查清单 |
| [docs/gotchas.md](docs/gotchas.md) | 踩过的坑，想简化某段代码之前先看这里 |
| [docs/notes.md](docs/notes.md) | 开发记录：实测证据、未实测项与原因、设计决策 |

文档与代码的一致性由脚本保证，改完跑一次：

```sh
python3 scripts/check-docs.py
```

它会比对命令行参数表、协议命令表、URL 命令表、Siri 短语、保护名单、版本号与文件引用。

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=Mofan2020/DeepSleep&type=Date)](https://star-history.com/#Mofan2020/DeepSleep&Date)

## 许可证

MIT License，见 [LICENSE](LICENSE)。Copyright © 2026 Skyc8266。