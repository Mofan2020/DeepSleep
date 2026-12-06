#!/usr/bin/env python3
"""守住助手的 socket 访问控制。

为什么需要它：这套判定的正确性完全取决于「谁有权连」是在**连接时**算的，
而不是在助手启动那一刻算好、写进文件模式里。写错的那一版编译得过、
运行得起来、界面也能用 —— 只有在真机重启之后才会暴露（开机时守护进程
比用户登录起得早，那一刻没有控制台用户）。这种错没有编译期信号，
只能靠一条读源码的守卫。

检查的是结构事实，不是某一行措辞：
  1. HelperServer.start() 里 socket 的属主必须是 root（chown 的 uid 参数为 0）、
     权限必须是 0666；
  2. 那里不能出现「chown 给某个 uid」的写法（旧实现的样子）；
  3. 授权判定必须在 serve() 里现算（调用 currentConsoleUID()）；
  4. 不能再有把 uid 冻结起来的 allowedUID。
"""

import os
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
# 留一个出口，好在副本上验证这条守卫真的会红（改坏真文件再还原太容易留下痕迹）。
SOURCE = os.environ.get(
    "DEEPSLEEP_HELPER_SOURCE",
    os.path.join(ROOT, "DeepSleepHelper/main.swift"),
)

passed = 0
failed = 0


def check(ok, name, detail=""):
    global passed, failed
    if ok:
        passed += 1
        print("[通过] " + name)
    else:
        failed += 1
        print("[失败] " + name + ("：" + detail if detail else ""))


def function_body(text, signature, indent):
    """从 signature 那一行开始按花括号配平切出函数体。

    用花括号配平而不是「找下一个 func」：函数体里会有闭包和嵌套函数。
    """
    start = text.find(signature)
    if start < 0:
        return None
    brace = text.find("{", start)
    if brace < 0:
        return None
    depth = 0
    for index in range(brace, len(text)):
        char = text[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return text[brace:index + 1]
    return None


def main():
    with open(SOURCE, encoding="utf-8") as handle:
        text = handle.read()

    start_body = function_body(text, "    func start() {", 4)
    check(start_body is not None, "找得到 HelperServer.start()")
    if start_body is None:
        print("\n%d 项通过，%d 项失败" % (passed, failed))
        return 1

    # 1. socket 属主是 root、权限是 0666。
    check(
        re.search(r"chown\(HelperConstants\.socketPath,\s*0,\s*0\)", start_body) is not None,
        "socket 属主固定为 root:wheel",
        "start() 里应当是 chown(HelperConstants.socketPath, 0, 0)",
    )
    check(
        re.search(r"chmod\(HelperConstants\.socketPath,\s*0o666\)", start_body) is not None,
        "socket 权限是 0666（能不能连由文件模式决定）",
        "start() 里应当是 chmod(HelperConstants.socketPath, 0o666)",
    )

    # 2. 不能把属主 chown 给某个用户 —— 那一版会在开机时锁死。
    frozen = re.search(r"chown\(HelperConstants\.socketPath,\s*(?!0\s*,\s*0)\w+", start_body)
    check(
        frozen is None,
        "start() 没有把 socket chown 给某个用户",
        "命中 `%s`：属主一旦绑定到启动那一刻的控制台用户，开机时就落在 root 上" % (frozen.group(0) if frozen else ""),
    )

    # 3. serve() 必须现算控制台用户。
    serve_body = function_body(text, "    private func serve(_ client: Int32) {", 4)
    check(serve_body is not None, "找得到 HelperServer.serve()")
    if serve_body is not None:
        check(
            "currentConsoleUID()" in serve_body,
            "serve() 在每次连接时现算控制台用户",
            "授权判定必须现读，不能读启动时的快照",
        )
        check(
            "allowedUID" not in serve_body,
            "serve() 不再读冻结的 allowedUID",
        )

    # 4. 整个文件里都不该再有 allowedUID。
    check(
        "allowedUID" not in text,
        "main.swift 里没有 allowedUID 这个冻结变量",
        "把它换回连接时现算（currentConsoleUID）",
    )

    print()
    print("%d 项通过，%d 项失败" % (passed, failed))
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
