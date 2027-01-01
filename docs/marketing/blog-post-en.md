# Building a sleep manager for macOS

Every Mac can stay awake for a while and can wake on a schedule. The tools already exist: `caffeinate` keeps things running, `pmset` reads and writes power settings and schedules wake-ups. Neither has a face. If you want your Mac to stay up until a download finishes, sleep at 2am and wake at 7:30, you end up juggling two command-line tools and hoping one does not undo the other.

Deep Sleep is my attempt to put that in one menu bar app. It is open source (MIT), written in Swift, and requires macOS 26. Here is what the system actually gives you, and where the work went.

## What macOS provides

Three pieces matter.

**Power assertions.** Through IOKit a process can hold assertions that block idle system sleep and idle display sleep. That is what `caffeinate` uses under the hood. The assertion belongs to the process that took it, so when your app quits, it is gone. Apple also reserves the right to ignore assertions; the system can still sleep when it decides to.

**Power settings.** `pmset` handles the rest: whether the lid can put the machine to sleep, idle timers, and more. Several of those keys need root.

**Scheduled wake.** `pmset schedule` can wake or power the machine at a given time. It is a system-wide table, not per app.

## Desired state, reconciled

The naive design is a button that flips a flag. That falls apart as soon as something else touches the same setting: another app calls `pmset`, the user flips a switch in System Settings, or the power source changes the rule.

Deep Sleep stores what the user asked for, compares it with what is actually in effect at a regular interval, and corrects only what it owns. The reconciliation is deliberately narrow: it does not fight every `pmset` key, only the ones it sets. It also records external blockers, so when something else is holding sleep off, the app can point at the process responsible.

## One admin prompt, then a helper

Some operations need root: setting `disablesleep` so a closed lid does not sleep the Mac, and controlling fans. Asking for the password on every action would be miserable, so the app installs a launchd helper once, with a single admin prompt.

The helper listens on a Unix socket with mode 0600, owned by the logged-in user. Every connection checks the peer uid with `getpeereid`. The helper accepts a fixed command set and whitelisted `pmset` keys whose values must be pure numbers; it never runs shell strings from the outside. The helper updates itself in place through an edDSA-verified update path rather than being replaced by the app directly.

## Only remove what you created

A wake schedule is a global system entry, so cancelling should not wipe the table. Deep Sleep removes only the entries it created. A wake-up the user scheduled before installing the app stays where it is.

## An MCP server in a menu bar app

Version 2.0 ships `deepsleep-mcp`, a stdio JSON-RPC server with 288 tools that map to the app's actions: hold and release, schedules, automation rules, server mode, fan control, alerts, developer tools, certificates, DDNS and more. It forwards calls to the running app over the local socket. Actions that need a click, Touch ID or an admin password do not run silently; they return the page you need to open.

Why does a sleep manager need that? Because an AI coding agent running a long build already knows when the machine has to stay awake. Letting it call `hold` is a better answer than telling the user to disable sleep for the afternoon.

## What it costs

- macOS 26 or later.
- Not on the App Store. The app is ad-hoc signed, so the first launch needs System Settings > Privacy & Security > Open Anyway.
- Fan control reads the IOHID temperature channel through the privileged helper. At 90°C every fan is forced to maximum regardless of your settings.

If you try it, tell me what is missing. It is free and MIT licensed: https://github.com/Mofan2020/DeepSleep
