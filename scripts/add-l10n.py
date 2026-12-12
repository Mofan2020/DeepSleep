#!/usr/bin/env python3
"""往 `en.lproj/Localizable.strings` 里追加译文条目。

用法：python3 scripts/add-l10n.py <条目文件> [--zh]

条目文件是 UTF-8 的 TSV，每行 `中文原文<TAB>English translation`。
已存在的 key 会被跳过（不覆盖），所以可以重复跑。

`--zh` 同时把同一批 key 追加进 `zh-Hans.lproj/Localizable.strings`，
值就是中文原文 —— 中文表是「key = 值」的镜像。资源目录只有 en 时，
中文环境会拿 en 当兜底、整界面变英文，所以两张表必须同时有这几条。

为什么不用 plistlib 重写整个文件：那个文件的格式是手工维护的
（tab 缩进、key 与 string 各占一行），重写会把整个文件改一遍，
diff 全是噪音，而且那几个带前导换行的 key 会变形。
"""

import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
STRINGS = os.path.join(ROOT, "DeepSleep/Resources/en.lproj/Localizable.strings")
STRINGS_ZH = os.path.join(ROOT, "DeepSleep/Resources/zh-Hans.lproj/Localizable.strings")


def escape(text):
    """XML 文本节点里要转义的三个字符。"""
    return (text.replace("&", "&amp;")
                .replace("<", "&lt;")
                .replace(">", "&gt;"))


def read_existing_keys(path):
    """从文件里读出已有的 key（不解析 XML，只按行找 <key> 到 </key>）。"""
    keys = set()
    with open(path, encoding="utf-8") as handle:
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


def append_entries(path, entries):
    """把 (key, value) 追加到 `</dict>` 之前。"""
    if not entries:
        return
    with open(path, encoding="utf-8") as handle:
        text = handle.read()

    blocks = []
    for key, value in entries:
        blocks.append("\t<key>%s</key>\n\t<string>%s</string>"
                      % (escape(key), escape(value)))

    marker = "</dict>"
    index = text.rindex(marker)
    text = text[:index] + "\n".join(blocks) + "\n" + text[index:]

    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


def main():
    args = [item for item in sys.argv[1:] if not item.startswith("--")]
    sync_zh = "--zh" in sys.argv

    if len(args) != 1:
        print(__doc__)
        return 2

    entries_file = args[0]
    existing = read_existing_keys(STRINGS)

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
    else:
        append_entries(STRINGS, added)
        print("新增 %d 条，跳过 %d 条已存在的" % (len(added), len(skipped)))

    if sync_zh and added:
        zh_existing = read_existing_keys(STRINGS_ZH)
        zh_added = [(key, key) for key, _ in added if key not in zh_existing]
        append_entries(STRINGS_ZH, zh_added)
        print("中文表新增 %d 条" % len(zh_added))

    return 0


if __name__ == "__main__":
    sys.exit(main())
