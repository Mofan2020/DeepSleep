//
//  test-l10n.swift
//  DeepSleep 自测
//
//  验证多语言层的查表与占位符替换。
//
//  跑：
//    env DEEPSLEEP_L10N_SUITE=com.skyc8266.deepsleep.tests.l10n \
//      swiftc -parse-as-library Shared/L10n.swift scripts/test-l10n.swift \
//      -o /tmp/t_l10n && (同上 env) /tmp/t_l10n
//
//  为什么单独测这个：占位符替换是纯字符串处理，写错了不会崩，只会让界面
//  把 `{0}` 原样印出来或者吞掉半句文案 —— 那种错在真机上很不显眼，
//  只有断言能盯住。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ condition: Bool, _ name: String, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : "：\(detail)")")
    }
}

@main
struct TestEntry {
    static func main() {
        let l10n = L10n.shared

        // 起点必须是中文。测试用独立的 UserDefaults suite，
        // 不会碰用户真实选的语言。
        l10n.setLanguage(.simplifiedChinese)

        // MARK: - 中文是源语言：不查表，原样返回

        check(L10n.t("进程优先级") == "进程优先级", "中文：t 原样返回")

        let two = L10n.f("共 {0} 个，其中 {1} 个异常", 5, 2)
        check(two == "共 5 个，其中 2 个异常", "中文：f 按位置替换", two)

        // 参数顺序由占位符编号决定，不由书写顺序决定。
        let reordered = L10n.f("{1} 在前，{0} 在后", "A", "B")
        check(reordered == "B 在前，A 在后", "中文：f 按编号取参数", reordered)

        // MARK: - 字面大括号

        // 源码 `"{\(count)} 项}"` 转出来的模板是 `{{0} 项}`：
        // 中文的字典摘要就是这种形状。用「扫到 { 再找第一个 }」的解析会
        // 把这一条原样印成 `{{0} 项}`（实测踩过），必须按 `{数字}` 匹配。
        let braced = L10n.f("{{0} 项}", 3)
        check(braced == "{3 项}", "占位符：字面大括号不被吞掉", braced)

        // 结尾带字面大括号。
        let trailing = L10n.f("集合 [{0}]", "x")
        check(trailing == "集合 [x]", "占位符：方括号里的占位符正常", trailing)

        // MARK: - 参数不够时不吞文案

        let short = L10n.f("{0} 与 {1}", "只有第一个")
        check(short == "只有第一个 与 {1}", "占位符：缺参数时保留占位符原文", short)

        // MARK: - 语言切换写盘

        l10n.setLanguage(.americanEnglish)
        check(l10n.language == .americanEnglish, "切换：内存里的语言变了")
        let stored = L10n.storage.string(forKey: L10n.storageKey)
        check(stored == "en", "切换：写进 UserDefaults 的值是 en", stored ?? "<nil>")

        // 命令行测试的 bundle 里没有 en.lproj，查不到译文 —— 这时必须
        // 回落成中文原文，而不是把 key 暴露出去或者返回空串。
        let fallback = L10n.t("没有译文的一条")
        check(fallback == "没有译文的一条", "降级：读不到译文表时回落原文", fallback)

        // 回落状态下 f 仍然要正确替换参数（译文缺失不该影响格式化）。
        let fallbackFormat = L10n.f("共 {0} 个", 7)
        check(fallbackFormat == "共 7 个", "降级：回落时 f 仍替换参数", fallbackFormat)

        l10n.setLanguage(.simplifiedChinese)
        check(l10n.language == .simplifiedChinese, "切换：切回中文")

        // 切回之后不能再查表，必须立刻恢复成原文。
        check(L10n.t("进程优先级") == "进程优先级", "切换：切回中文后 t 恢复原文")

        print("")
        if failed == 0 {
            print("OK: \(passed) 项断言全部通过")
            exit(0)
        } else {
            print("FAIL: \(failed) 项失败 / 共 \(passed + failed) 项")
            exit(1)
        }
    }
}
