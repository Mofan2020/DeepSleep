//
//  ControlSystemHandlers.swift
//  Deep Sleep
//
//  控制接口：保持清醒、电源设置、倒计时、计划唤醒、服务器模式、助手与偏好项。
//  对应界面：总览 / 保持清醒(ControlView) / 电源设置 / 计划(ScheduleView) /
//  服务器模式 / 设置相关。
//

import Foundation

// MARK: - 共用编码

func controlAssertionArray(_ kinds: Set<AssertionKind>) -> JSONValue {
    .array(kinds.map(\.rawValue).sorted().map { .string($0) })
}

func controlHelperStateJSON(_ state: HelperState) -> JSONValue {
    switch state {
    case .unknown:
        return .object(["state": .string("unknown")])
    case .notInstalled:
        return .object(["state": .string("not_installed")])
    case .installedNotRunning(let detail):
        return .object(["state": .string("installed_not_running"), "detail": .string(detail)])
    case .ready(let version):
        return .object(["state": .string("ready"), "version": .number(Double(version))])
    case .versionMismatch(let helper, let app):
        return .object([
            "state": .string("version_mismatch"),
            "helper_version": .number(Double(helper)),
            "app_version": .number(Double(app))
        ])
    case .failed(let message):
        return .object(["state": .string("failed"), "detail": .string(message)])
    }
}

func controlServerModePhaseName(_ phase: ServerModeIdlePolicy.Phase) -> String {
    switch phase {
    case .off: return "off"
    case .starting: return "starting"
    case .locked: return "locked"
    case .waitingForIdle: return "waiting_for_idle"
    }
}

extension ControlRouter {

    func registerSystemHandlers() {

        register("ping") { _ in
            .object([
                "pong": .bool(true),
                "app": .string("Deep Sleep"),
                "methods": .number(Double(self.handlers.count))
            ])
        }

        // MARK: 状态

        register("status") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            let mode = ServerModeController.shared
            var out: [String: JSONValue] = [:]
            out["summary"] = .string(controller.statusSummary)
            out["sleep_disabled"] = .bool(controller.sleepDisabled)
            out["manual_assertions"] = controlAssertionArray(controller.manualAssertions)
            out["rule_assertions"] = controlAssertionArray(controller.ruleAssertions)
            out["active_assertions"] = controlAssertionArray(controller.activeAssertions)
            out["hold_deadline"] = ControlJSON.date(controller.holdDeadline)
            out["countdown_deadline"] = ControlJSON.date(controller.countdownDeadline)
            out["scheduled_wake"] = ControlJSON.date(controller.scheduledWake)
            out["server_mode_phase"] = .string(controlServerModePhaseName(mode.phase))
            out["server_mode_active"] = .bool(mode.phase.isActive)
            out["helper"] = controlHelperStateJSON(controller.helperState)
            out["helper_ready"] = .bool(controller.helperState.isReady)
            out["preserves_state_on_exit"] = .bool(controller.preservesStateOnExit)
            out["require_confirmation_per_action"] = .bool(controller.requireConfirmationPerAction)
            out["log_retention_count"] = .number(Double(controller.logRetentionCount))
            out["log_retention_days"] = .number(Double(controller.logRetentionDays))
            out["auto_start"] = .bool(AutoStartManager.isEnabled)
            return .object(out)
        }

        // MARK: 保持清醒

