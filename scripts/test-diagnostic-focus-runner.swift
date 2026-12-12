//
//  test-diagnostic-focus-runner.swift
//  Deep Sleep
//
//  针对性排查执行协调器的自测。测的是真实源码
//  DeepSleep/Core/DiagnosticFocusRunner.swift（以及它调用的 DiagnosticFocus）。
//
//  核心是三条契约：
//
//  1. **一次运行只采集一次。** 假提供器数调用次数，跑一次必须是 1，跑两次是 2。
//  2. **错误 / 空报告 / 取消都不算正常。** 三种状态各自是一种 outcome，
//     界面上不可能把它们混成「没有发现问题」。
//  3. **已经取消的任务不再启动采集。** 采集要跑几十条命令，为一次没人要的结果
//     再跑一遍是浪费。
//
//  运行： bash scripts/run-all-tests.sh（编译依赖由脚本给出）
//

import Foundation

// MARK: - 测试替身

/// 按脚本给结果的假报告提供器。记录被调用了几次。
///
/// 用类 + 锁而不是 actor：`collectReport()` 是 async 的，actor 也可以，
/// 但测试里要同步读计数，类 + NSLock 更直接（与 test-mini-uptime-service.swift
/// 的 ScriptedProbe 同一路子）。
final class FakeReportProvider: DiagnosticFocusReportProvider, @unchecked Sendable {

    enum Behavior {
        case report(DiagnosticReport)
        case failure(Error)
    }

    private let lock = NSLock()
    private let behavior: Behavior
    private var calls = 0

    init(_ behavior: Behavior) {
        self.behavior = behavior
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    /// 同步记一次调用。放进独立函数里，避免在 async 上下文里直接拿 NSLock
    /// （Swift 6 起那是错误）。
    private func recordCall() {
        lock.lock()
        calls += 1
        lock.unlock()
    }

    func collectReport() async throws -> DiagnosticReport {
        recordCall()
        switch behavior {
        case .report(let report):
            return report
        case .failure(let error):
            throw error
        }
    }
}

/// 带可读描述的假错误：断言失败原因里要带上这句话。
struct FakeCollectError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
struct DiagnosticFocusRunnerTests {

