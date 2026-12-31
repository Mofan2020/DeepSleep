//
//  ControlAutomationHandlers.swift
//  Deep Sleep
//
//  控制接口：自动化规则、定时命令、每周重启、应用退出后自动重启。
//  对应界面：自动化页（AutomationView）。
//

import Foundation

/// 把参数里的 trigger 对象转成 RuleTrigger。
/// 形状：{"type":"time_window","start":"09:00","end":"18:00","weekdays":[1,2,3,4,5]}
///      {"type":"power_source","on_ac":true}
///      {"type":"app_running","bundle_id":"com.example.app","display_name":"示例"}
/// weekdays 用 0=周日 … 6=周六，与 AutomationEngine 的判定一致。
func controlParseTrigger(_ raw: JSONValue?) throws -> RuleTrigger {
    guard let raw, let type = raw.optString("type") else {
        throw ControlError.invalidParams("需要 trigger 对象，type 为 time_window / power_source / app_running")
    }
    switch type {
    case "time_window":
        let start = try controlParseClockMinutes(raw, key: "start")
        let end = try controlParseClockMinutes(raw, key: "end")
        let weekdays = Set(raw.optIntArray("weekdays") ?? [])
        guard weekdays.allSatisfy({ (0...6).contains($0) }) else {
            throw ControlError.invalidParams("weekdays 只能包含 0 到 6（0=周日 … 6=周六）")
        }
        return .timeWindow(startMinutes: start, endMinutes: end, weekdays: weekdays)
    case "power_source":
        return .powerSource(onAC: raw.boolValue("on_ac", default: true))
    case "app_running":
        let bundleID = try raw.reqString("bundle_id")
        let name = raw.optString("display_name") ?? bundleID
        return .appRunning(bundleIdentifier: bundleID, displayName: name)
    default:
        throw ControlError.invalidParams("未知的 trigger.type：\(type)")
    }
}

/// 读取时刻：`start_minutes`（0…1439）或 `start`（"HH:mm"）。
func controlParseClockMinutes(_ params: JSONValue, key: String) throws -> Int {
    if let minutes = params.optInt("\(key)_minutes") {
        guard (0..<1440).contains(minutes) else {
            throw ControlError.invalidParams("\(key)_minutes 需要在 0 到 1439 之间")
        }
        return minutes
    }
    if let raw = params.optString(key) {
        let parts = raw.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
              (0..<24).contains(hour), (0..<60).contains(minute) else {
            throw ControlError.invalidParams("无法解析 \(key) 的时间「\(raw)」，请用 HH:mm")
        }
        return hour * 60 + minute
    }
    throw ControlError.invalidParams("需要 \(key)（HH:mm）或 \(key)_minutes")
}

extension ControlRouter {

    func registerAutomationHandlers() {

        // MARK: 自动化规则

        register("automation_rules_list") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            let engine = controller.automation
            return .object([
                "rules": .array(engine.rules.map { ControlJSON.encode($0) }),
                "satisfied_rule_ids": .array(engine.satisfiedRuleIDs.map { .string($0.uuidString) }),
                "is_running": .bool(engine.isRunning)
            ])
        }