        register("hold") { params in
            let controller = SleepController.shared
            await controller.ensureReady()

            let rawKinds: [String]
            if let list = params.optStringArray("kinds"), !list.isEmpty {
                rawKinds = list
            } else if let single = params.optString("kind"), !single.isEmpty {
                rawKinds = single.split(separator: ",").map { String($0) }
            } else {
                rawKinds = ["idle-system"]
            }
            let normalized = rawKinds.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            let minutes = params.optInt("minutes")

            // all / lid / clamshell 与界面「完全禁止系统睡眠」等价（合盖也不睡）。
            if normalized.contains(where: { ["all", "lid", "clamshell"].contains($0) }) {
                try await controlRequireNoBiometricPrompt(controller: controller)
                await controller.setSleepDisabled(true)
                guard controller.sleepDisabled else {
                    throw ControlError.failed("完全禁止系统睡眠没有生效，需要先在应用里启用完全控制")
                }
                return .object([
                    "sleep_disabled": .bool(true),
                    "applied": .array([.string("sleepDisabled")]),
                    "rejected": .array([])
                ])
            }

            let kinds = Set(normalized.compactMap { AssertionKind.fromCLIName($0) })
            guard !kinds.isEmpty else {
                throw ControlError.invalidParams("无法识别的保持类型：\(rawKinds.joined(separator: "、"))。可用 idle-system / display / system / disk-idle / all")
            }
            let result = await controller.hold(assertions: kinds, minutes: minutes)
            var out: [String: JSONValue] = [
                "applied": .array(result.applied.map { .string($0.rawValue) }),
                "rejected": .array(result.rejected.map { .string($0.rawValue) })
            ]
            if let minutes { out["minutes"] = .number(Double(minutes)) }
            if result.applied.isEmpty {
                throw ControlError.failed("没有生效：\(result.rejected.map(\.title).joined(separator: "、"))（需要完全控制或授权被拒绝）")
            }
            return .object(out)
        }

