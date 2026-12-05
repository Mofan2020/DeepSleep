#!/usr/bin/env python3
"""校验英文译文与源码的一致性。

为什么要有这个：

  译文表的 key 就是中文原文。改了一句中文文案，旧的译文键就对不上了 ——
  这时**不会报错**，界面在英文下会安静地显示中文。这种「缺少一条译文」
  只能靠比对代码与表才能发现，人眼看几百条是看不住的。

检查四件事：

  1. 源码里的每条 key 都在表里（缺译）。
  2. 表里的 `{0}` / `{1}` 个数与 key 一致（占位符不匹配会回落中文）。
  3. 表里没有空值。
  4. 表里没有源码已不存在的 key（旧 key，删掉免得越积越多）。

用法：python3 scripts/check-l10n.py
退出码 0 = 一致，1 = 有问题。
"""

import os
import plistlib
import re
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STRINGS = os.path.join(ROOT, "DeepSleep/Resources/en.lproj/Localizable.strings")
TARGET_DIRS = ["DeepSleep/Views", "DeepSleep/Core", "DeepSleep/AIKeepAlive", "Shared"]

CJK = re.compile(r'[\u4e00-\u9fff]')
# L10n.t / L10n.f 的第一个参数：它们就是译文表的 key，不是界面文案。
L10N_CALL = re.compile(r'L10n\.[tf]\(\s*"((?:[^"\\]|\\.)*)"')
PLACEHOLDER = re.compile(r'\{(\d+)\}')


def lex_strings(src):
    """返回源码里所有含中文、且不含插值的字符串字面量。

    跳注释、跳多行字符串、把 `\\(...)` 插值整体跳过（那类由 L10n.f 处理，
    它的模板已经是 `{0}` 形状，和本函数返回的字面量不是同一批）。
    """
    n = len(src)
    i = 0
    out = []
    while i < n:
        ch = src[i]
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            j = src.find("\n", i)
            if j == -1:
                break
            i = j
            continue
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            depth = 1
            i += 2
            while i < n and depth > 0:
                if src.startswith("/*", i):
                    depth += 1
                    i += 2
                elif src.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    i += 1
            continue
        if src.startswith('"""', i):
            i += 3
            while i < n:
                if src.startswith('"""', i):
                    i += 3
                    break
                i += 1
            continue
        if ch == '"':
            i += 1
            body = []
            while i < n:
                c = src[i]
                if c == "\\":
                    if i + 1 < n and src[i + 1] == "(":
                        j = i + 2
                        depth = 1
                        while j < n and depth > 0:
                            cj = src[j]
                            if cj == '"':
                                j += 1
                                while j < n:
                                    if src[j] == "\\":
                                        j += 2
                                        continue
                                    if src[j] == '"':
                                        j += 1
                                        break
                                    j += 1
                                continue
                            if cj == "(":
                                depth += 1
                            elif cj == ")":
                                depth -= 1
                            j += 1
                        body.append("\\(")
                        i = j
                        continue
                    body.append(c)
                    i += 1
                    if i < n:
                        body.append(src[i])
                        i += 1
                    continue
                if c == '"':
                    i += 1
                    break
                body.append(c)
                i += 1
            text = "".join(body)
            if CJK.search(text) and "\\(" not in text:
                out.append(unescape(text))
            continue
        i += 1
    return out


def unescape(text):
    out = []
    i = 0
    n = len(text)
    mapping = {"n": "\n", "t": "\t", "r": "\r", "0": "\0",
               "\\": "\\", '"': '"', "'": "'"}
    while i < n:
        c = text[i]
        if c == "\\" and i + 1 < n:
            out.append(mapping.get(text[i + 1], "\\" + text[i + 1]))
            i += 2
            continue
        out.append(c)
        i += 1
    return "".join(out)


