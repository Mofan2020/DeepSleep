//
//  L10n.swift
//  Shared
//
//  应用内多语言层。简体中文 / 美式英语。**应用与特权助手编译同一份。**
//
//  ── 为什么分两条路查表 ──────────────────────────────────────────
//
//  1. SwiftUI 的字面量走系统机制
//
//     `Text("中文")`、`Label("中文", …)`、`Button("中文")`…… 编译成
//     `LocalizedStringKey`，查找时用 **environment 里的 locale**。
//     实测（无头探针，同一段 Text 在两种 locale 下渲染后比像素尺寸）：
//     同一个二进制里换掉 `.environment(\.locale, Locale(identifier: "en"))`，
//     渲染出来的文字跟着变。所以**几千处调用点一行都不用改**，
//     只要有 `en.lproj/Localizable.strings` 就够了。
//
//     同一份探针里 Foundation 层的 `NSLocalizedString` 也一并验过，
//     两条路读的是同一个 .lproj。
//
//  2. 计算出来的字符串走 `L10n.t` / `L10n.f`
//
//     `var title: String { return "进程优先级" }` 这类不是字面量，
//     SwiftUI 查不到表，只能由我们自己查。`L10n` 读的是**同一份**
//     `en.lproj/Localizable.strings` —— 两个入口一张表，不许有第二份译文。
//
//  ── key 的形状 ─────────────────────────────────────────────────
//
//  key 就是**中文原文**；带参数的写成 `{0}` / `{1}` 位置占位。
//
//     "进程优先级"    = "Process Priority";
//     "共 {0} 个进程" = "Total {0} processes";
//
//  为什么不给每条起个英文名：几千条文案各起一个名字，就要额外维护
//  一张「名字 → 原文」的对照表，而那张表迟早和代码对不上。用原文当 key，
//  漏译时回落成中文原文，界面上看到的是人话，不是乱码。
//
//  占位符为什么是 `{0}` 而不是 `%@`：`%@` 只接受对象，Int / Double 传进去
//  会崩或乱码；`String(format:)` 还会把原文里的 `%` 当成格式符。
//  位置占位没有这些坑，而且译文可以写 `{1} {0}` 调整词序。
//
//  线程安全：`t` / `f` 可能被后台线程调用（日志、后台 actor），
//  所以表只在首次访问时加载一次，之后只读。
//

import Foundation
import Combine

// MARK: - 语言

/// 应用支持的语言。
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    /// 简体中文。
    case simplifiedChinese = "zh-Hans"
    /// 美式英语。目录名就是 `en.lproj`（Apple 的约定，不是 `en-US.lproj`）。
    case americanEnglish = "en"

    public var id: String { rawValue }

    /// 语言自己的名字，用该语言自己的文字写。
    /// 语言选择列表的惯例：用户认的是「English (US)」而不是「en」。
    public var selfName: String {
        switch self {
        case .simplifiedChinese: return L10n.t("简体中文")
        case .americanEnglish:   return "English (US)"
        }
    }

    /// 给 SwiftUI 的环境 locale 用。
    public var locale: Locale {
        switch self {
        case .simplifiedChinese: return Locale(identifier: "zh-Hans")
        case .americanEnglish:   return Locale(identifier: "en")
        }
    }
}

// MARK: - 本地化

/// 多语言入口。
///
/// 用法：
///
///     Text("进程名")                       // 字面量：SwiftUI 自动查，不用改
///     Text(L10n.t(title))                 // 计算出来的字符串
///     Text(L10n.f("共 {0} 个进程", count)) // 带参数
///
public final class L10n: ObservableObject {

    public static let shared = L10n()

    /// 语言偏好存放的 UserDefaults 键。带 `.v1` 后缀，将来改结构可以并存两版。
    public static let storageKey = "appLanguage.v1"

    /// 测试用的存储位置覆盖。
    ///
    /// 没有它的话，离线测试只要碰一下语言切换就会写 `appLanguage.v1`，
    /// 把用户真实选的界面语言改掉 —— 而且测试当时是绿的，代价要等用户
    /// 下次打开应用才显形。这与 `MonitorConfig.storage` 是同一套做法。
    private static let storageOverride: UserDefaults? = {
        if let suite = ProcessInfo.processInfo.environment["DEEPSLEEP_L10N_SUITE"],
           !suite.isEmpty,
           let suiteDefaults = UserDefaults(suiteName: suite) {
            return suiteDefaults
        }
        return nil
    }()

    static var storage: UserDefaults { storageOverride ?? .standard }

    private let lock = NSLock()
    /// 英文表。key = 中文原文（或 `{0}` 模板）。
    private var table: [String: String] = [:]
    private var loaded = false

    /// 当前语言。改动会立刻写盘并通知界面重建。
    @Published public private(set) var language: AppLanguage

    private init() {
        language = Self.storedLanguage()
    }

    // MARK: - 查表

    /// 查一条文案。查不到就返回中文原文。
    public static func t(_ zh: String) -> String {
        shared.translate(zh)
    }

