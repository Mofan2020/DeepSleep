//
//  SchedulingStore.swift
//  Deep Sleep
//
//  智能进程调度的配置存储：用户规则 + 内置安全规则 + 开关。
//
//  持久化用 UserDefaults 的 JSON 形式，与 `MonitorConfig` 同一套做法。
//  存到**独立的 suite**里是刻意的：调度配置跟监控配置不是一回事，
//  混在一起的话，测试里写调度规则会顺手把用户的监控阈值冲掉。
//
//

import Foundation

/// 智能进程调度的持久化配置。
struct SchedulingConfig: Codable, Equatable, Sendable {

    /// 总开关。用户关掉时，调度器完全不动任何进程。
    var isEnabled: Bool
    /// 评估间隔（秒）。
    var intervalSeconds: Int
    /// 用户规则。
    var userRules: [SchedulingRule]
    /// 内置安全规则。
    var safetyRules: [SafetyRule]

    static let `default` = SchedulingConfig(
        isEnabled: false,
        intervalSeconds: 60,
        userRules: [],
        safetyRules: SchedulingConfig.defaultSafetyRules()
    )

    /// 内置安全规则的出厂值。
    ///
    /// 默认全是**关**的 —— 除了「保护前台应用」和两条限制。
    /// 理由：自动降权会改变用户程序的调度行为，这个副作用必须由用户
    /// 明确打开，不能默认就在替用户做决定。
    ///
    /// 三条限制类规则默认开着，因为它们是**刹车**不是油门：
    /// 关掉它们只会让调度更激进，不会更安全。
    static func defaultSafetyRules() -> [SafetyRule] {
        [
            SafetyRule(kind: .lowerTopCPUConsumer, isEnabled: false, threshold: 85),
            SafetyRule(kind: .lowerTopMemoryConsumer, isEnabled: false, threshold: 88),
            SafetyRule(kind: .lowerOnHighLoadAverage, isEnabled: false, threshold: 1),
            SafetyRule(kind: .protectForegroundApp, isEnabled: true, threshold: 0),
            SafetyRule(kind: .limitLoweringDepth, isEnabled: true, threshold: 10),
            SafetyRule(kind: .limitProcessesPerRound, isEnabled: true, threshold: 3)
        ]
    }
}

/// 调度配置的读写入口。
@MainActor
final class SchedulingStore: ObservableObject {

    static let shared = SchedulingStore()

    @Published private(set) var config: SchedulingConfig

    private static let storageKey = "processScheduling.v1"

    /// 测试用的存储位置覆盖。生产环境永远是 `.standard`。
    private static let defaultsOverride: UserDefaults? = {
        if let suite = ProcessInfo.processInfo.environment["DEEPSLEEP_SCHEDULING_SUITE"],
           !suite.isEmpty,
           let suiteDefaults = UserDefaults(suiteName: suite) {
            return suiteDefaults
        }
        return nil
    }()

    static var storage: UserDefaults { defaultsOverride ?? .standard }

    private init() {
        config = Self.load()
    }

    // MARK: - 读写

    private static func load() -> SchedulingConfig {
        guard let data = storage.data(forKey: storageKey) else {
            return .default
        }
        guard let decoded = try? JSONDecoder().decode(SchedulingConfig.self, from: data) else {
            return .default
        }
        // 补齐新增的安全规则种类。老存档里没有的那几条要补上默认值，
        // 否则用户升级后「保护前台应用」这类刹车就没了。
        return decoded.mergedWithDefaults()
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(config) else { return }
        Self.storage.set(data, forKey: Self.storageKey)
    }

    // MARK: - 便捷访问

    var isEnabled: Bool { config.isEnabled }
    var intervalSeconds: Int { config.intervalSeconds }
    var userRules: [SchedulingRule] { config.userRules }
    var safetyRules: [SafetyRule] { config.safetyRules }

    /// 某条安全规则（不管开没开）。
    func safetyRule(_ kind: SafetyRule.Kind) -> SafetyRule? {
        config.safetyRules.first { $0.kind == kind }
    }

    // MARK: - 修改

    func setEnabled(_ enabled: Bool) {
        config.isEnabled = enabled
        save()
    }

    func setInterval(_ seconds: Int) {
        config.intervalSeconds = max(15, min(3600, seconds))
        save()
    }

    /// 加一条用户规则。
    func addUserRule(_ rule: SchedulingRule) {
        config.userRules.append(rule)
        save()
    }

    /// 改一条用户规则。
    func updateUserRule(_ rule: SchedulingRule) {
        guard let index = config.userRules.firstIndex(where: { $0.id == rule.id }) else { return }
        config.userRules[index] = rule
        save()
    }

    /// 删一条用户规则。
    func removeUserRule(id: UUID) {
        config.userRules.removeAll { $0.id == id }
        save()
    }

    /// 改一条安全规则的开关或阈值。
    func updateSafetyRule(kind: SafetyRule.Kind, isEnabled: Bool? = nil, threshold: Double? = nil) {
        guard let index = config.safetyRules.firstIndex(where: { $0.kind == kind }) else { return }
        if let isEnabled { config.safetyRules[index].isEnabled = isEnabled }
        if let threshold { config.safetyRules[index].threshold = threshold }
        save()
    }

    /// 把安全规则恢复成出厂值。
    func resetSafetyRules() {
        config.safetyRules = SchedulingConfig.defaultSafetyRules()
        save()
    }
}

// MARK: - 存档补齐

extension SchedulingConfig {

    /// 补齐存档里缺失的安全规则种类。
    ///
    /// 为什么需要：新增一条安全规则种类时，老存档里根本没有它的记录。
    /// 如果直接按存档跑，这条规则就等于「不存在」——
    /// 它的默认值（尤其是「保护前台应用」这种刹车）会静默消失。
    ///
    /// 补齐时**保留存档里已有的值**，只加缺失的种类。
    func mergedWithDefaults() -> SchedulingConfig {
        var merged = self
        var existingKinds = Set(merged.safetyRules.map(\.kind))
        for rule in SchedulingConfig.defaultSafetyRules()
        where !existingKinds.contains(rule.kind) {
            merged.safetyRules.append(rule)
            existingKinds.insert(rule.kind)
        }
        return merged
    }
}