def load_table(path):
    """读译文表。既支持 plist（XML / 二进制），也支持传统的 `"k" = "v";` 文本。

    为什么两条都要：装配脚本写的是 XML plist（转义交给库处理），
    但维护者手工编辑时很可能存成传统文本格式。两种都读，
    免得「格式不对」被误报成「缺译」。
    """
    with open(path, "rb") as handle:
        raw = handle.read()

    try:
        return plistlib.loads(raw)
    except Exception:  # noqa: BLE001
        pass

    for encoding in ("utf-16", "utf-16-le", "utf-8"):
        try:
            text = raw.decode(encoding)
        except UnicodeDecodeError:
            continue
        if '"' not in text:
            continue
        table = {}
        # 传统 .strings：`"key" = "value";`，允许行内注释。
        for match in re.finditer(r'"((?:[^"\\]|\\.)*)"\s*=\s*"((?:[^"\\]|\\.)*)"\s*;', text):
            key = unescape(match.group(1))
            value = unescape(match.group(2))
            table[key] = value
        if table:
            return table

    raise SystemExit(f"读不出译文表：{path}")


def main():
    if not os.path.exists(STRINGS):
        print(f"找不到译文表：{STRINGS}")
        return 1

    table = load_table(STRINGS)

    keys = {}
    plist_keys = set()
    l10n_keys = set()
    for directory in TARGET_DIRS:
        for dirpath, dirnames, filenames in os.walk(os.path.join(ROOT, directory)):
            dirnames[:] = [x for x in dirnames if x not in {".git", "build"}]
            for name in sorted(filenames):
                if not name.endswith(".swift"):
                    continue
                path = os.path.join(dirpath, name)
                rel = os.path.relpath(path, ROOT)
                for text in lex_strings(open(path, encoding="utf-8").read()):
                    # PlistKnowledge 自带中英双份解释（chinese / english 两个
                    # 字段），它的中文不经过 L10n 表：既不算漏译，
                    # 表里对应的条目也不算多余。
                    if name == "PlistKnowledge.swift":
                        plist_keys.add(text)
                    else:
                        keys.setdefault(text, rel)
                for match in L10N_CALL.finditer(open(path, encoding="utf-8").read()):
                    l10n_keys.add(match.group(1))

    missing = [k for k in keys if k not in table]
    # 「多余」= 译文表里有，但源码里既没有这个界面文案，也没有对应的
    # L10n.t / L10n.f 调用。L10n 的参数本身就是表的 key，不能算多余。
    unused = [k for k in table if k not in keys and k not in plist_keys and k not in l10n_keys]
    empty = [k for k, v in table.items() if not str(v).strip()]
    mismatch = []
    for k, v in table.items():
        if sorted(PLACEHOLDER.findall(k)) != sorted(PLACEHOLDER.findall(str(v))):
            mismatch.append(k)

    # 「有译文」不等于「译过了」。这里查两种没真正翻译的情况：
    #   1. 译文和原文一模一样（复制粘贴时漏改）；
    #   2. 英文里还留着中文（只翻了一半）。
    # 这两种在界面上都表现为「英文界面里冒中文」，但 check 之前只查有没有 key，
    # 所以一条也抓不到。表里 2400 多条不可能靠人逐条核对。
    untranslated = []
    for k, v in table.items():
        value = str(v)
        if value.strip() == k.strip() or CJK.search(value):
            untranslated.append(k)

    print(f"源码 key：{len(keys)}｜译文：{len(table)}")
    print(f"缺译：{len(missing)}｜占位符不匹配：{len(mismatch)}｜空值：{len(empty)}"
          f"｜未真正翻译：{len(untranslated)}｜多余旧 key：{len(unused)}")

    for k in missing[:12]:
        print(f"  缺译  {keys[k]}  {k[:48]}")
    for k in mismatch[:12]:
        print(f"  占位符  {k[:60]}")
    for k in untranslated[:12]:
        print(f"  未翻译  {k[:40]} -> {str(table[k])[:40]}")
    for k in unused[:12]:
        print(f"  旧 key  {k[:60]}")

    problems = len(missing) + len(mismatch) + len(empty) + len(untranslated)
    return 0 if problems == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
