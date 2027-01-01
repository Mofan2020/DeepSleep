# README 检查

2027-01-01 对 `README.md`、`README.zh-CN.md` 逐项过了一遍。

## 已经具备

- 英文 README 23.9 KB，中文 README 38 KB，两边同步。
- 徽章：Platform、Swift、License、Release、Downloads，2027-01-01 补了 Stars 徽章与 Tweet this 按钮。
- 顶部的图标与一句话定位。
- Quick Start 一条命令：`brew install mofan2020/tap/deepsleep`。
- CLI 标志表、URL scheme、Toolbox 表、MCP 服务、AI Keep-Alive、权限模型、Build 步骤、项目结构、文档索引。
- 结尾的 Star History 折线图（2027-01-01 补）。

## 缺的（按优先级）

1. 界面截图。README 里至今没有一张真实界面图，访问者在 20 秒内看不到产品长什么样。需要 4 到 5 张。
2. 一张 15 秒左右的 GIF 演示：菜单栏点开、保持清醒、定时唤醒。放顶部定位下面。
3. 1200x630 的 banner 图，同时用作 GitHub 的 social preview。目前仓库没有 social preview 图。
4. 一个「什么时候不适合用」的小节（可选）。写清 macOS 26+、非 App Store 这两条硬门槛，比让用户下载后才发现要好。

## 截图清单

| 文件名 | 内容 | 放哪 |
| --- | --- | --- |
| `docs/images/overview.png` | 主窗口 Overview，卡片布局 | Highlights 下面 |
| `docs/images/schedule.png` | 定时睡眠与唤醒设置 | 同上 |
| `docs/images/automation.png` | 自动化规则列表，带一条已启用的规则 | 同上 |
| `docs/images/developer-tools.png` | 开发者工具页签（软件包或网站） | Toolbox 表下面 |
| `docs/images/mcp.png` | MCP 服务页面，几个已接入的 agent | MCP 服务一节 |

- 用深色模式拍，跟图标色调一致。
- Retina 截，宽度 1600 以上，PNG 用 `sips -s format jpeg -s formatOptions 82` 压到 300 KB 以内再进仓库。
- 每张图用 `<img src="./docs/images/overview.png" width="720" alt="...">` 固定在 720 宽，避免 Retina 图把页面撑爆。
- GIF 控制在 8 MB 以内，`docs/images/demo.gif`。

## Banner / Social Preview

尺寸 1200x630，深色底、图标在左、一句话价值主张在右：

> Deep Sleep: native macOS sleep and power manager

存成 `.github/social-preview.png`，在仓库 Settings > General > Social preview 上传（这个只能网页操作，API 不支持）。README 顶部也能用它当 banner。

## 可选：对比段落

如果要写，只写事实，不评价竞品：

| | Deep Sleep | KeepingYouAwake | Amphetamine | caffeinate |
| --- | --- | --- | --- | --- |
| 形态 | 菜单栏应用 | 菜单栏应用 | 菜单栏 + App Store | 命令行 |
| 价格 | 免费 MIT | 免费 MIT | 免费（开源 GPL-3.0） | 系统自带 |
| 保持清醒 | 有 | 有 | 有 | 有 |
| 定时唤醒 | 有 | 无 | 部分（触发条件） | 无 GUI |
| 风扇 / 温度 | 有 | 无 | 无 | 无 |
| 自动化规则 | 有 | 无 | 有触发条件 | 无 |
| MCP 服务 | 有 | 无 | 无 | 无 |
| 最低系统 | macOS 26+ | 较老系统 | 较老系统 | 全部 |

Amphetamine 的行如果拿不准，只写「保持清醒、触发条件、App Store 免费」，别的留空。不要把这张表当卖点压别人，它只是帮访问者判断自己该用哪个。
