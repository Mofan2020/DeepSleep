//
//  DevToolsConfig.swift
//  Deep Sleep
//
//  配置字段的校验、默认值合并与读取工具。
//  UI 表单、服务启动前检查都用同一套规则，避免「界面能填、启动报错」。
//

import Foundation

public enum DevConfigValidation {

    public static func issue(for value: DevConfigValue, field: DevConfigField) -> String? {
        switch field.type {
        case .text, .textArea, .secret:
            if field.required && value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.f("{0} 不能为空", field.title)
            }
            return nil

        case .port:
            guard let port = value.intValue, DevToolPathSanitizer.isValidPort(port) else {
                return L10n.f("{0} 必须是 1–65535 之间的端口", field.title)
            }
            return nil

        case .integer(let min, let max):
            guard let number = value.intValue else {
                return L10n.f("{0} 必须是整数", field.title)
            }
            if let min, number < min {
                return L10n.f("{0} 不能小于 {1}", field.title, min)
            }
            if let max, number > max {
                return L10n.f("{0} 不能大于 {1}", field.title, max)
            }
            return nil

        case .toggle:
            let ok: Bool
            switch value {
            case .bool: ok = true
            case .string(let raw):
                let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ok = ["1", "true", "yes", "on", "0", "false", "no", "off"].contains(lower)
            case .int: ok = true
            }
            return ok ? nil : L10n.f("{0} 必须是开关值", field.title)

        case .select(let options):
            let current = value.stringValue
            if options.contains(where: { $0.value == current }) { return nil }
            return L10n.f("{0} 的取值不在允许范围内", field.title)

        case .filePath, .directoryPath:
            if field.required && value.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return L10n.f("{0} 不能为空", field.title)
            }
            return nil
        }
    }

    public static func issues(values: [String: DevConfigValue], schema: DevConfigSchema) -> [String] {
        var result: [String] = []
        for field in schema.fields {
            let value = values[field.key] ?? field.defaultValue
            if let issue = issue(for: value, field: field) {
                result.append(issue)
            }
        }
        return result
    }

    public static func validate(values: [String: DevConfigValue], schema: DevConfigSchema) throws {
        let found = issues(values: values, schema: schema)
        if !found.isEmpty { throw DevToolsError.validation(found) }
    }

    /// 存档里的值 + schema 默认值合并；存档里出现 schema 之外的键也保留（向后兼容/原始配置用）。
    public static func resolvedValues(installation: DevInstallation, schema: DevConfigSchema) -> [String: DevConfigValue] {
        var values = installation.config
        for (key, value) in schema.defaults() where values[key] == nil {
            values[key] = value
        }
        return values
    }

    public static func resolvedValues(config: [String: DevConfigValue], schema: DevConfigSchema) -> [String: DevConfigValue] {
        var values = config
        for (key, value) in schema.defaults() where values[key] == nil {
            values[key] = value
        }
        return values
    }
}

/// 配置读取小工具：给字段提供带默认值的取值。
public struct DevConfigReader: Sendable {
    public let values: [String: DevConfigValue]

    public init(_ values: [String: DevConfigValue]) {
        self.values = values
    }

    public func string(_ key: String, _ fallback: String = "") -> String {
        values[key]?.stringValue ?? fallback
    }

    public func int(_ key: String, _ fallback: Int = 0) -> Int {
        values[key]?.intValue ?? fallback
    }

    public func bool(_ key: String, _ fallback: Bool = false) -> Bool {
        values[key]?.boolValue ?? fallback
    }
}