    /// 查一条带参数的文案。
    ///
    /// 参数统一转成文本再替换 `{0}`、`{1}` …
    /// 译文里的占位符个数必须和原文一致，对不上时**不翻译**，
    /// 直接用中文原文 —— 一个排版错乱的英文界面比一个中文界面更糟。
    public static func f(_ zhFormat: String, _ args: Any...) -> String {
        shared.translateFormat(zhFormat, args)
    }

    private func translate(_ key: String) -> String {
        // 中文是源语言，不需要查表。
        guard language == .americanEnglish else { return key }
        loadIfNeeded()
        return table[key] ?? key
    }

    private func translateFormat(_ zhFormat: String, _ args: [Any]) -> String {
        guard !args.isEmpty else { return translate(zhFormat) }

        let template = translate(zhFormat)
        // 占位符个数对不上就别翻。
        guard Self.placeholderCount(template) == args.count,
              Self.placeholderCount(zhFormat) == args.count else {
            return Self.substitute(zhFormat, args)
        }
        return Self.substitute(template, args)
    }

    /// 把 `{0}`、`{1}` … 换成对应参数的文本形式。
    ///
    /// 参数一律用 `String(describing:)` 转文本，与 Swift 字符串插值的行为一致，
    /// 所以调用点不需要关心参数是 Int、Double 还是 Error。
    ///
    /// 匹配方式是 `\{数字\}` 正则，不是「扫到 `{` 再找第一个 `}`」——
    /// 后者在文案本身带大括号时会错位。例如源码 `"{\\(count)} 项}"`
    /// 转出来的模板是 `"{{0} 项}"`：正确结果是 `{1 项}`，而「找第一个 `}`」
    /// 会把 `{0` 当成非法占位符整段原样保留，界面直接印出 `{{0} 项}`。
    private static let placeholderPattern = try! NSRegularExpression(
        pattern: "\\{(\\d+)\\}"
    )

    private static func substitute(_ template: String, _ args: [Any]) -> String {
        let source = template as NSString
        let matches = placeholderPattern.matches(
            in: template,
            range: NSRange(location: 0, length: source.length)
        )
        guard !matches.isEmpty else { return template }

        var result = ""
        var cursor = 0
        for match in matches {
            let before = source.substring(with: NSRange(location: cursor,
                                                       length: match.range.location - cursor))
            result += before
            let digits = source.substring(with: match.range(at: 1))
            if let position = Int(digits), position >= 0, position < args.count {
                result += String(describing: args[position])
            } else {
                // 占位符本身原样保留（参数不够时不该把文案吞掉）。
                result += source.substring(with: match.range)
            }
            cursor = match.range.location + match.range.length
        }
        if cursor < source.length {
            result += source.substring(with: NSRange(location: cursor,
                                                     length: source.length - cursor))
        }
        return result
    }

    /// 数一遍格式串里的位置占位符。与 `substitute` 用同一个正则，
    /// 两处口径必须一致，否则「个数对不上就不翻译」的判据会失效。
    private static func placeholderCount(_ template: String) -> Int {
        placeholderPattern.numberOfMatches(
            in: template,
            range: NSRange(location: 0, length: (template as NSString).length)
        )
    }

    // MARK: - 切换语言

    /// 切换语言。写盘 + 通知界面重建。
    public func setLanguage(_ new: AppLanguage) {
        guard new != language else { return }
        language = new
        Self.storage.set(new.rawValue, forKey: Self.storageKey)
    }

    private static func storedLanguage() -> AppLanguage {
        guard let raw = storage.string(forKey: storageKey) else {
            return .simplifiedChinese
        }
        return AppLanguage(rawValue: raw) ?? .simplifiedChinese
    }

    // MARK: - 加载翻译表

    /// 读 `en.lproj/Localizable.strings`。
    ///
    /// 为什么直接按 lproj 目录找而不是 `NSLocalizedString`：
    /// `NSLocalizedString` 用的是**进程启动时**的系统首选语言，
    /// 用户在我们的设置里选了英文，它不会跟着变。这里显式打开
    /// `en.lproj`，与当前语言设置一致。
    ///
    /// 助手读不到这张表（它的 bundle 里没有 lproj），此时全部回落中文 ——
    /// 助手日志保持中文便于排查，这是刻意的。
    private func loadIfNeeded() {
        lock.lock()
        defer { lock.unlock() }
        guard !loaded else { return }
        loaded = true

        guard let path = Bundle.main.path(forResource: "en", ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            return
        }
        // .strings 在构建时会被编译成二进制 plist。用 PropertyListSerialization
        // 直接读，不自己解析文本格式（转义、注释、编码都会踩坑）。
        guard let url = bundle.url(forResource: "Localizable", withExtension: "strings"),
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data,
                                                                     options: [],
                                                                     format: nil),
              let dictionary = plist as? [String: String] else {
            return
        }
        table = dictionary
    }

    /// 当前语言的译文表。给校验脚本与调试用。
    public func currentTable() -> [String: String] {
        loadIfNeeded()
        lock.lock()
        defer { lock.unlock() }
        return table
    }
}
