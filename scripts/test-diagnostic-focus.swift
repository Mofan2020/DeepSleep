//
//  test-diagnostic-focus.swift
//  Deep Sleep
//
//  问题导向诊断「聚焦层」的自测。测的是真实源码 DeepSleep/Core/DiagnosticFocus.swift。
//
//  这一层是纯逻辑：不跑命令、不连特权助手、不碰真机状态，全部靠构造报告驱动。
//
//  这里有一件别的测试没有做的事：**回读产出诊断条目的三个源文件**，把真实的
//  `DiagnosticItem.id` 抽出来，再核对症状映射。理由很直接 ——
//  映射写错一个字（`dg2.dns` 写成 `dg.dns`）在编译期完全看不出来，
//  运行时只会表现为「这个症状永远查不到东西」。而它恰恰是这一层唯一的硬依赖：
//  id 必须来自现有报告，不许新造。
//
//  运行： bash scripts/run-all-tests.sh（编译依赖由脚本给出）
//

import Foundation

@main
struct DiagnosticFocusTests {

    static func main() {
        var failures = 0

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
                failures += 1
            }
        }

        func checkEqual<T: Equatable>(_ name: String, _ lhs: T, _ rhs: T) {
            if lhs == rhs {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)：期望 \(rhs)，实际 \(lhs)")
                failures += 1
            }
        }

        /// 造一条检查项。title 直接用 id：测试里不关心显示名，关心的是 id 与严重度。
        func makeItem(_ id: String,
                      _ severity: DiagnosticSeverity = .info,
                      value: String = "正常读数",
                      suggestion: String? = nil,
                      detail: String? = nil) -> DiagnosticItem {
            DiagnosticItem(id: id,
                           title: id,
                           value: value,
                           severity: severity,
                           suggestion: suggestion,
                           detail: detail)
        }

        /// 读不到的样子 —— 与采集层的写法一致（value 以「无法读取」开头，严重度 info）。
        func unreadableItem(_ id: String, reason: String = "没有权限") -> DiagnosticItem {
            DiagnosticItem(id: id,
                           title: id,
                           value: "无法读取（\(reason)）",
                           severity: .info)
        }

        /// 造一份报告。分组 id 用下标，测试不依赖分组名。
        func makeReport(_ groups: [[DiagnosticItem]]) -> DiagnosticReport {
            let sections = groups.enumerated().map { index, items in
                DiagnosticSection(id: "g\(index)", title: "组 \(index)", icon: "cpu", items: items)
            }
            return DiagnosticReport(generatedAt: Date(timeIntervalSince1970: 0),
                                    sections: sections,
                                    summary: "测试用的报告")
        }

        // MARK: - 从真实源码里取出 item id

        print("\n== 症状映射用的 id 是否真实存在 ==")

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // scripts/
            .deletingLastPathComponent()   // 仓库根
        // 这三个文件才是产出诊断条目的地方。DeviceDiagnostics.swift 只采数据，
        // 它里面的 "hw.model" 之类是 sysctl 键，不是 item id，故意不读。
        let itemSources = [
            "Shared/DiagnosticModel.swift",
            "DeepSleep/Core/DiagnosticsExtras.swift",
            "DeepSleep/Core/DiagnosticsExtras2.swift"
        ]

        var corpus = ""
        var missingSources: [String] = []
        for relative in itemSources {
            let url = repoRoot.appendingPathComponent(relative)
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                corpus += "\n" + text
            } else {
                missingSources.append(relative)
            }
        }
        check("三个产出诊断条目的源文件都读得到",
              missingSources.isEmpty, missingSources.joined(separator: "、"))

        let realIDs = extractItemIDs(from: corpus)
        check("从源码里抽到的 id 数量合理（>= 60）",
              realIDs.count >= 60, "实际 \(realIDs.count)")

        // 抽查几条最容易写错的：确认抽取本身是有效的，
        // 而不是「一条都没抽到，于是下面全部靠空集合通过」。
        for probe in ["hw.memory_usage", "proc.load", "sec.sip", "dg2.dns", "dg.smart",
                      "dg2.launch_failures", "storage.volumes", "storage.volume"] {
            check("源码里确实有 \(probe)", realIDs.contains(probe))
        }

        // 每条选择器都要能命中一个真实存在的 id。
        for symptom in DiagnosticSymptom.allCases {
            for selector in DiagnosticFocus.selectors(for: symptom) {
                let hit = realIDs.contains { selector.matches($0) }
                check("\(symptom.rawValue) 的选择器 \(selector.pattern) 命中了真实 id", hit)
            }
        }

        // MARK: - 用真实 id 造的目录报告：每个症状都查得到东西

        print("\n== 每个症状至少命中一条 ==")

        let catalogIDs = realIDs.sorted()
        var catalogGroups: [[DiagnosticItem]] = []
        var cursor = 0
        while cursor < catalogIDs.count {
            let slice = catalogIDs[cursor..<min(cursor + 30, catalogIDs.count)]
            catalogGroups.append(slice.map { makeItem($0) })
            cursor += 30
        }
        let catalog = makeReport(catalogGroups)
        check("目录报告覆盖了全部真实 id",
              catalog.allItems.count == catalogIDs.count,
              "\(catalog.allItems.count) / \(catalogIDs.count)")

        for symptom in DiagnosticSymptom.allCases {
            let result = DiagnosticFocus.focus(catalog, on: symptom)
            check("\(symptom.rawValue)：命中条目数 > 0",
                  result.matchedCount > 0, "命中 \(result.matchedCount)")
            check("\(symptom.rawValue)：全部可读且正常时结论是正常",
                  result.verdict == .normal(checkedCount: result.matchedCount))
            check("\(symptom.rawValue)：没有读不到、也没有建议",
                  result.unreadableItemIDs.isEmpty && result.suggestions.isEmpty)
        }

        // MARK: - 症状本身

        print("\n== 症状枚举 ==")

        checkEqual("症状数量", DiagnosticSymptom.allCases.count, 8)
        let titles = DiagnosticSymptom.allCases.map(\.title)
        checkEqual("症状名字不重复", Set(titles).count, titles.count)
        check("症状名字都非空", titles.allSatisfy { !$0.isEmpty })
        let notes = DiagnosticSymptom.allCases.map(\.scopeNote)
        checkEqual("症状说明不重复", Set(notes).count, notes.count)
        check("症状都有图标", DiagnosticSymptom.allCases.allSatisfy { !$0.symbolName.isEmpty })
        checkEqual("rawValue 稳定（存档要用）", DiagnosticSymptom.disk.rawValue, "disk")
        checkEqual("id 就是 rawValue", DiagnosticSymptom.slow.id, "slow")

        // MARK: - 严重度聚合

        print("\n== 严重度聚合 ==")

        let memoryReport = makeReport([
            [
                makeItem("hw.memory", .info, value: "8.0 GB"),
                makeItem("hw.memory_usage", .critical, value: "95%",
                         suggestion: "内存已经用满，关掉占用最大的应用。"),
                makeItem("hw.swap", .warning, value: "62%",
                         suggestion: "内存已经用满，关掉占用最大的应用。")
            ],
            [
                makeItem("proc.top", .info, value: "10 个进程"),
                makeItem("sw.os", .warning, value: "27.2", suggestion: "这条不属于内存相关项")
            ]
        ])

        let memory = DiagnosticFocus.focus(memoryReport, on: .memory)
        checkEqual("命中的 id 按报告顺序",
                   memory.matchedItemIDs,
                   ["hw.memory", "hw.memory_usage", "hw.swap", "proc.top"])
        checkEqual("不属于该症状的条目不会被带进来",
                   memory.matchedItemIDs.contains("sw.os"), false)
        checkEqual("结论取最高严重度",
                   memory.verdict,
                   .problems(highest: .critical, criticalCount: 1, warningCount: 1, unreadableCount: 0))
        checkEqual("没有读不到的条目", memory.unreadableItemIDs, [])
        checkEqual("可读条目数", memory.readableItemIDs.count, 4)
        checkEqual("建议去重后只剩一条", memory.suggestions.count, 1)
        checkEqual("建议内容原样保留",
                   memory.suggestions.first ?? "", "内存已经用满，关掉占用最大的应用。")
        checkEqual("问题项数写进摘要", memory.summary,
                   "相关检查 4 项，其中 2 项需要处理。")

        // 只有注意级问题时，标题结论按注意级走，不夸大。
        let warningOnly = makeReport([
            [makeItem("hw.swap", .warning, value: "55%", suggestion: "重启一次能清空交换空间。")]
        ])
        let warningFocus = DiagnosticFocus.focus(warningOnly, on: .memory)
        checkEqual("只有注意级问题时结论是注意级",
                   warningFocus.verdict,
                   .problems(highest: .warning, criticalCount: 0, warningCount: 1, unreadableCount: 0))
        checkEqual("注意级问题的标题写法", warningFocus.verdict.headline,
                   "发现 1 项需要注意的问题")
        checkEqual("严重级问题的标题写法", memory.verdict.headline, "发现 1 项严重问题")
        checkEqual("结论的严重度用于配色", memory.verdict.severity, .critical)
        check("有问题时算得出结论", memory.verdict.isConclusive)
        check("有问题当然不算健康", !memory.verdict.isHealthy)

        // MARK: - 全部正常

        print("\n== 全部正常 ==")

        let healthyReport = makeReport([
            [
                makeItem("hw.memory_usage", .info, value: "42%"),
                makeItem("hw.swap", .info, value: "3%"),
                makeItem("hw.memory", .info, value: "8.0 GB")
            ]
        ])
        let healthy = DiagnosticFocus.focus(healthyReport, on: .memory)
        checkEqual("全部可读且正常时结论是正常", healthy.verdict, .normal(checkedCount: 3))
        checkEqual("正常时的标题", healthy.verdict.headline, "相关 3 项检查都正常")
        checkEqual("正常时没有补充说明", healthy.verdict.detail, "")
        checkEqual("正常时的摘要", healthy.summary, "相关检查 3 项，没有发现问题。")
        check("正常时算得出结论", healthy.verdict.isConclusive)
        check("正常时算健康", healthy.verdict.isHealthy)
        checkEqual("正常时没有建议", healthy.suggestions, [])
        checkEqual("正常项会照常展示（不做问题过滤）", healthy.matchedItemIDs.count, 3)

        // MARK: - 读不到：不能报成正常

        print("\n== 读不到不等于正常 ==")

        let allUnreadable = makeReport([
            [
                unreadableItem("dg2.dns", reason: "scutil 不可用"),
                unreadableItem("dg2.network_services", reason: "没有权限")
            ]
        ])
        let unreadableFocus = DiagnosticFocus.focus(allUnreadable, on: .network)
        checkEqual("全部读不到时命中条目仍然列出", unreadableFocus.matchedCount, 2)
        checkEqual("全部读不到时没有可读条目", unreadableFocus.readableItemIDs, [])
        check("全部读不到时结论不是正常", !unreadableFocus.verdict.isHealthy)
        if case .undetermined = unreadableFocus.verdict {
            check("全部读不到时结论是无法判断", true)
        } else {
            check("全部读不到时结论是无法判断", false, "\(unreadableFocus.verdict)")
        }
        checkEqual("无法判断的标题", unreadableFocus.verdict.headline, "无法判断")
        check("无法判断时摘要不能说「没有发现问题」",
              !unreadableFocus.summary.contains("没有发现问题"), unreadableFocus.summary)
        check("无法判断时摘要带原因", unreadableFocus.summary.contains("读不到"),
              unreadableFocus.summary)
        check("无法判断不算得出结论", !unreadableFocus.verdict.isConclusive)
        check("无法判断不给建议", unreadableFocus.suggestions.isEmpty)
        checkEqual("读不到的 id 单独标出",
                   unreadableFocus.unreadableItemIDs, ["dg2.dns", "dg2.network_services"])

        // 防御性用例：万一哪天不可读条目带上了严重度，也不能算成问题。
        let unreadableButCritical = makeReport([
            [DiagnosticItem(id: "dg2.dns", title: "dg2.dns",
                            value: "无法读取（没有权限）", severity: .critical)]
        ])
        let defensive = DiagnosticFocus.focus(unreadableButCritical, on: .network)
        checkEqual("读不到的条目即使标了严重度也不进问题统计",
                   defensive.verdict, .undetermined(reason: "相关 1 项检查都读不到，无法判断。"))

        // 部分读不到：可读的都正常，仍然不能报「全部正常」。
        let partial = makeReport([
            [
                makeItem("dg2.dns", .info, value: "192.168.1.1"),
                unreadableItem("dg2.vpn", reason: "scutil --nc list 超时")
            ]
        ])
        let partialFocus = DiagnosticFocus.focus(partial, on: .network)
        checkEqual("部分读不到时结论是无法完整判断",
                   partialFocus.verdict,
                   .incomplete(checkedCount: 1, unreadableCount: 1))
        checkEqual("无法完整判断的标题", partialFocus.verdict.headline, "无法完整判断")
        check("无法完整判断的说明点名读不到的数量",
              partialFocus.verdict.detail.contains("1"), partialFocus.verdict.detail)
        check("无法完整判断的摘要提到读不到", partialFocus.summary.contains("读不到"),
              partialFocus.summary)
        check("无法完整判断不算健康", !partialFocus.verdict.isHealthy)
        check("无法完整判断不算得出结论", !partialFocus.verdict.isConclusive)

        // 有问题 + 部分读不到：结论按问题走，但要说明覆盖范围不完整。
        let problemsAndUnreadable = makeReport([
            [
                makeItem("dg2.dns", .warning, value: "没有配置 DNS", suggestion: "配置 DNS 服务器。"),
                unreadableItem("dg2.vpn", reason: "读取失败")
            ]
        ])
        let mixed = DiagnosticFocus.focus(problemsAndUnreadable, on: .network)
        checkEqual("有问题且部分读不到时结论仍按问题",
                   mixed.verdict,
                   .problems(highest: .warning, criticalCount: 0, warningCount: 1, unreadableCount: 1))
        check("有问题且部分读到时补充说明覆盖范围",
              mixed.verdict.detail.contains("无法读取"), mixed.verdict.detail)

        // MARK: - 没有相关条目

        print("\n== 没有相关条目 ==")

        let unrelated = makeReport([
            [
                makeItem("sw.os", .info, value: "27.2"),
                makeItem("sw.host", .info, value: "MacBook Pro"),
                makeItem("sec.sip", .info, value: "已开启")
            ]
        ])
        let nothing = DiagnosticFocus.focus(unrelated, on: .disk)
        checkEqual("没有相关条目时命中数为 0", nothing.matchedCount, 0)
        checkEqual("没有相关条目时聚焦报告为空", nothing.focusedReport.sections.count, 0)
        checkEqual("没有相关条目时摘要说明原因",
                   nothing.summary, "现有报告里没有与这个问题相关的检查项。")
        check("没有相关条目时结论不是正常", !nothing.verdict.isHealthy)
        check("没有相关条目时结论不是「全部正常」",
              !nothing.verdict.headline.contains("正常"), nothing.verdict.headline)

        // 空报告（采集完全失败）也是同一类：不能报正常。
        let empty = DiagnosticReport(generatedAt: Date(timeIntervalSince1970: 0),
                                     sections: [],
                                     summary: "")
        let emptyFocus = DiagnosticFocus.focus(empty, on: .slow)
        check("空报告的结论不是正常", !emptyFocus.verdict.isHealthy)
        checkEqual("空报告的摘要说明原因",
                   emptyFocus.summary, "现有报告里没有与这个问题相关的检查项。")

        // MARK: - 建议去重

        print("\n== 建议去重 ==")

        let duplicated = makeReport([
            [
                makeItem("storage.volumes", .critical, value: "剩 2%",
                         suggestion: "清理下载目录与废纸篓。"),
                makeItem("storage.volume.0", .critical, value: "剩 2%",
                         suggestion: "  清理下载目录与废纸篓。\n"),
                makeItem("storage.volume.1", .warning, value: "剩 8%",
                         suggestion: "把旧备份移到外置盘。"),
                makeItem("dg2.snapshots", .info, value: "3 个本地快照",
                         suggestion: ""),
                makeItem("dg.inode", .warning, value: "92%",
                         suggestion: "把旧备份移到外置盘。")
            ]
        ])
        let disk = DiagnosticFocus.focus(duplicated, on: .disk)
        checkEqual("三条不同的建议去重后剩两条", disk.suggestions.count, 2)
        checkEqual("建议顺序按首次出现", disk.suggestions,
                   ["清理下载目录与废纸篓。", "把旧备份移到外置盘。"])
        check("建议不带首尾空白", disk.suggestions.allSatisfy { $0 == $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        checkEqual("空建议不会出现在列表里", disk.suggestions.contains(""), false)
        checkEqual("严重度仍然取最高", disk.verdict.severity, .critical)

        // MARK: - 条目内容与顺序不变

        print("\n== 聚焦只做减法 ==")

        let detailItem = makeItem("dg.smart", .warning, value: "SMART 未通过",
                                  suggestion: "备份数据。",
                                  detail: "APPLE SSD AP0512Z · Failed")
        let originalReport = makeReport([
            [makeItem("hw.memory_usage", .info, value: "42%"),
             detailItem],
            [makeItem("storage.volume.0", .info, value: "剩余 52.0%"),
             makeItem("sw.os", .info, value: "27.2")]
        ])
        let trimmed = DiagnosticFocus.focus(originalReport, on: .disk)
        checkEqual("空分组被去掉、有命中的分组保留", trimmed.focusedReport.sections.count, 2)
        checkEqual("组内只剩命中的条目",
                   trimmed.focusedReport.sections[1].items.map(\.id), ["storage.volume.0"])
        checkEqual("分组 id 沿用原报告",
                   trimmed.focusedReport.sections.map(\.id), ["g0", "g1"])
        checkEqual("分组标题沿用原报告",
                   trimmed.focusedReport.sections.map(\.title), ["组 0", "组 1"])
        checkEqual("条目内容原样保留",
                   trimmed.focusedReport.sections[0].items.first, detailItem)
        checkEqual("生成时间沿用原报告",
                   trimmed.focusedReport.generatedAt, originalReport.generatedAt)
        checkEqual("原报告没有被改动", originalReport.allItems.count, 4)
        checkEqual("原报告的摘要没有被改写", originalReport.summary, "测试用的报告")

        // MARK: - 读不到的前缀判定

        print("\n== 读不到的前缀判定 ==")

        check("无法读取开头的值是读不到",
              DiagnosticFocus.isUnreadable(unreadableItem("dg2.dns")))
        check("有值的条目不是读不到",
              !DiagnosticFocus.isUnreadable(makeItem("dg2.dns", value: "192.168.1.1")))
        check("前缀常量与采集层写法一致",
              DiagnosticFocus.unreadableValuePrefix == "无法读取")

        // MARK: - 纯函数

        print("\n== 同一输入同一输出 ==")

        let first = DiagnosticFocus.focus(memoryReport, on: .memory)
        let second = DiagnosticFocus.focus(memoryReport, on: .memory)
        checkEqual("两次聚焦结果完全相同", first, second)
        checkEqual("不同症状结论互不影响",
                   DiagnosticFocus.focus(memoryReport, on: .disk).matchedCount, 0)

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }

    // MARK: - 源码里的 id

    /// 从三个源文件里抽出真实产出的 `DiagnosticItem.id`。
    ///
    /// 抓三种写法（它们就是这三处产生条目的全部入口）：
    ///   - `id: "hw.swap"`（正常条目）
    ///   - `unavailable("hw.identity", …)`（判定层的读不到）
    ///   - `unavailableItem("dg.smart", …)`（两个扩展层的读不到）
    ///
    /// 按序号生成的 `id: "storage.volume.\(index)"` 只能取到
    /// `storage.volume.`，去掉末尾的点之后就是前缀本身。
    static func extractItemIDs(from text: String) -> Set<String> {
        let pattern = #"(?:id:\s*"|unavailableItem\(\s*"|unavailable\(\s*")((?:hw|storage|sw|sec|proc|dg2|dg)\.[A-Za-z0-9_.]*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var result = Set<String>()
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        for match in regex.matches(in: text, options: [], range: range) {
            guard let captured = Range(match.range(at: 1), in: text) else { continue }
            var value = String(text[captured])
            while value.hasSuffix(".") { value.removeLast() }
            guard !value.isEmpty else { continue }
            result.insert(value)
        }
        return result
    }
}
