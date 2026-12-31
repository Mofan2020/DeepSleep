#!/usr/bin/env python3
"""负向测试：把文档/代码故意改坏，确认 `scripts/check-docs.py` 真的会拦下来。

存在的理由（项目的一条原则）：**不能被否定的校验等于没有校验**。
一个永远打印「✓ 一致」的检查脚本，比没有检查更危险 ——
它会让人以为文档是同步的，从而不再人工过一眼。

做法：把仓库复制到临时目录，在副本上逐条制造「文档与代码不一致」，
每次都要求 check-docs.py 以非 0 退出并打印出对应的差异；最后再跑一次
未改动的副本，要求退出码为 0（证明没有假阳性）。

用法：
    python3 scripts/test-check-docs.py

输出沿用项目里其它测试的格式：`[通过]` / `[失败]` + 末尾 `测试结论: ...`。
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# 每条用例：说明 / 文件 / 原文 / 改成 / 期望出现在输出里的关键词
CASES = [
    ("保护名单：文档里漏掉一个进程名",
     "docs/architecture.md",
     "`dock`、`finder`、`systemuiserver`", "`dock`、`systemuiserver`",
     "finder"),

    ("保护名单：文档里多写一个不存在的进程名",
     "docs/architecture.md",
     "`launchd`、`kernel_task`、`watchdogd`",
     "`launchd`、`kernel_task`、`watchdogd`、`not-a-real-process`",
     "not-a-real-process"),

    ("URL 命令：文档里的命令名与代码不一致",
     "docs/architecture.md",
     "| `quick-quit` |", "| `quick-quit-typo` |",
     "quick-quit"),

    ("Siri 短语：目录里改掉一句短语",
     "DeepSleep/Intents/DeepSleepAppShortcuts.swift",
     '"用 {应用名} 快速退出"', '"用 {应用名} 赶紧退出"',
     "短语不一致"),

    ("Siri 短语：只改了编译期那份的标题",
     "DeepSleep/Intents/DeepSleepAppShortcuts.swift",
     'shortTitle: "允许睡眠",', 'shortTitle: "允许睡眠（改了）",',
     "允许睡眠（改了）"),

    ("CLI 参数：README 的参数表里删掉一行",
     "README.zh-CN.md",
     "| `--hotkey-status` | 打印快速退出快捷键的注册状态（排查「按了没反应」） |\n",
     "",
     "--hotkey-status"),

    ("版本号：README 与 project.yml 不一致",
     "README.md",
     "- **当前版本**：", "- **当前版本**：0.0.1  <!-- ",
     "版本号不一致"),

    # 用的是一条**日志**文案：界面上那句已经换成 L10n.f 的模板，
    # 这里要的是一个还带真实插值的行（日志刻意不参与翻译，所以一直有）。
    ("转义插值：界面文案里多写一个反斜杠",
     "DeepSleep/Views/QuarantineView.swift",
     r'"扫描 quarantine 完成：\(result.count) 个文件"',
     r'"扫描 quarantine 完成：\\(result.count) 个文件"',
     "转义"),

    ("协议命令：文档里的命令名与枚举不一致",
     "docs/architecture.md",
     "| `terminateProcesses` |", "| `terminateProcessesX` |",
     "terminateProcesses"),

    ("文件引用：文档里引用一个不存在的文件",
     "docs/maintenance.md",
     "`scripts/test-process-guard.swift`",
     "`scripts/test-does-not-exist.swift`",
     "test-does-not-exist.swift"),

    ("标题被改名：检查依据的节标题不在了",
     "docs/architecture.md",
     "### URL 命令一览", "### URL 命令（改过标题）",
     "找不到"),

    ("文案：README 里混进 AI 味短语",
     "README.zh-CN.md",
     "## 已知限制",
     "## 已知限制\n\n值得注意的是，此外，这个功能不仅仅是修补。\n",
     "AI 味短语"),

    ("文案：README 里靠长破折号撑句子",
     "README.zh-CN.md",
     "## 已知限制",
     "## 已知限制\n\n甲——乙——丙——丁\n",
     "长破折号"),

    # 英文侧的检查：中文词表对英文 README 一点用都没有，
    # 这两条锁住「英文 README 也在被检查」这件事。
    ("文案：英文 README 里混进 AI 味短语",
     "README.md",
     "## Highlights",
     "## Highlights\n\nMoreover, this is not just a utility, it is a testament to craft.\n",
     "AI 味短语"),

    ("文案：英文 README 里出现 not X, but Y 对偶句",
     "README.md",
     "## Highlights",
     "## Highlights\n\nIt is not a sleep timer, but a power manager.\n",
     "对偶句"),

    # 发布 workflow 的三条。硬规则是 runner 只发 pre-release，
    # 实测确认之后才手动翻正式版 —— 这三条锁住那条规则不被改掉。
    #
    # **这两条跟着 workflow 的写法变过。** release-notes.md 现在是累积
    # 文件（新版在最上面），workflow 用 awk 截出本版那一段写到
    # /tmp/release-body.md，body_path 指那个临时文件。所以「覆写
    # release-notes.md」那种破坏方式已经不存在了，真正的风险变成
    # 「直接把累积文件当 body」和「body_path 指向不存在的文件」。
    ("发布 workflow：把 prerelease 改成 false（绕过实测）",
     ".github/workflows/release.yml",
     "prerelease: true", "prerelease: false",
     "prerelease"),

    ("发布 workflow：直接把累积的 release-notes.md 当 body",
     ".github/workflows/release.yml",
     "          body_path: /tmp/release-body.md",
     "          body_path: release-notes.md",
     "累积"),

    ("发布 workflow：body_path 指向不存在的文件",
     ".github/workflows/release.yml",
     "body_path: /tmp/release-body.md", "body_path: no-such-notes.md",
     "body_path"),

    # 版本号：两份 README 都要对上。中文那份以前没人管，停在 1.11.2
    # 没人发现。
    #
    # 替换目标**不能写死**：写死的话每次升版本这条用例就自己失效，
    # 失效的样子是「用例自己报错」，很容易被当成测试坏了而绕过去。
    # 下面用占位符，实际值从 project.yml 现读。
    ("版本号：中文 README 写的版本跟 project.yml 不一致",
     "README.zh-CN.md",
     "__CURRENT_VERSION__", "__OTHER_VERSION__",
     "版本号"),
]


def _current_version():
    """从 project.yml 读当前版本号。"""
    path = os.path.join(ROOT, "project.yml")
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            if "MARKETING_VERSION" in line:
                return line.split('"')[1]
    return ""


def _resolve_version_cases(cases):
    """把版本号用例里的占位符换成实际值。

    目标版本用一个明显不可能的号（0.0.1），只要它跟 project.yml 里的
    值不同就能触发不一致检查，不依赖仓库里其它版本号是什么。
    """
    current = _current_version()
    resolved = []
    for description, path, old, new, keyword in cases:
        if old == "__CURRENT_VERSION__":
            old = f"**当前版本**：{current}"
            new = "**当前版本**：0.0.1"
        resolved.append((description, path, old, new, keyword))
    return resolved


CASES = _resolve_version_cases(CASES)


# 复制仓库时要排除的东西，**只在仓库根目录判定**。
#
# 为什么不用 `ignore_patterns("build-*")`：那个函数拿 fnmatch 对所有层级的
# 名字做匹配，`build-*` 会连 `scripts/build-release.sh` 一起排掉 ——
# 副本里少了这个脚本，`check-docs.py` 的文件引用检查就会报「引用了
# 不存在的文件」，看起来像文档错了，其实是复制时漏了。
#
# 并行开发时每个人自己的 derivedDataPath（build-eng-xxx / build-main）
# 各有几百 M，必须排除，否则又慢又容易在删除时撞上
# 「Directory not empty」——副本里的 .app 可能还在被别的进程写。
ROOT_IGNORED_NAMES = (".git", ".hermes", "release")
ROOT_IGNORED_PREFIXES = ("build",)          # build、build-eng-xxx、build-main …
ROOT_IGNORED_SUFFIXES = (".xcodeproj",)


def _ignore(directory, names):
    if os.path.abspath(directory) != os.path.abspath(ROOT):
        return set()
    return {
        name for name in names
        if name in ROOT_IGNORED_NAMES
        or name.startswith(ROOT_IGNORED_PREFIXES)
        or name.endswith(ROOT_IGNORED_SUFFIXES)
    }


def prepare(work):
    if os.path.exists(work):
        shutil.rmtree(work, ignore_errors=True)
    shutil.copytree(ROOT, work, ignore=_ignore)


def run_checker(work):
    result = subprocess.run(
        [sys.executable, "scripts/check-docs.py"], cwd=work,
        capture_output=True, text=True)
    return result.returncode, result.stdout + result.stderr


def _extract_release_body_awk(work):
    """把 release workflow 里那段 awk 原样抠出来。

    抠出来而不是重抄一份：重抄的那份会跟 workflow 漂移，workflow 坏了
    测试照样绿 —— 这正是这个 bug 当初能溜过去的原因（CI 把 body 打到
    日志里，没人看；所有检查都绿）。

    匹配时不认具体写法（`-v ver=` 还是别的变量名、程序体长什么样），
    只认「一段 awk，输入 release-notes.md」。写法变了也要拿新写法去跑一遍，
    而不是报「没找到」—— 后者虽然也是失败，但没告诉对方真正发生了什么。
    """
    path = os.path.join(work, ".github/workflows/release.yml")
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    # 程序体里不能出现单引号（awk 程序本身用单引号包起来），这样 `'…' release-notes.md`
    # 只可能落在真正读 release-notes.md 的那段 awk 上 —— 用 DOTALL 的 .*? 会从
    # workflow 里更早出现的别的 awk（比如 nightly 版本号步骤的 `awk -v id=`）一路
    # 跨到这一步，把整段 shell 都当成程序体。
    match = re.search(r"awk\s+(?:-v\s+\w+=\"[^\"]*\"\s+)*'([^']*)'\s*release-notes\.md",
                      text)
    if not match:
        return None
    return match.group(1)


def _awk_variable_names(work):
    """workflow 里那段 awk 用了哪些 -v 变量（取第一个当版本变量）。"""
    path = os.path.join(work, ".github/workflows/release.yml")
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    block = re.search(r"awk\s+((?:-v\s+\w+=\"[^\"]*\"\s+)*)'[^']*'\s*release-notes\.md", text)
    if block:
        match = re.search(r"-v\s+(\w+)=", block.group(1))
        if match:
            return match.group(1)
    match = re.search(r"awk\s+-v\s+(\w+)=", text)
    return match.group(1) if match else "ver"


def test_release_body_extraction(work):
    """跑一遍 workflow 里真正的 awk，确认它截得出本版那一段。

    这条测的是「发布说明会不会真的出现在 release 页面上」。原先的写法
    要求整行等于 "## v<版本>"，而本仓库标题是 "## DeepSleep v<版本> - Beta"，
    于是永远匹配不到、永远走兜底分支，发出去的 body 只剩一行标题。
    没有任何检查能发现它 —— 所以这里必须有一条。
    """
    program = _extract_release_body_awk(work)
    if program is None:
        return ["[失败] 找不到 release workflow 里截取发布说明的 awk"]

    notes = os.path.join(work, "release-notes.md")
    with open(notes, "w", encoding="utf-8") as handle:
        handle.write(
            "## DeepSleep v9.9.9 - Beta\n\n"
            "### 本次更新中做出了下列优化：\n\n"
            "- 这是新版的内容\n\n"
            "## DeepSleep v1.0.0 - Beta\n\n"
            "- 这是旧版的内容\n"
        )

    failures = []
    # 变量名从 workflow 里读，值按 workflow 的写法给（"v" + 版本号）。
    variable = _awk_variable_names(work)
    for version, must_have, must_not in [
        ("9.9.9", "这是新版的内容", "这是旧版的内容"),
        ("1.0.0", "这是旧版的内容", "这是新版的内容"),
    ]:
        result = subprocess.run(
            ["awk", "-v", f"{variable}=v{version}", program, notes],
            capture_output=True, text=True)
        body = result.stdout
        if must_have not in body:
            failures.append(f"[失败] v{version} 的发布说明没截出来（实际: {body.strip()!r}）")
        if must_not in body:
            failures.append(f"[失败] v{version} 的发布说明混进了别的版本")
    if not failures:
        print("[通过] 发布说明按版本截取正确（跑的是 workflow 里真正的 awk）")
    return failures


def main():
    print("负向测试：故意改坏文档/代码，确认 check-docs.py 会拦")
    print("=" * 52)

    work = os.path.join(tempfile.gettempdir(), "deepsleep-check-docs-negative")
    passed = failed = 0

    for description, path, old, new, keyword in CASES:
        prepare(work)
        full = os.path.join(work, path)
        with open(full, encoding="utf-8") as handle:
            text = handle.read()

        if old not in text:
            print(f"[失败] {description}")
            print("       用例本身失效：原文没找到，需要同步这个测试的假设")
            failed += 1
            continue

        with open(full, "w", encoding="utf-8") as handle:
            handle.write(text.replace(old, new, 1))

        code, output = run_checker(work)
        if code != 0 and keyword in output:
            print(f"[通过] {description} → 被拦下（退出码 {code}）")
            passed += 1
        else:
            hit = "命中" if keyword in output else "没出现"
            print(f"[失败] {description} → 没拦住"
                  f"（退出码 {code}，关键词「{keyword}」{hit}）")
            failed += 1

    # 反面用例：没有改动时必须退出 0，否则检查脚本有假阳性
    prepare(work)
    code, output = run_checker(work)
    if code == 0:
        print("[通过] 未改动的副本 → 退出码 0（没有假阳性）")
        passed += 1
    else:
        print(f"[失败] 未改动的副本不该失败，实际退出码 {code}")
        print(output)
        failed += 1

    # 正向测试：发布说明能不能按版本截出来。
    # 这一条不看 check-docs 的输出，而是直接跑 workflow 里那段 awk。
    prepare(work)
    extraction_failures = test_release_body_extraction(work)
    for line in extraction_failures:
        print(line)
        failed += 1
    if not extraction_failures:
        passed += 1

    print("=" * 52)
    print(f"测试结论: {passed} 项通过，{failed} 项失败")

    shutil.rmtree(work, ignore_errors=True)
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
