# Deep Sleep

> **A native macOS sleep and power manager, written in Swift.** Keep the system awake, schedule sleep and wake, lock the lid, manage `pmset` settings, monitor CPU/RAM/temperature, and edit `/etc/hosts` — all from a single menubar app.

<p align="center">
  <img src="./docs/images/icon.png" width="128" alt="Deep Sleep icon">
</p>

macOS has never had a real answer to: *"I want my Mac to stay awake until this download finishes, sleep at 2am, and wake me up at 7:30."* `pmset` works, but its CLI is hostile. `caffeinate` does half the job. Deep Sleep owns the whole shape of sleep, wake, and power — and it stays out of your way the rest of the time.

![Platform](https://img.shields.io/badge/Platform-macOS%2026%2B-blue.svg)
![Swift](https://img.shields.io/badge/Swift-5.9-orange.svg)
![License](https://img.shields.io/badge/License-MIT-yellow.svg)
![Release](https://img.shields.io/github/v/release/Mofan2020/DeepSleep)
![Downloads](https://img.shields.io/github/downloads/Mofan2020/DeepSleep/total)
![Stars](https://img.shields.io/github/stars/Mofan2020/DeepSleep)

[中文文档](./README.zh-CN.md) · [Releases](https://github.com/Mofan2020/DeepSleep/releases) · [Tweet this project](https://twitter.com/intent/tweet?text=Deep%20Sleep%3A%20a%20native%20macOS%20sleep%20and%20power%20manager%20in%20Swift&url=https%3A%2F%2Fgithub.com%2FMofan2020%2FDeepSleep)

- **Bundle ID**: `com.skyc8266.deepsleep`
- **App name**: Deep Sleep
- **Minimum system**: macOS 26.0
- **Language / framework**: Swift 5, SwiftUI + AppKit, IOKit, LocalAuthentication
- **当前版本**：2.0.1

## Highlights

- **Keep awake** — block idle sleep, keep the display lit, prevent system sleep (lid closed too).
- **Scheduled sleep & wake** — countdown sleep and scheduled wake, executed by the system power service. Schedule several one-off wake-ups or a repeating weekly one; cancelling removes only the entry Deep Sleep created.
- **Server mode** — keep the system awake forever, auto-lock the screen every N minutes.
- **Automation rules** — combine time windows, power source, running app, frontmost app, low battery, Low Power Mode, external display and high CPU load into persistent rules evaluated every 5 seconds. Actions can stack keep-awake states, email alerts, a smart scheduling pass, and one-time actions such as system notifications, sleep now, running a scheduled command, starting or stopping a developer tool service, and opening a URL or app path.
- **Diagnostics & Repair** — lives in the Maintenance group and combines device diagnostics (hardware, system and configuration checks) with developer tool diagnostics (permissions, packages, service configuration, ports, site certificates and hosts sync), with per-item confirmation before repairs.
- **Full control** — install a privileged helper once, never re-enter your password. It writes `pmset -a disablesleep 1` if you want it to actually stick.
- **Siri, Shortcuts, Focus, Control Center** — `App Intents` exposes every action; full phrases via `deepsleep --automation`.
- **`deepsleep://` URL scheme** — call any action from shell scripts, AppleScript, or Automator.
- **Quick Quit** — bind a global hotkey (default ⌥⇧⌘H) to force-kill selected apps and their entire process tree.
- **Toolbox** — every tool lives on one page; pin the ones you use most to the top.
- **Overview** — drag, hide, and reorder feature cards (keep-awake, system monitor, schedule, server mode, automation, temperature & fans, developer services, Mini Uptime, environment, recent events); restore the default layout in one click.
- **Audio control (experimental)** — set the volume of individual apps without touching the system master volume. Off by default; turn it on in the toolbox. The list shows one row per app; an app with several processes is listed as `App Name/Process Name` (e.g. `SkycMedia/GPU`). DeepSleep's own processes are neither listed nor adjustable.
- **AI keep-alive** — send a tiny request to a subscription AI service at set times each day, so its rolling usage window keeps moving.
- **External activity** — see who else is blocking sleep or changing power settings (`--blockers`, `--changes`, `--rivals`).
- **Activity** — External Activity, Service Logs and App Logs live on one Activity page with three tabs.
- **System monitor** — CPU/RAM overload alerts, single-process RSS threshold, and live CPU temperature with an adjustable alert threshold (40–105°C). A temperature alert notifies you; it never freezes or kills a process.
- **Temperature monitoring** — live readings from the SoC, battery, and storage sensors. Reads the IOHID private temperature channel through the privileged helper, so the app and the 90°C fan fallback always agree on the numbers.
- **Fan control** — hand the fans back to the system, pin them to a fixed RPM, or map temperature to RPM with a rule of your own (target fan, low temperature, high temperature). Fixed and rule modes need the privileged helper and an accepted disclaimer. At 90°C every fan is forced to maximum regardless of your settings.
- **Custom alert rules** — your own thresholds on CPU load, memory use, per-process memory, CPU temperature, or disk usage, with a hold time before each one fires.
- **Prevent external disk sleep** — keeps attached disks out of their low-power idle state so transfers don't stall. Optional, in Power settings.
- **Menubar resident** — left-click opens main window, right-click opens quick settings, hides Dock icon when no windows are open.
- **Auto-update** — Sparkle-style with edDSA verification; the privileged helper updates itself in place.

## Requirements

- macOS 26.0 or later
- Touch ID recommended (for `Full Control` install)

## Install

```sh
brew install mofan2020/tap/deepsleep
```

Or download `DeepSleep.zip` from [Releases](https://github.com/Mofan2020/DeepSleep/releases), unzip, and drag `Deep Sleep.app` into `/Applications`.

The app is ad-hoc signed. If Gatekeeper blocks it on first launch, go to **System Settings → Privacy & Security** and click **Open Anyway**.

To build from source, see the [Build](#build) section.

## CLI

```sh
open -a "Deep Sleep" --args --hold idle-system,display
open -a "Deep Sleep" --args --release
open -a "Deep Sleep" --args --status
```

| Flag | Purpose |
| --- | --- |
| `--hold <kinds>` | Comma-separated: `idle-system` / `display` / `system` / `disk-idle` (aliases: `idle`, `screen`, `lid`, `all`) |
| `--release` | Release all holds |
| `--status` | Print current state with `powerWatcher=`, `audits=`, and other diagnostic fields |
| `--wait <seconds>` | Used with `--status` to verify reconciliation frequency |
| `--enable-full-control` | One-shot admin auth to install the privileged helper |
| `--disable-full-control` | Uninstall the privileged helper and restore system state |
| `--window-self-test` | Self-test the window display and Dock icon policy (close → hide Dock → reopen → restore) |
| `--blockers` | List all processes currently blocking sleep |
| `--changes` | List detected `pmset` changes (self vs. external) |
| `--rivals` | List other apps that may modify power settings |
| `--helper-version` | Show privileged helper version state |
| `--helper-update` | Manually check and update the helper |
| `--update-check` | Check for app updates immediately |
| `--update-script` | Print the updater script (does not execute) |
| `--quick-quit` | Trigger Quick Quit immediately |
| `--dry-run` | Used with `--quick-quit`: list targets but do not kill |
| `--automation` | Print Siri phrases and `deepsleep://` commands |
| `--hotkey-status` | Print the Quick Quit hotkey registration status (for "the key does nothing" issues) |
| `--autostart` | Mark this launch as LaunchAgent-driven (no window focus) |
| `--server-mode <0\|1>` | Enable or disable server mode |
| `--audio` | Print audio control state (switch + per-app volume) |
| `--audio on\|off` | Enable or disable per-app volume control |
| `--audio set <app> <volume>` | Set one app's volume (0–1, or 0–100 as a percentage) |
| `--nice <pid> <value>` | Set process nice value (system processes are rejected by the helper) |
| `--hosts <sub>` | Hosts editor: `list` / `read` / `write <file>` / `allow [uids=...] [names=...]` |
| `--quarantine <sub>` | Quarantine: `scan <dir>` / `clear <dir>` |

> `--hold` and `--release` act on the instance that was launched. macOS is single-instance — passing args to an already-running instance has no effect. For persistent control, use the URL scheme or automation rules.

### `deepsleep` command-line tool

A standalone CLI ships inside the app at `Contents/MacOS/deepsleep`. It talks to the running app over the control socket and covers every control method exposed to MCP.

```sh
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" status
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" blockers
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" --json blockers
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" methods log
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" describe log_read
"/Applications/Deep Sleep.app/Contents/MacOS/deepsleep" call log_read --count 20
```

Global options: `--json` prints machine-readable JSON, `--app <path>` picks another app bundle, `--timeout <seconds>` sets the socket timeout, and `--no-launch` fails instead of launching the app when it is not running. Run `deepsleep help` for the command list.

### `deepsleep://` URL Scheme

```sh
open "deepsleep://hold?kind=idle-system,display&minutes=60"
open "deepsleep://release"
open "deepsleep://quick-quit?dry-run=1"
```

URLs are always routed to the running instance, so they are the right tool for repeated calls. AppleScript: `open location "deepsleep://release"`. Automator: use the "Open URL" action.

See [`docs/architecture.md`](docs/architecture.md) for the full URL command list.

## Toolbox

Every tool sits on one page. The sidebar has a single **Toolbox** entry; each tool is a card. Click a card to open it, click the pin to keep that card at the top, and **Reset order** puts everything back.
Pinned tools sit in their own group at the top; the rest are grouped by type: System Tools, Network & Monitoring, Optimization & Diagnostics, and AI & Automation.

| Card | What it does |
| --- | --- |
| Process priority (`nice`) | View and change the `nice` value of any non-system process. |
| Hosts editor | Read and write `/etc/hosts`, manage who is allowed to change it. |
| Quarantine manager | Scan a directory and clear the `com.apple.quarantine` attribute from its files. |
| AI keep-alive | Send a tiny request to a subscription AI service at set times each day. |
| Image upscaler | Enlarge one image or a whole batch 2–4×: neural super-resolution, Lanczos, bicubic, or nearest neighbour. A queue picks how many run at once. |
| Permissions (`chmod`) | Work out a permission value, see it as octal and symbolic form, write it to a file or folder, and undo any step. |
| Code signing & Signature Management | Check an app's or executable's signature (validity, identifier, team, certificates, entitlements), or re-sign it with a certificate from the keychain. Signature Management also shows each signing identity's certificate subject, issuer, serial number, validity dates, public key, usage and fingerprints so you can avoid picking the wrong identity. |
| lsof query | Find which process holds a port or file — by port, PID, or path. |
| Shell config | Edit `.zshrc` and friends, with a backup and a syntax check before saving. |
| Wake-on-LAN | Scan the local network and send a magic packet to the devices you pick. |
| DDNS | Store a DNS provider API key (Cloudflare / Alibaba Cloud DNS / DNSPod / Tencent Cloud DNSPod / DigitalOcean / Porkbun / GoDaddy / NameSilo / deSEC / dynv6 / ClouDNS / Vercel / NS1 Connect / Gcore / Spaceship; Keychain only), list existing DNS records, and configure rules that fetch this Mac's public IPv4 / IPv6 and create or update the chosen domain's A / AAAA records. |
| Certificate Center | Create a self-signed CA in one click and add it to system trust, then issue email, document, code and SSL/TLS certificates with it. Set the subject, validity and renewal timing yourself and let renewal run automatically. Every CA and certificate has a detailed view (subject, issuer, serial number, validity, signature algorithm, public key, usages, SANs and fingerprints), and the overview counts expired and soon-to-expire items. Export a CA or certificate as a single ZIP with its private key, CA and (for issued certificates) the certificate itself, or a full backup, and import an existing self-signed CA to keep managing it. |
| TrustMe | Add Deep Sleep's signing certificates to system trust; all credentials live in a single keychain item (legacy per-service items are merged in automatically during authorization). Opening the page checks certificate trust, actually reads the keychain contents to confirm Deep Sleep has access, and checks all system permissions (system audio capture, screen & system audio recording, Full Disk Access, Photos library add, microphone, camera, Accessibility, Input Monitoring, and Desktop / Documents / Downloads). When something cannot be read or is not authorized, click “Start Authorization” at the top to complete all keychain reads and system permission requests in one go, with per-item results and shortcuts to the matching System Settings pages for manual grants. |
| Photo Manager | Watch multiple folders at once (including subfolders, with folders added or removed at any time); new photos and videos are silently imported into the default system Photos library, without keeping the folder structure. Files already present when watching starts are skipped. Successfully imported files are moved to the Trash by default (turn the switch off to keep them), and the import history is paginated at 20 records per page. Shows a data-loss warning and disclaimer before watching. |
| Developer Tools | A built-in package manager that downloads, installs and manages local development tools without Homebrew: PostgreSQL, MySQL, Mailpit, llama.cpp, MLX, Nginx, Caddy, Apache, Cloudflare Tunnel, frp, PHP, Node.js, Go, .NET, Python, Redis and dnsmasq, plus CLI tools such as Deno, Bun, pnpm, GitHub CLI, ripgrep, fd, bat, zoxide and fzf, 32 packages with 272 versions in total; every package and every version offers a source build option. PHP prebuilt packages include the sodium extension; PHP source builds let you pick 25 extensions (sodium, openssl, curl, mbstring, pdo_mysql, pdo_pgsql, pgsql, mysqli, sqlite3, pdo_sqlite, fileinfo, bcmath, exif, ftp, pcntl, sockets, gd, zip, intl, soap, calendar, shmop, sysvmsg, sysvsem, sysvshm), and extensions outside the list can be entered by name under custom build arguments. Downloads use SuperDownloadManager (SDM) multi-threaded downloading when its daemon is available and fall back to the built-in downloader after two failures. acme.sh is included as a CLI tool. Pick a prebuilt package, a China mirror or a source build (source build requirements are listed before installing and marked installed, missing or downloaded automatically); after clicking Install the recommended route and all other routes are shown so you can choose one, and failures fall back to the next route. Packages can be filtered by Web Server, Tunneling, Programming Languages, Mail, DNS and Database (plus Local Models); active downloads and installations can be cancelled from the package row, with unfinished temporary files removed. Start, stop and restart services, force-quit an occupying process from the port-in-use error (confirmation first, then a normal quit request, forced after 5 seconds if still running, with a progress bar), edit structured configuration or the generated files, read logs (or open the log file in the system Console app for live updates); the sidebar has a single Developer Tools entry whose page switches between Packages, Services, Sites, Service Logs, Runtime, Deploy, Tunneling, Databases and Data & Directories with tabs at the top (the old Ports & Processes page is gone, use the toolbox's lsof or the Services page; the old Diagnostics tab moved to Diagnostics & Repair in the Maintenance group), uninstalling a package asks for confirmation first, and the source build dialog scrolls and accepts custom build arguments; the gear on the Packages page opens Developer Tools settings; the version list is discovered from upstream (GitHub Releases, official indexes and download pages) and combined into the catalog automatically every 24 hours (auto-refresh can be turned off in settings, and the catalog can be refreshed by hand on the Packages page); configure local websites (static, PHP with a chosen PHP version, reverse proxy or redirect) with a web server, domain, HTTP/HTTPS ports, certificates from the certificate center or auto-issued by a chosen CA, CORS rules, rewrite rules selected from built-in rule files (Default PHP, WordPress, Discuz!, ThinkPHP, Laravel and more), a choice for nginx between helper-forwarded 80/443 and direct listening on 80/443 via the privileged helper, and a manual raw-config mode, and browse the site directory to edit text files, create, import, rename and delete items; manage MySQL and PostgreSQL in the browser with Adminer; change the root / postgres password and reveal it with Touch ID or login-password confirmation (stored only in the macOS Keychain), and create, grant, edit or delete MySQL users and privileges (also biometric-confirmed); running services (databases, PHP, Mailpit, Web servers, Adminer and others) are restored to their pre-quit running or stopped state when Deep Sleep launches again; and forward ports 80/443 through the privileged helper. |
| Backup | Choose what to include: app settings, app data, Certificate Center (including a private-key backup), Developer Tools config, website files, database data, and installed packages. Supports manual backups, daily or weekly schedules, automatic cleanup by retention count, and exporting/importing backup ZIPs with restore. PostgreSQL, MySQL, and Redis services running during database backup or restore are paused and restarted; Developer Tools services are stopped before restoring their files. |

## MCP Service

Deep Sleep ships an MCP server (`deepsleep-mcp`, inside `Contents/MacOS/`). The **MCP Service** page in the sidebar's Tools group connects it to 12 common AI agents in one click: Hermes Agent, OpenClaw, Claude Code, Claude Desktop, Cursor, Windsurf, Codex CLI, Gemini CLI, VS Code, Cline, Zed and opencode.

| What | How it works |
| --- | --- |
| One-click setup | The page lists each agent's config path and connection status. **Connect** merges a `deepsleep` entry into its MCP config and keeps existing content; **Remove** deletes only that entry. |
| Manual setup | Every agent has a button that copies its config snippet, and the page ends with a generic `mcpServers` JSON snippet for any MCP-capable client. |
| What it can do | The tools cover every action in the Deep Sleep UI: stay awake, power and schedules, automation rules, server mode, cooling and fan control, alert rules, system monitoring, quick quit, external activity, hang detection, audio control, process priority, Hosts, Quarantine, AI keep-alive, developer tools (packages, services, sites, databases, deploy, tunneling), certificate center, signature management, TrustMe, DDNS, Mini Uptime, network tools, image upscaling, plist editor, shell config, diagnostics & repair, wake-on-LAN, smart process scheduling, photo manager, logs, updates, backups and uninstall. |
| How it runs | Agents launch `deepsleep-mcp` over stdio and it forwards calls to the running Deep Sleep app, starting it automatically if needed. Actions that need a click, an admin password or Touch ID in the app are not performed silently; they return a message saying which page to use. |

## AI Keep-Alive

Subscription AI services (Claude, Codex, Gemini, DeepSeek and the like) usually run a rolling usage window that starts from your last request. Leave one idle and the window resets.

AI Keep-Alive sends a tiny request to a service you pick, at fixed times each day, so the window keeps moving.

Pick the times of day you want, and the weekdays it runs on. Times are local, to the minute.

Each task needs:

| Field | What to fill in |
| --- | --- |
| Service address | The base URL, e.g. `https://api.anthropic.com`. A trailing `/v1` is optional. |
| Request format | `OpenAI` (Bearer token, `/v1/chat/completions`) or `Anthropic` (`x-api-key`, `/v1/messages`). |
| Model | Any model the service accepts. **Refresh model list** pulls the names from the service; you can also type one by hand. |
| API Key | Stored in the macOS Keychain. Never written into preferences, never printed in the log. |
| Send times | One or more times of day. Default 09:00 and 14:00. |
| Run days | Which weekdays it runs on. Default Monday to Friday. |
| Request content | The text to send. Default asks the model to reply with `ping`. **Restore default template** puts it back. |

Worth knowing:

- Each request asks for one token of output, so the cost is minimal, but it still lands in that service's usage statistics.
- How the rolling window resets is the service's call. Deep Sleep sends on schedule; whether that keeps the window alive follows the service's own rules.
- Days you did not pick get no request, so those windows reset on their own.
- If Deep Sleep was closed when a time came around, that time is skipped. The next one is a fresh start.
- Keep-alive stops when Deep Sleep quits.

## Privileged Helper & Security

Truly persistent sleep control requires root. Deep Sleep uses a one-shot install + long-lived helper to avoid password prompts on every action.

1. Click **Enable Full Control** in the app — system shows one admin auth (Touch ID on supported Macs).
2. The helper binary is written to `/Library/PrivilegedHelperTools/`, and a launchd LaunchDaemon registers it.
3. Subsequent elevated operations need only local Touch ID / login confirmation; the request goes through a UNIX socket to the helper.

Helper-side protections:

- Socket at `/var/run/com.skyc8266.deepsleep.sock`, owned by the logged-in user, mode `0600`.
- Each connection validates peer uid via `getpeereid()`; non-logged-in users are rejected.
- Writable `pmset` keys are whitelisted; values must be pure numbers.
- Only a fixed set of commands is accepted; no shell strings from external input are executed.
- Must run as root, otherwise exits immediately.

## Build

Requires Xcode 26+ (with macOS 26 SDK) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen

cd DeepSleep
xcodegen generate                     # generate DeepSleep.xcodeproj from project.yml

xcodebuild -project DeepSleep.xcodeproj -scheme DeepSleep \
           -configuration Release -derivedDataPath build build

open "build/Build/Products/Release/Deep Sleep.app"
```

The build automatically embeds `deepsleep-helper` into `Deep Sleep.app/Contents/Library/PrivilegedHelperTools/`. `project.yml` configures ad-hoc signing, so the binary runs locally without further setup.

## Project Structure

```
DeepSleep/
├── project.yml                     XcodeGen project definition
├── Shared/                         Code shared by both targets
│   ├── HelperProtocol.swift        Command / response / constants
│   ├── UnixSocket.swift            UNIX socket wrapper (length-prefixed framing)
│   ├── PMSetOutput.swift           `pmset -g` parsing (shared by app and helper)
│   ├── Version.swift               Version parsing & comparison
│   ├── ProcessInventory.swift      Process enumeration & process tree (for Quick Quit)
│   ├── ProcessSnapshot.swift       Process stats snapshot (RSS / CPU% / start time)
│   ├── ProcessStats.swift          Shared codec for process snapshots
│   ├── ProcessGuard.swift          Hard-kill protection list and "who to kill" arbitration
│   └── TerminationReport.swift     Hard-kill result structure and codec
├── DeepSleep/                      Main app
│   ├── DeepSleepApp.swift          App entry (main window scene)
│   ├── AppDelegate.swift           Lifecycle + CLI + URL entry
│   ├── Windows/                    MenuBarController, WindowCoordinator
│   ├── Core/                       SleepController, PowerWatcher, UpdateManager, etc.
│   ├── Intents/                    DeepSleepIntents (Siri / Shortcuts / Focus)
│   ├── Privileged/                 HelperClient, HelperInstaller
│   ├── Auth/BiometricAuth.swift    Touch ID wrapper
│   ├── Views/                      SwiftUI views
│   └── Resources/                  Info.plist, install-helper.sh, uninstall-helper.sh
└── DeepSleepHelper/                Privileged helper daemon
    ├── main.swift                  Helper entry
    └── SelfUpdate.swift            Helper self-replacement (highest-permission path)
```

`scripts/` contains: `build-release.sh`, `check-docs.py`, `test-check-docs.py`, `helper-probe.py`, `probe-unknown-command.py`, `make-icon.py`, plus regression / end-to-end tests.

## Documentation

Before changing code, read [`docs/`](docs/README.md). It explains *why things are the way they are* and *what to watch out for when changing them* — neither is obvious from the code alone.

| Document | Content |
| --- | --- |
| [`docs/README.md`](docs/README.md) | Index, five-minute setup, doc-freshness mechanism, hard conventions |
| [`docs/architecture.md`](docs/architecture.md) | Architecture & operation: permission model, three-layer protection, reconciliation scope, two update paths |
| [`docs/maintenance.md`](docs/maintenance.md) | How to make common changes, how to verify, debug tools |
| [`docs/release.md`](docs/release.md) | Release process and checklist |
| [`docs/gotchas.md`](docs/gotchas.md) | Pitfalls already hit — read before simplifying any code |
| [`docs/notes.md`](docs/notes.md) | Dev notes: real-test evidence, un-tested items and why, design decisions |

Documentation/code sync is enforced by a script. After changes:

```sh
python3 scripts/check-docs.py
```

It compares the CLI flag table, protocol command table, URL command table, Siri phrases, protection list, version numbers, and file references.

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=Mofan2020/DeepSleep&type=Date)](https://star-history.com/#Mofan2020/DeepSleep&Date)

## License

MIT. See [LICENSE](LICENSE). Copyright © 2026 Skyc8266.
