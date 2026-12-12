//
//  DiagnosticFocusRunner.swift
//  Deep Sleep
//
//  针对性排查的执行协调器：要一次完整报告 → 交给 D1 的聚焦层 → 给出可渲染的结果。
//
//  为什么单独一层，而不是在页面里直接 `await DeviceDiagnostics.collectReport()`
//  再调 `DiagnosticFocus.focus`：
//
//  1. **错误、空结果、取消必须能被区分。** 页面自己写的话，很容易写成
//     「拿到报告就渲染」——采集失败、报告为空、任务被取消三种情况会一起掉进
//     「没有结果」的分支，界面上看起来跟「全部正常」没区别。三种状态在这里
//     各自是一种 outcome，页面只能显式处理。
//  2. **一次运行只采集一次。** 症状过滤是在采回来的报告上做的，不是按症状分别
//     采集（见 docs/notes.md：首版不拆选择性采集）。这一条由结构保证 ——
//     这里只有一处 `provider.collectReport()` 调用。
//  3. **可测。** 提供器是注入的，测试用假提供器就能断言「只调用一次」「抛错不
//     伪装成正常」「取消不算失败也不算正常」，不必真跑几十条系统命令。
//
//  生产环境由页面把 `DeviceDiagnostics.collectReport()` 包成提供器注入
//  （见 DeepSleep/Views/DiagnosticsView.swift 的 LiveDiagnosticReportProvider）。
//  本文件**故意不引用采集层**：引用了测试就得把 DeviceDiagnostics 与它的一串依赖
//  （特权助手客户端、ExternalCommand、ThermalMonitor…）全部编进来。
//  这里也不复制任何采集命令或阈值。
//

import Foundation

// MARK: - 报告提供器

/// 「跑一次完整采集」的抽象。
///
/// 实现方（生产环境是页面里那个 `LiveDiagnosticReportProvider`）应当直接调用
/// `DeviceDiagnostics.collectReport()`，失败时抛错 —— 不要自己造一份空报告
/// 糊过去，那会让「采集失败」和「这台机器什么都读不到」变得无法区分。
public protocol DiagnosticFocusReportProvider {
    func collectReport() async throws -> DiagnosticReport
}

// MARK: - 运行结果

/// 一次针对性排查的结果。
///
/// 四种状态互斥，没有「未知」以外的兜底：任何一条都不允许被界面当成「正常」——
/// 只有 `.completed` 里带着的结论可能是正常。
public enum DiagnosticFocusRunOutcome: Equatable {

    /// 采到了报告，并且做完了聚焦。结论在 `result.verdict` 里。
    case completed(DiagnosticFocusResult)

    /// 采集成功但报告一条都没有。
    ///
    /// 什么情况下会发生：采集层整块失效（例如命令全被拦），而扩展层也没读到东西。
    /// 这不是「这台机器一切正常」，是「什么都没查到」。
    case emptyReport

    /// 采集失败。`reason` 是给人看的原因，已包含底层错误描述。
    case failed(reason: String)

    /// 运行被取消（用户切走页面、或者按了取消）。
    case cancelled

    /// 聚焦结果。只有 `.completed` 有。
    public var result: DiagnosticFocusResult? {
        if case .completed(let result) = self { return result }
        return nil
    }

    /// 失败原因。只有 `.failed` 有。
    public var failureReason: String? {
        if case .failed(let reason) = self { return reason }
        return nil
    }

    /// 有没有拿到可渲染的结论。
    public var hasResult: Bool { result != nil }

    /// 失败或空结果时给人看的一句话。取消返回 nil（取消不需要报错）。
    public var problemText: String? {
        switch self {
        case .completed:
            return nil
        case .emptyReport:
            return L10n.t("这次采集没有拿到任何检查结果，无法判断。")
        case .failed(let reason):
            return reason
        case .cancelled:
            return nil
        }
    }
}

// MARK: - 协调器

/// 针对性排查的协调器。无状态：每次 `run` 都是一次独立运行。
public struct DiagnosticFocusRunner {

    public init() {}

    /// 跑一次针对性排查。
    ///
    /// - Parameters:
    ///   - symptom: 用户选的问题。
    ///   - provider: 报告提供器。整个运行只会调用它一次。
    /// - Returns: 四种互斥状态之一。
    public func run(symptom: DiagnosticSymptom,
                    provider: DiagnosticFocusReportProvider) async -> DiagnosticFocusRunOutcome {
        // 已经被取消就别再启动采集：多跑一次几十条命令只是浪费，
        // 而且结果没人要。
        if Task.isCancelled { return .cancelled }

        let report: DiagnosticReport
        do {
            report = try await provider.collectReport()
        } catch is CancellationError {
            // Swift 并发的取消错误不是「采集失败」，界面上不该出现红色报错。
            return .cancelled
        } catch {
            // 等采集的过程中被取消时，底层可能抛的是别的错误（socket 断开之类），
            // 这里以任务自身的取消状态为准，避免把「用户取消」显示成失败。
            if Task.isCancelled { return .cancelled }
            let description = error.localizedDescription
            if description.isEmpty {
                return .failed(reason: L10n.t("采集诊断报告失败，原因未知。"))
            }
            return .failed(reason: L10n.f("采集诊断报告失败：{0}", description))
        }

        if Task.isCancelled { return .cancelled }

        // 空报告与「没有相关条目」是两件事：
        //   空报告 → 这次什么都没采到，结论无从谈起；
        //   有报告但没有相关条目 → 采集是好的，只是这个症状没有对应检查项（D1 给 undetermined）。
        guard !report.allItems.isEmpty else { return .emptyReport }

        return .completed(DiagnosticFocus.focus(report, on: symptom))
    }
}
