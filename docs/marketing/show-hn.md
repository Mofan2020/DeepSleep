# Show HN

## 标题（选一）

1. `Show HN: Deep Sleep, a native macOS sleep and power manager in Swift`（首选，68 字符）
2. `Show HN: Deep Sleep – a menu bar sleep manager for macOS in Swift`（65 字符）

## 链接

`https://github.com/Mofan2020/DeepSleep`

提交时选 URL 提交，正文留空，发完立刻发首条评论。

## 首条评论

Hi HN, I built Deep Sleep, an open-source macOS menu bar app for the whole sleep and wake cycle.

The problem: I wanted my Mac to stay awake until a download finished, sleep at 2am and wake up at 7:30. `pmset` can do all of that, but its CLI is unfriendly, and `caffeinate` only covers the keep-awake half. macOS has no UI for this.

What it does:

- Keep awake for idle sleep, display sleep, and lid-closed mode
- Scheduled sleep and wake: one-off wake-ups, a repeating weekly wake, and a countdown sleep
- Server mode: stay awake forever, lock the screen every N minutes
- Automation rules from time window, power source, and frontmost app, evaluated every 5 seconds
- CPU temperature and fan control: fixed RPM or a temperature-to-RPM curve, with a fallback to full blast at 90°C
- A toolbox with a system monitor, Quick Quit, DDNS, certificate center, developer tools, and more
- An MCP server (`deepsleep-mcp`) with 288 tools, so an AI agent can call every action in the UI

Under the hood: Swift, SwiftUI and AppKit. Truly persistent sleep control needs root, so there is a privileged helper installed once with one admin prompt; after that, Touch ID. The app talks to it over a Unix socket (mode 0600, peer uid checked with `getpeereid`), and the helper only accepts a fixed set of commands and whitelisted `pmset` keys.

Things I would rather be upfront about:

- Requires macOS 26 or later. It uses new APIs and I did not want to backport.
- Not on the App Store. It is ad-hoc signed, so the first launch needs System Settings > Privacy & Security > Open Anyway.
- Fan control and sleep blocking need the helper; without it the app still works as a keep-awake and scheduler.

It is free and MIT licensed. I would love feedback from people who run builds or downloads overnight. What else do you use `pmset` for that you wish had a button?

## 发帖时间

美东周二到周四 8:00-10:00。冬令时等于北京时间 21:00-23:00。

## 注意

- 回复要快、要具体。被问「跟 Amphetamine 比有什么不同」时，直说：Amphetamine 更早、更成熟。DeepSleep 多了定时唤醒、服务器模式、自动化规则、风扇控制、MCP 服务，但要求 macOS 26+。
- 不要提 Star 数，不要提「求 Star」。
- 不要复制到别的帖子，HN 会识别相同的 URL 帖子。