        register("release") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            await controller.releaseAllAssertions()
            return .object(["released": .bool(true)])
        }

        register("sleep_now") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            await controller.sleepNow()
            return .object(["requested": .bool(true)])
        }

        register("set_sleep_disabled") { params in
            let enabled = try params.reqBool("enabled")
            let controller = SleepController.shared
            await controller.ensureReady()
            try await controlRequireNoBiometricPrompt(controller: controller)
            await controller.setSleepDisabled(enabled)
            guard controller.sleepDisabled == enabled else {
                throw ControlError.failed(enabled
                    ? "没有开启成功：需要先在应用里启用完全控制"
                    : "没有关闭成功：需要先在应用里启用完全控制")
            }
            return .object(["sleep_disabled": .bool(controller.sleepDisabled)])
        }

        register("set_assertion") { params in
            let rawKind = try params.reqString("kind")
            guard let kind = AssertionKind.fromCLIName(rawKind) else {
                throw ControlError.invalidParams("未知的保持类型：\(rawKind)")
            }
            let enabled = try params.reqBool("enabled")
            let controller = SleepController.shared
            await controller.ensureReady()
            await controller.setAssertion(kind, enabled: enabled)
            if enabled, !controller.isManual(kind) {
                throw ControlError.failed("「\(kind.title)」没有生效（需要完全控制或授权被拒绝）")
            }
            return .object([
                "kind": .string(kind.rawValue),
                "enabled": .bool(controller.isManual(kind)),
                "manual_assertions": controlAssertionArray(controller.manualAssertions)
            ])
        }

        // MARK: 倒计时睡眠

        register("countdown_start") { params in
            let minutes = try params.reqInt("minutes")
            guard minutes > 0, minutes <= 24 * 60 else {
                throw ControlError.invalidParams("minutes 需要在 1 到 1440 之间")
            }
            let controller = SleepController.shared
            await controller.ensureReady()
            controller.startCountdown(minutes: minutes)
            return .object([
                "countdown_deadline": ControlJSON.date(controller.countdownDeadline),
                "minutes": .number(Double(minutes))
            ])
        }

        register("countdown_cancel") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            controller.cancelCountdown()
            return .object(["countdown_deadline": .null])
        }

        // MARK: 计划唤醒

        register("schedule_wake") { params in
            let date = try ControlDateParser.date(from: params)
            let note = params.optString("note") ?? ""
            let controller = SleepController.shared
            await controller.ensureReady()
            let result = await ScheduledWakeManager.shared.scheduleOnce(at: date, note: note)
            switch result {
            case .success(let entry):
                return ControlJSON.encode(entry)
            case .failure(let error):
                throw ControlError.failed(error.errorDescription ?? "定时唤醒失败")
            }
        }

        register("schedule_wake_repeating") { params in
            guard let rawWeekdays = params.optIntArray("weekdays"), !rawWeekdays.isEmpty else {
                throw ControlError.invalidParams("需要 weekdays（1=周日 … 7=周六 的整数数组）")
            }
            let invalid = rawWeekdays.filter { !(1...7).contains($0) }
            guard invalid.isEmpty else {
                throw ControlError.invalidParams("weekdays 只能是 1 到 7（1=周日）")
            }
            guard let rawTime = params.optString("time"), let time = ControlDateParser.parse(rawTime) else {
                throw ControlError.invalidParams("需要 time（HH:mm）")
            }
            let note = params.optString("note") ?? ""
            let controller = SleepController.shared
            await controller.ensureReady()
            let result = await ScheduledWakeManager.shared.scheduleRepeating(
                weekdays: Set(rawWeekdays), timeOfDay: time, note: note)
            switch result {
            case .success(let entry):
                return ControlJSON.encode(entry)
            case .failure(let error):
                throw ControlError.failed(error.errorDescription ?? "定时唤醒失败")
            }
        }

        register("wake_schedules_list") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            let manager = ScheduledWakeManager.shared
            await manager.refresh()
            return .object([
                "entries": .array(manager.entries.map { ControlJSON.encode($0) }),
                "system_events": .array(manager.systemEvents.map { event in
                    .object([
                        "kind": .string(event.kind),
                        "date": ControlJSON.date(event.date),
                        "time_of_day": ControlJSON.date(event.timeOfDay),
                        "owner": .string(event.owner),
                        "owned_by_deep_sleep": .bool(event.isOwnedByDeepSleep)
                    ])
                })
            ])
        }

        register("cancel_wake") { params in
            let id = try controlUUID(params, key: "id")
            let controller = SleepController.shared
            await controller.ensureReady()
            let result = await ScheduledWakeManager.shared.cancel(id: id)
            switch result {
            case .success:
                return .object(["cancelled": .string(id.uuidString)])
            case .failure(let error):
                throw ControlError.failed(error.errorDescription ?? "定时唤醒失败")
            }
        }

        // MARK: 服务器模式

        register("server_mode") { params in
            let enabled = try params.reqBool("enabled")
            let controller = SleepController.shared
            await controller.ensureReady()
            try await controlRequireNoBiometricPrompt(controller: controller)
            await controller.setServerMode(enabled)
            let phase = ServerModeController.shared.phase
            guard phase.isActive == enabled else {
                throw ControlError.failed(enabled
                    ? "服务器模式没有开启：需要完全控制，或系统拒绝"
                    : "服务器模式没有关闭")
            }
            return .object(["enabled": .bool(phase.isActive), "phase": .string(controlServerModePhaseName(phase))])
        }

        register("server_mode_config") { params in
            let mode = ServerModeController.shared
            if let minutes = params.optInt("idle_threshold_minutes") {
                guard (1...60).contains(minutes) else {
                    throw ControlError.invalidParams("idle_threshold_minutes 需要在 1 到 60 之间")
                }
                mode.idleThresholdSeconds = TimeInterval(minutes * 60)
            }
            if let rawMode = params.optString("idle_detection_mode") {
                guard let detection = IdleDetectionMode(rawValue: rawMode) else {
                    throw ControlError.invalidParams("idle_detection_mode 只能是 kernelIdle 或 eventTap")
                }
                mode.idleDetectionMode = detection
            }
            return .object([
                "idle_threshold_minutes": .number(mode.idleThresholdSeconds / 60),
                "idle_detection_mode": .string(mode.idleDetectionMode.rawValue),
                "phase": .string(controlServerModePhaseName(mode.phase)),
                "last_event": .string(mode.lastEventDescription)
            ])
        }

        // MARK: 电源设置

        register("power_settings_get") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            await controller.refreshPowerSettings()
            return .object([
                "settings": .object(controller.powerSettings.mapValues { .string($0) }),
                "prevent_disk_idle": .bool(controller.isManual(.preventDiskIdle)),
                "sleep_disabled": .bool(controller.sleepDisabled),
                "helper_ready": .bool(controller.helperState.isReady)
            ])
        }

        register("power_settings_set") { params in
            let key = try params.reqString("key")
            let value = try params.reqString("value")
            let allowedKeys: Set<String> = [
                "sleep", "displaysleep", "disksleep", "hibernatemode", "powernap", "womp",
                "ttyskeepawake", "lowpowermode", "autorestart", "lidwake", "networkoversleep"
            ]
            guard allowedKeys.contains(key) else {
                throw ControlError.invalidParams("不支持的电源设置项：\(key)")
            }
            let controller = SleepController.shared
            await controller.ensureReady()
            guard controller.helperState.isReady else {
                throw ControlError.unsupported("修改电源设置需要先启用完全控制")
            }
            try await controlRequireNoBiometricPrompt(controller: controller)
            await controller.writePowerSetting(key: key, value: value)
            await controller.refreshPowerSettings()
            return .object([
                "key": .string(key),
                "value": .string(controller.powerSettings[key] ?? ""),
                "settings": .object(controller.powerSettings.mapValues { .string($0) })
            ])
        }

        // MARK: 助手（完全控制）

        register("helper_refresh") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            await controller.refreshHelperState()
            return controlHelperStateJSON(controller.helperState)
        }

        register("helper_install") { _ in
            throw ControlError.needsUserPresence("安装助手会弹出管理员密码窗口，请在「保持清醒」页点「启用完全控制」完成。")
        }

        register("helper_uninstall") { _ in
            throw ControlError.needsUserPresence("停用完全控制会弹出管理员密码窗口并清掉助手持有的断言，请在「保持清醒」页操作。")
        }

        // MARK: 偏好项

        register("preferences_get") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            return .object([
                "preserves_state_on_exit": .bool(controller.preservesStateOnExit),
                "require_confirmation_per_action": .bool(controller.requireConfirmationPerAction),
                "log_retention_count": .number(Double(controller.logRetentionCount)),
                "log_retention_days": .number(Double(controller.logRetentionDays)),
                "auto_start": .bool(AutoStartManager.isEnabled)
            ])
        }

        register("preferences_set") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            if let value = params["preserves_state_on_exit"]?.boolValue {
                controller.preservesStateOnExit = value
            }
            if let value = params["require_confirmation_per_action"]?.boolValue {
                controller.requireConfirmationPerAction = value
            }
            if let value = params.optInt("log_retention_count") {
                controller.logRetentionCount = max(50, min(value, 5000))
            }
            if let value = params.optInt("log_retention_days") {
                controller.logRetentionDays = max(0, min(value, 365))
            }
            if let value = params["auto_start"]?.boolValue {
                do {
                    if value {
                        try AutoStartManager.enable()
                    } else {
                        try AutoStartManager.disable()
                    }
                } catch {
                    throw ControlError.failed("设置开机自启失败：\(error.localizedDescription)")
                }
            }
            return .object([
                "preserves_state_on_exit": .bool(controller.preservesStateOnExit),
                "require_confirmation_per_action": .bool(controller.requireConfirmationPerAction),
                "log_retention_count": .number(Double(controller.logRetentionCount)),
                "log_retention_days": .number(Double(controller.logRetentionDays)),
                "auto_start": .bool(AutoStartManager.isEnabled)
            ])
        }
    }
}

// MARK: - 共用校验

/// 在「每次提权操作都要求确认」打开时，MCP 发起的提权操作会触发 Touch ID 弹窗
/// —— 人不在电脑前就卡住。这种情况直接告诉调用方去界面上做。
@MainActor
func controlRequireNoBiometricPrompt(controller: SleepController) async throws {
    if controller.requireConfirmationPerAction {
        throw ControlError.needsUserPresence(
            "已开启「每次提权操作都要求确认」，此操作会弹出 Touch ID 确认。请在 Deep Sleep 界面里完成，或先在设置里关闭该选项。")
    }
}

/// 从参数里取 UUID（缺省或格式不对给出参数错误）。
func controlUUID(_ params: JSONValue, key: String) throws -> UUID {
    let raw = try params.reqString(key)
    guard let uuid = UUID(uuidString: raw) else {
        throw ControlError.invalidParams("参数「\(key)」不是合法的 UUID：\(raw)")
    }
    return uuid
}