    static func main() async {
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

        func makeItem(_ id: String,
                      _ severity: DiagnosticSeverity = .info,
                      value: String = "正常读数",
                      suggestion: String? = nil) -> DiagnosticItem {
            DiagnosticItem(id: id, title: id, value: value, severity: severity, suggestion: suggestion)
        }

        func makeReport(_ groups: [[DiagnosticItem]]) -> DiagnosticReport {
            let sections = groups.enumerated().map { index, items in
                DiagnosticSection(id: "g\(index)", title: "组 \(index)", icon: "cpu", items: items)
            }
            return DiagnosticReport(generatedAt: Date(timeIntervalSince1970: 0),
                                    sections: sections,
                                    summary: "测试用的报告")
        }

        // 一份「内存一切正常」的报告，后面大多数用例都用它。
        let healthyReport = makeReport([
            [
                makeItem("hw.memory_usage", .info, value: "42%"),
                makeItem("hw.swap", .info, value: "3%"),
                makeItem("hw.memory", .info, value: "8.0 GB")
            ],
            [
                makeItem("sw.os", .info, value: "27.2")
            ]
        ])

        let runner = DiagnosticFocusRunner()

        // MARK: - 正常路径

        print("\n== 正常路径：一次采集、一次聚焦 ==")

        let healthyProvider = FakeReportProvider(.report(healthyReport))
        let healthyOutcome = await runner.run(symptom: .memory, provider: healthyProvider)

        checkEqual("提供器只被调用一次", healthyProvider.callCount, 1)
        check("拿到了结果", healthyOutcome.hasResult)
        guard let healthyResult = healthyOutcome.result else {
            print("\n测试结论: 正常路径没拿到结果，后续用例无意义")
            exit(1)
        }
        checkEqual("结论是正常", healthyResult.verdict, .normal(checkedCount: 3))
        checkEqual("症状被带进结果", healthyResult.symptom, .memory)
        checkEqual("结果与直接调用聚焦层完全一致",
                   healthyResult, DiagnosticFocus.focus(healthyReport, on: .memory))
        checkEqual("命中条目只有内存相关项",
                   healthyResult.matchedItemIDs, ["hw.memory_usage", "hw.swap", "hw.memory"])
        checkEqual("正常时没有失败原因", healthyOutcome.failureReason, nil)
        checkEqual("正常时没有额外报错文案", healthyOutcome.problemText, nil)
        check("完成态不等于空报告", healthyOutcome != .emptyReport)

        // 跑两次就是两次采集 —— 「一次运行只采集一次」不等于「整个生命周期只采集一次」。
        let repeatProvider = FakeReportProvider(.report(healthyReport))
        _ = await runner.run(symptom: .memory, provider: repeatProvider)
        _ = await runner.run(symptom: .memory, provider: repeatProvider)
        checkEqual("跑两次采集两次", repeatProvider.callCount, 2)

        // 换症状不重新采集：同一个 provider 一次运行只调一次，症状在报告上过滤。
        let diskProvider = FakeReportProvider(.report(makeReport([
            [makeItem("storage.volume.0", .warning, value: "剩 8%", suggestion: "清理下载目录。")]
        ])))
        let diskOutcome = await runner.run(symptom: .disk, provider: diskProvider)
        checkEqual("换成磁盘症状也只采集一次", diskProvider.callCount, 1)
        checkEqual("磁盘症状能拿到问题结论",
                   diskOutcome.result?.verdict,
                   .problems(highest: .warning, criticalCount: 0, warningCount: 1, unreadableCount: 0))

        // MARK: - 采集失败

        print("\n== 采集失败不伪装成正常 ==")

        let failingProvider = FakeReportProvider(.failure(FakeCollectError(message: "特权助手未运行")))
        let failedOutcome = await runner.run(symptom: .memory, provider: failingProvider)

        checkEqual("失败也只调用一次", failingProvider.callCount, 1)
        checkEqual("失败时没有结果", failedOutcome.result, nil)
        check("失败不是完成态", !failedOutcome.hasResult)
        guard let failureReason = failedOutcome.failureReason else {
            check("失败时有原因", false)
            print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
            exit(1)
        }
        check("失败原因带上了底层错误描述",
              failureReason.contains("特权助手未运行"), failureReason)
        check("失败原因不是空的套话", failureReason.count > "特权助手未运行".count, failureReason)
        checkEqual("失败时给界面看的文案就是原因", failedOutcome.problemText, failureReason)
        if case .failed = failedOutcome {
            check("失败是独立的失败态", true)
        } else {
            check("失败是独立的失败态", false, "\(failedOutcome)")
        }

        // MARK: - 取消

        print("\n== 取消不伪装成失败或正常 ==")

        let cancelledProvider = FakeReportProvider(.failure(CancellationError()))
        let cancelledOutcome = await runner.run(symptom: .memory, provider: cancelledProvider)
        checkEqual("取消期间 provider 被调用一次", cancelledProvider.callCount, 1)
        checkEqual("取消没有结果", cancelledOutcome.result, nil)
        checkEqual("取消不是失败（界面上不该出现红字）", cancelledOutcome.failureReason, nil)
        checkEqual("取消不产生报错文案", cancelledOutcome.problemText, nil)
        if case .cancelled = cancelledOutcome {
            check("取消是独立的取消态", true)
        } else {
            check("取消是独立的取消态", false, "\(cancelledOutcome)")
        }

        // 任务在开跑之前就被取消：连采集都不该启动。
        let preCancelledProvider = FakeReportProvider(.report(healthyReport))
        let preCancelledOutcome = await Task { () -> DiagnosticFocusRunOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await DiagnosticFocusRunner().run(symptom: .memory,
                                                     provider: preCancelledProvider)
        }.value
        checkEqual("已取消的任务不启动采集", preCancelledProvider.callCount, 0)
        if case .cancelled = preCancelledOutcome {
            check("已取消的任务返回取消态", true)
        } else {
            check("已取消的任务返回取消态", false, "\(preCancelledOutcome)")
        }

        // MARK: - 空报告

        print("\n== 空报告 ≠ 一切正常 ==")

        let emptyReport = DiagnosticReport(generatedAt: Date(timeIntervalSince1970: 0),
                                           sections: [],
                                           summary: "")
        let emptyProvider = FakeReportProvider(.report(emptyReport))
        let emptyOutcome = await runner.run(symptom: .memory, provider: emptyProvider)

        checkEqual("空报告也只采集一次", emptyProvider.callCount, 1)
        checkEqual("空报告没有结果", emptyOutcome.result, nil)
        check("空报告不是完成态", !emptyOutcome.hasResult)
        guard let emptyText = emptyOutcome.problemText else {
            check("空报告有给人看的说明", false)
            print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
            exit(1)
        }
        check("空报告的说明讲的是「没拿到结果」而不是「没问题」",
              emptyText.contains("无法判断"), emptyText)
        check("空报告的说明里不出现「全部正常」", !emptyText.contains("全部正常"), emptyText)

        // 有分组但一条都没有：同样是空报告。
        let sectionOnly = DiagnosticReport(generatedAt: Date(timeIntervalSince1970: 0),
                                           sections: [DiagnosticSection(id: "g", title: "空组",
                                                                        icon: "cpu", items: [])],
                                           summary: "")
        let sectionOnlyProvider = FakeReportProvider(.report(sectionOnly))
        let sectionOnlyOutcome = await runner.run(symptom: .slow, provider: sectionOnlyProvider)
        checkEqual("只有空分组的报告也算空报告", sectionOnlyOutcome, .emptyReport)

        // MARK: - 报告有内容但这个症状没有相关条目

        print("\n== 没有相关条目：采集是好的，结论是无法判断 ==")

        let unrelatedProvider = FakeReportProvider(.report(makeReport([
            [makeItem("sw.os", .info, value: "27.2"), makeItem("sw.host", .info, value: "MacBook Pro")]
        ])))
        let unrelatedOutcome = await runner.run(symptom: .disk, provider: unrelatedProvider)

        checkEqual("没有相关条目时只采集一次", unrelatedProvider.callCount, 1)
        check("没有相关条目仍然是完成态", unrelatedOutcome.hasResult)
        checkEqual("结论是无法判断而不是空报告",
                   unrelatedOutcome.result?.verdict,
                   .undetermined(reason: "现有报告里没有与这个问题相关的检查项。"))
        checkEqual("没有相关条目时没有报错文案", unrelatedOutcome.problemText, nil)

        // MARK: - 读不到的数据

        print("\n== 读不到的数据不会被当成正常 ==")

        let partialProvider = FakeReportProvider(.report(makeReport([
            [
                DiagnosticItem(id: "hw.memory_usage", title: "内存使用率",
                               value: "无法读取（memory_pressure 超时）", severity: .info),
                makeItem("hw.swap", .info, value: "3%")
            ]
        ])))
        let partialOutcome = await runner.run(symptom: .memory, provider: partialProvider)
        checkEqual("部分读不到时结论是无法完整判断",
                   partialOutcome.result?.verdict,
                   .incomplete(checkedCount: 1, unreadableCount: 1))
        check("部分读到时不算健康", !(partialOutcome.result?.verdict.isHealthy ?? true))
        checkEqual("读不到的 id 带到结果里",
                   partialOutcome.result?.unreadableItemIDs, ["hw.memory_usage"])

        // MARK: - 状态语义

        print("\n== 状态语义 ==")

        let outcomes: [DiagnosticFocusRunOutcome] = [
            healthyOutcome,
            .emptyReport,
            .failed(reason: "x"),
            .cancelled
        ]
        checkEqual("只有完成态带结果", outcomes.map(\.hasResult),
                   [true, false, false, false])
        checkEqual("只有失败态有失败原因", outcomes.map { $0.failureReason != nil },
                   [false, false, true, false])
        checkEqual("取消态不给报错文案", outcomes.map { $0.problemText != nil },
                   [false, true, true, false])

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
