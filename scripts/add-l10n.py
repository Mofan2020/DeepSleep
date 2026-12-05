#!/usr/bin/env python3
"""往 en.lproj/Localizable.strings 里追加译文条目。

用法：python3 scripts/add-l10n.py <条目文件>

条目文件是 UTF-8 的 TSV，每行 `中文原文<TAB>English translation`。
已存在的 key 会被跳过（不覆盖），所以可以重复跑。

为什么不用 plistlib 重写整个文件：那个文件的格式是手工维护的
（tab 缩进、key 与 string 各占一行），重写会把整个文件改一遍，
diff 全是噪音，而且那几个带前导换行的 key 会变形。
"""

import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STRINGS = os.path.join(ROOT, "DeepSleep/Resources/en.lproj/Localizable.strings")


def escape(text):
    """XML 文本节点里要转义的三个字符。"""
    return (text.replace("&", "&amp;")
                .replace("<", "&lt;")
                .replace(">", "&gt;"))


def read_existing_keys():
    """从文件里读出已有的 key（不解析 XML，只按行找 <key> 到 </key>）。"""
    keys = set()
    with open(STRINGS, encoding="utf-8") as handle:
        text = handle.read()
    marker = "<key>"
    end = "</key>"
    pos = 0
    while True:
        start = text.find(marker, pos)
        if start < 0:
            break
        start += len(marker)
        stop = text.find(end, start)
        if stop < 0:
            break
        keys.add(text[start:stop])
        pos = stop + len(end)
    return keys


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 2

    entries_file = sys.argv[1]
    existing = read_existing_keys()

    added = []
    skipped = []
    with open(entries_file, encoding="utf-8") as handle:
        for raw in handle:
            line = raw.rstrip("\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            parts = line.split("\t")
            if len(parts) < 2:
                print("跳过（没有制表符）：" + line)
                continue
            key = parts[0]
            value = "\t".join(parts[1:])
            if key in existing:
                skipped.append(key)
                continue
            added.append((key, value))
            existing.add(key)

    if not added:
        print("没有新条目（%d 条已存在）" % len(skipped))
        return 0

    with open(STRINGS, encoding="utf-8") as handle:
        text = handle.read()

    blocks = []
    for key, value in added:
        blocks.append("\t<key>%s</key>\n\t<string>%s</string>" % (escape(key), escape(value)))

    marker = "</dict>"
    index = text.rindex(marker)
    text = text[:index] + "\n".join(blocks) + "\n" + text[index:]

    with open(STRINGS, "w", encoding="utf-8") as handle:
        handle.write(text)

    print("新增 %d 条，跳过 %d 条已存在的" % (len(added), len(skipped)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