        register("automation_rule_add") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let name = try params.reqString("name")
            let trigger = try controlParseTrigger(params["trigger"])
            let assertions = Set((params.optStringArray("assertions") ?? []).compactMap { AssertionKind.fromCLIName($0) })
            var rule = AutomationRule(name: name, trigger: trigger, assertions: assertions)
            if let enabled = params["enabled"]?.boolValue { rule.isEnabled = enabled }
            if let notify = params["notify_on_satisfied"]?.boolValue { rule.notifyOnSatisfied = notify }
            if let scheduling = params["trigger_scheduling"]?.boolValue { rule.triggerScheduling = scheduling }
            controller.automation.add(rule)
            return ControlJSON.encode(rule)
        }

        register("automation_rule_update") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let id = try controlUUID(params, key: "id")
            let engine = controller.automation
            guard let existing = engine.rules.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到自动化规则 \(id.uuidString)")
            }
            var rule = existing
            if let name = params.optString("name") { rule.name = name }
            if let enabled = params["enabled"]?.boolValue { rule.isEnabled = enabled }
            if let rawTrigger = params["trigger"] { rule.trigger = try controlParseTrigger(rawTrigger) }
            if let rawAssertions = params.optStringArray("assertions") {
                rule.assertions = Set(rawAssertions.compactMap { AssertionKind.fromCLIName($0) })
            }
            if let notify = params["notify_on_satisfied"]?.boolValue { rule.notifyOnSatisfied = notify }
            if let scheduling = params["trigger_scheduling"]?.boolValue { rule.triggerScheduling = scheduling }
            engine.update(rule)
            return ControlJSON.encode(rule)
        }

        register("automation_rule_remove") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let id = try controlUUID(params, key: "id")
            if let rule = controller.automation.rules.first(where: { $0.id == id }) {
                controller.automation.remove(rule)
            }
            return .object(["removed": .string(id.uuidString)])
        }

        register("automation_rule_toggle") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let id = try controlUUID(params, key: "id")
            let enabled = try params.reqBool("enabled")
            let engine = controller.automation
            guard let rule = engine.rules.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到自动化规则 \(id.uuidString)")
            }
            if rule.isEnabled != enabled {
                engine.toggleEnabled(rule)
            }
            return .object(["id": .string(id.uuidString), "enabled": .bool(enabled)])
        }

        register("automation_evaluate") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            controller.automation.evaluate()
            let engine = controller.automation
            return .object([
                "satisfied_rule_ids": .array(engine.satisfiedRuleIDs.map { .string($0.uuidString) }),
                "rule_assertions": controlAssertionArray(controller.ruleAssertions)
            ])
        }

        // MARK: 定时命令（cron）

        register("scheduled_commands_list") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            let entries = ScheduledCommand.shared.allEntries
            return .object(["entries": .array(entries.map { ControlJSON.encode($0) })])
        }

        register("scheduled_command_upsert") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let name = try params.reqString("name")
            let command = try params.reqString("command")
            let cron = try params.reqString("cron")
            if case .failure(let error) = ScheduledCommand.validate(cron) {
                throw ControlError.invalidParams("cron 格式不对：\(error.description)")
            }
            let existingID = params.optString("id").flatMap { UUID(uuidString: $0) }
            var lastRunAt: Date?
            if let existingID, let existing = ScheduledCommand.shared.allEntries.first(where: { $0.id == existingID }) {
                lastRunAt = existing.lastRunAt
            }
            var entry = ScheduledCommand.Entry(
                id: existingID ?? UUID(),
                name: name,
                command: command,
                cron: cron,
                isEnabled: params.boolValue("enabled", default: true),
                lastRunAt: lastRunAt)
            entry.isEnabled = params.boolValue("enabled", default: existingID != nil)
            ScheduledCommand.shared.upsert(entry)
            return ControlJSON.encode(entry)
        }

        register("scheduled_command_remove") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let id = try controlUUID(params, key: "id")
            ScheduledCommand.shared.remove(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        // MARK: 每周重启

        register("weekly_restart_get") { _ in
            let manager = WeeklyRestartManager.shared
            let config = manager.current
            return .object([
                "enabled": .bool(config.enabled),
                "weekday": .number(Double(config.weekday)),
                "weekday_name": .string(manager.weekdayName(config.weekday)),
                "hour": .number(Double(config.hour)),
                "minute": .number(Double(config.minute))
            ])
        }

        register("weekly_restart_set") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let manager = WeeklyRestartManager.shared
            var config = manager.current
            if let enabled = params["enabled"]?.boolValue { config.enabled = enabled }
            if let weekday = params.optInt("weekday") {
                guard (0...6).contains(weekday) else {
                    throw ControlError.invalidParams("weekday 只能是 0 到 6（0=周日）")
                }
                config.weekday = weekday
            }
            if let hour = params.optInt("hour") {
                guard (0...23).contains(hour) else { throw ControlError.invalidParams("hour 只能是 0 到 23") }
                config.hour = hour
            }
            if let minute = params.optInt("minute") {
                guard (0...59).contains(minute) else { throw ControlError.invalidParams("minute 只能是 0 到 59") }
                config.minute = minute
            }
            manager.current = config
            var message: JSONValue = .null
            if config.enabled {
                switch await manager.apply() {
                case .success(let text): message = .string(text)
                case .failure(let error): message = .string("\(error)")
                }
            }
            return .object([
                "enabled": .bool(config.enabled),
                "weekday": .number(Double(config.weekday)),
                "hour": .number(Double(config.hour)),
                "minute": .number(Double(config.minute)),
                "message": message
            ])
        }

        // MARK: 应用退出后自动重启

        register("app_restart_targets_list") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            let targets = AppRestartWatcher.shared.allTargets
            return .object(["targets": .array(targets.map { ControlJSON.encode($0) })])
        }

        register("app_restart_target_upsert") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let bundleID = try params.reqString("bundle_id")
            let existingID = params.optString("id").flatMap { UUID(uuidString: $0) }
            let displayName = params.optString("display_name") ?? bundleID
            let command = params.optString("command") ?? ""
            let enabled = params.boolValue("enabled", default: true)
            let target = AppRestartWatcher.Target(
                id: existingID ?? UUID(),
                bundleIdentifier: bundleID,
                displayName: displayName,
                command: command,
                isEnabled: enabled)
            AppRestartWatcher.shared.upsert(target)
            return ControlJSON.encode(target)
        }

        register("app_restart_target_remove") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let id = try controlUUID(params, key: "id")
            AppRestartWatcher.shared.remove(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("app_restart_candidates") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            let items = AppRestartWatcher.runningApplications()
            return .object(["candidates": .array(items.map { item in
                .object(["bundle_id": .string(item.bundleIdentifier), "name": .string(item.name)])
            })])
        }
    }
}
