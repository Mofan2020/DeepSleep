# Reddit

## 现状判定（2027-01-01）

r/macapps 的规则按「资格等级」分三档：

- Tier 1：上架的 Mac App Store 应用、已认证的开发者、或者有 1 年以上历史或 100+ star 的仓库。还需要 r/macapps 本地 10 karma。
- Tier 2：没有 App Store，但能提供真实身份与带隐私政策、服务条款的网站。
- Tier 3：其余所有人，只能在 The App Pile 集中帖里发评论。

Deep Sleep：没有 App Store，仓库 2026-09-27 建不满一年，0 star，所以现在是 Tier 3。现在发主帖会被移除，只能去 The App Pile 集中帖发一条评论。等仓库到 100 star 或满一年之后，再考虑主帖。

## The App Pile 集中帖评论（现在就能用）

开头带 `[OS]`，正文按 PCP 三段。全文不写 em dash。

```text
[OS] Deep Sleep - Free

I'm the developer of Deep Sleep, an open-source (MIT) macOS menu bar app.

Problem: macOS has caffeinate and pmset, but nothing that puts keep-awake, scheduled sleep and wake, and server mode in one place. Deep Sleep covers keeping awake with the lid closed, one-off and weekly wake schedules, automation rules from time window, power source and the app in front, CPU temperature and fan control, a system monitor, and a toolbox of developer utilities.

Comparison: KeepingYouAwake and Amphetamine are the two best-known keep-awake apps, and both do their core job well. Deep Sleep goes further with scheduled wake, server mode with auto-lock, automation rules, temperature and fan control, and an MCP server that lets AI coding agents call the same actions. The trade-off: it needs macOS 26 or later and is not on the App Store, so the first launch is a Privacy & Security > Open Anyway click.

Pricing: Free and open source under MIT. No paid tier. https://github.com/Mofan2020/DeepSleep
```

发之前去提交页确认当前规则和 flair 是否变过。

## 之后的方向

- 满足 Tier 1 再发主帖：标题按 `[OS] Deep Sleep - Free`，flair 选 `Free`，正文同样按 PCP 三段写，并在第一句写清自己是开发者。
- 同一开发者 30 天内只能发一次推广帖，从上一帖算起，被移除也算。
- 其它子版块（r/macos、r/swift 等）规则各不相同：r/swift 有 Show and Tell 类帖子可发。和 r/macapps 不要同一天发，间隔 3-5 天，文案重写而非复制。
- 有 10 个 r/macapps 本地 karma 之前，不要在别的帖子的评论里提自己的应用。
- 文案里不能有 em dash，触发自动删除。
