//
//  ControlMonitorHandlers.swift
//  Deep Sleep
//
//  控制接口：温度与风扇、告警规则、快速退出、应用未响应检测、外部活动、系统监控。
//  对应界面：散热 / 风扇 / 告警规则 / 快速退出 / 未响应检测 / 外部活动 / 系统监控。
//

import Foundation

func controlFanModeJSON(_ mode: FanMode) -> JSONValue {
    switch mode {
    case .automatic:
        return .object(["mode": .string("automatic")])
    case .fixed(let rpm):
        return .object(["mode": .string("fixed"), "rpm": .number(Double(rpm))])
    case .rule(let targetFan, let minTempC, let maxTempC):
        return .object([
            "mode": .string("rule"),
            "target_fan": .number(Double(targetFan)),
            "min_temp_c": .number(minTempC),
            "max_temp_c": .number(maxTempC)
        ])
    }
}

@MainActor
func controlFanStatusJSON() -> JSONValue {
    let controller = FanController.shared
    let fans: [JSONValue] = controller.fans.map { fan in
        .object([
            "index": .number(Double(fan.index)),
            "name": .string(fan.name),
            "current_rpm": .number(Double(fan.currentRPM)),
            "min_rpm": .number(Double(fan.minRPM)),
            "max_rpm": .number(Double(fan.maxRPM)),
            "is_manual": .bool(fan.isManual)
        ])
    }
    var modes: [String: JSONValue] = [:]
    for (index, mode) in controller.modes {
        modes[String(index)] = controlFanModeJSON(mode)
    }
    return .object([
        "enabled": .bool(controller.isEnabled),
        "disclaimer_accepted": .bool(controller.isDisclaimerAccepted),
        "is_emergency_active": .bool(controller.isEmergencyActive),
        "emergency_events": .array(controller.emergencyEvents.map { event in
            .object([
                "triggered_at": ControlJSON.date(event.triggeredAt),
                "peak_celsius": .number(event.peakCelsius),
                "released_at": ControlJSON.date(event.releasedAt)
            ])
        }),
        "fans": .array(fans),
        "modes": .object(modes),
        "last_error": controller.lastError.map { .string($0) } ?? .null
    ])
}

func controlHangSummaryJSON(_ summary: HangCheckSummary?) -> JSONValue {
    guard let summary else { return .null }
    return .object([
        "date": ControlJSON.date(summary.date),
        "scanned_count": .number(Double(summary.scannedCount)),
        "hung_count": .number(Double(summary.hungCount)),
        "probe_available": .bool(summary.probeAvailable),
        "message": .string(summary.message)
    ])
}

func controlHangConfigJSON(_ config: HangDetectionConfig) -> JSONValue {
    .object([
        "enabled": .bool(config.enabled),
        "check_background_apps": .bool(config.checkBackgroundApps),
        "ignore_system_processes": .bool(config.ignoreSystemProcesses),
        "whitelist": .array(config.whitelistBundleIDs.map { .string($0) }),
        "detection_interval_seconds": .number(Double(config.detectionIntervalSeconds))
    ])
}

extension ControlRouter {

    func registerMonitorHandlers() {

        // MARK: 温度

        register("thermal_status") { _ in
            let monitor = ThermalMonitor.shared
            var groups: [String: JSONValue] = [:]
            for (group, readings) in monitor.groupedReadings {
                groups["\(group)"] = .array(readings.map { reading in
                    .object([
                        "sensor_id": .string(reading.sensorID),
                        "celsius": .number(reading.celsius),
                        "channels": .number(Double(reading.channelCount))
                    ])
                })
            }
            var out: [String: JSONValue] = [
                "available": .bool(monitor.isAvailable),
                "hottest_celsius": monitor.hottestCelsius.map { .number($0) } ?? .null,
                "over_emergency_threshold": .bool(monitor.isOverEmergencyThreshold),
                "updated_at": ControlJSON.date(monitor.lastUpdatedAt),
                "groups": .object(groups),
                "emergency_threshold_celsius": .number(FanControl.emergencyTemperatureCelsius)
            ]
            if let snapshot = monitor.currentSnapshot {
                out["readings"] = .array(snapshot.readings.map { reading in
                    .object([
                        "sensor_id": .string(reading.sensorID),
                        "celsius": .number(reading.celsius)
                    ])
                })
            }
            let controller = FanController.shared
            out["is_emergency_active"] = .bool(controller.isEmergencyActive)
            return .object(out)
        }

        // MARK: 风扇

        register("fan_status") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            await FanController.shared.refreshFanState()
            return controlFanStatusJSON()
        }

        register("fan_set_enabled") { params in
            let enabled = try params.reqBool("enabled")
            let controller = SleepController.shared
            await controller.ensureReady()
            try await controlRequireNoBiometricPrompt(controller: controller)
            await FanController.shared.setEnabled(enabled)
            guard FanController.shared.isEnabled == enabled else {
                throw ControlError.failed(enabled
                    ? "风扇控制没有开启：需要完全控制，且已接受免责声明"
                    : "风扇控制没有关闭")
            }
            return controlFanStatusJSON()
        }

        register("fan_accept_disclaimer") { _ in
            FanController.acceptDisclaimer()
            await FanController.shared.syncDisclaimerToHelper()
            return .object(["disclaimer_accepted": .bool(FanController.shared.isDisclaimerAccepted)])
        }

        register("fan_set_mode") { params in
            let fanIndex = try params.reqInt("fan_index")
            let modeName = try params.reqString("mode")
            let controller = FanController.shared
            let sleepController = SleepController.shared
            await sleepController.ensureReady()
            guard let fan = controller.fans.first(where: { $0.index == fanIndex }) else {
                throw ControlError.invalidParams("没有编号为 \(fanIndex) 的风扇（现有：\(controller.fans.map(\.index))）")
            }
            let mode: FanMode
            switch modeName {
            case "automatic":
                mode = .automatic
            case "fixed":
                let rpm = try params.reqInt("rpm")
                let floor = max(fan.minRPM, Int(Double(fan.minRPM) * FanControl.minRpmSafetyRatio))
                guard rpm >= floor, rpm <= fan.maxRPM else {
                    throw ControlError.invalidParams("rpm 需要在 \(floor) 到 \(fan.maxRPM) 之间")
                }
                mode = .fixed(rpm: rpm)
            case "rule":
                let minTemp = try params.reqDouble("min_temp_c")
                let maxTemp = try params.reqDouble("max_temp_c")
                guard (20...88).contains(minTemp) else {
                    throw ControlError.invalidParams("min_temp_c 需要在 20 到 88 之间")
                }
                guard (21...89).contains(maxTemp) else {
                    throw ControlError.invalidParams("max_temp_c 需要在 21 到 89 之间")
                }
                guard maxTemp > minTemp else {
                    throw ControlError.invalidParams("max_temp_c 必须大于 min_temp_c")
                }
                let targetFan = params.optInt("target_fan") ?? fanIndex
                guard controller.fans.contains(where: { $0.index == targetFan }) else {
                    throw ControlError.invalidParams("target_fan 编号 \(targetFan) 不存在")
                }
                mode = .rule(targetFan: targetFan, minTempC: minTemp, maxTempC: maxTemp)
            default:
                throw ControlError.invalidParams("mode 只能是 automatic / fixed / rule")
            }
            let result = await controller.setMode(mode, for: fanIndex)
            if case .failure(let error) = result {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
            return controlFanStatusJSON()
        }

        register("fan_refresh") { _ in
            await FanController.shared.refreshFanState()
            return controlFanStatusJSON()
        }

        // MARK: 告警规则

        register("alert_rules_list") { _ in
            let engine = AlertRuleEngine.shared
            return .object([
                "rules": .array(engine.rules.map { ControlJSON.encode($0) })
            ])
        }

        register("alert_rule_add") { params in
            let rule = try controlAlertRule(from: params, existing: nil)
            AlertRuleEngine.shared.add(rule)
            return ControlJSON.encode(rule)
        }

        register("alert_rule_update") { params in
            let id = try controlUUID(params, key: "id")
            guard let existing = AlertRuleEngine.shared.rules.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到告警规则 \(id.uuidString)")
            }
            let rule = try controlAlertRule(from: params, existing: existing)
            AlertRuleEngine.shared.update(rule)
            return ControlJSON.encode(rule)
        }

        register("alert_rule_remove") { params in
            let id = try controlUUID(params, key: "id")
            AlertRuleEngine.shared.remove(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("alert_rule_toggle") { params in
            let id = try controlUUID(params, key: "id")
            let enabled = try params.reqBool("enabled")
            AlertRuleEngine.shared.setEnabled(enabled, for: id)
            return .object(["id": .string(id.uuidString), "enabled": .bool(enabled)])
        }

        // MARK: 快速退出

        register("quick_quit_status") { _ in
            let engine = QuickQuitEngine.shared
            var out: [String: JSONValue] = [
                "targets": .array(engine.targets.map { target in
                    .object([
                        "bundle_id": .string(target.bundleIdentifier),
                        "name": .string(target.name)
                    ])
                }),
                "is_running": .bool(engine.isRunning),
                "is_trigger_enabled": .bool(engine.isTriggerEnabled),
                "requires_confirmation": .bool(engine.requiresConfirmation),
                "hotkey_problem": engine.hotkeyProblem.map { .string($0) } ?? .null
            ]
            if let outcome = engine.lastOutcome {
                out["last_outcome"] = .object([
                    "date": ControlJSON.date(outcome.date),
                    "dry_run": .bool(outcome.dryRun),
                    "used_helper": .bool(outcome.usedHelper),
                    "summary": .string(outcome.summary),
                    "details": .array(outcome.details.map { .string($0) })
                ])
            } else {
                out["last_outcome"] = .null
            }
            return .object(out)
        }

        register("quick_quit_run") { params in
            let dryRun = params.boolValue("dry_run", default: false)
            let outcome = await QuickQuitEngine.shared.run(dryRun: dryRun, trigger: "MCP")
            return .object([
                "date": ControlJSON.date(outcome.date),
                "dry_run": .bool(outcome.dryRun),
                "used_helper": .bool(outcome.usedHelper),
                "summary": .string(outcome.summary),
                "details": .array(outcome.details.map { .string($0) })
            ])
        }

        register("quick_quit_target_add") { params in
            let bundleID = try params.reqString("bundle_id")
            let name = params.optString("name") ?? bundleID
            let engine = QuickQuitEngine.shared
            if !engine.targets.contains(where: { $0.bundleIdentifier == bundleID }) {
                engine.add(bundleIdentifier: bundleID, name: name)
            }
            return .object([
                "targets": .array(engine.targets.map { .string($0.bundleIdentifier) })
            ])
        }

        register("quick_quit_target_remove") { params in
            let bundleID = try params.reqString("bundle_id")
            let engine = QuickQuitEngine.shared
            if let target = engine.targets.first(where: { $0.bundleIdentifier == bundleID }) {
                engine.remove(target)
            }
            return .object([
                "targets": .array(engine.targets.map { .string($0.bundleIdentifier) })
            ])
        }

        register("quick_quit_targets_clear") { _ in
            QuickQuitEngine.shared.removeAll()
            return .object(["targets": .array([])])
        }

        register("quick_quit_settings") { params in
            let engine = QuickQuitEngine.shared
            if let enabled = params["is_trigger_enabled"]?.boolValue {
                engine.isTriggerEnabled = enabled
            }
            if let confirm = params["requires_confirmation"]?.boolValue {
                engine.requiresConfirmation = confirm
            }
            return .object([
                "is_trigger_enabled": .bool(engine.isTriggerEnabled),
                "requires_confirmation": .bool(engine.requiresConfirmation)
            ])
        }

        register("quick_quit_candidates") { _ in
            let candidates = QuickQuitEngine.shared.candidates()
            return .object([
                "candidates": .array(candidates.map { candidate in
                    .object([
                        "bundle_id": .string(candidate.bundleIdentifier),
                        "name": .string(candidate.name),
                        "is_running": .bool(candidate.isRunning)
                    ])
                })
            ])
        }

        // MARK: 应用未响应检测

        register("hang_detection_get") { _ in
            let config = HangDetectionConfig.load()
            let detector = HangDetector.shared
            return .object([
                "config": controlHangConfigJSON(config),
                "last_summary": controlHangSummaryJSON(detector.lastSummary),
                "probe_available": .bool(detector.probeAvailable)
            ])
        }

        register("hang_detection_set") { params in
            var config = HangDetectionConfig.load()
            if let enabled = params["enabled"]?.boolValue { config.enabled = enabled }
            if let background = params["check_background_apps"]?.boolValue { config.checkBackgroundApps = background }
            if let ignoreSystem = params["ignore_system_processes"]?.boolValue { config.ignoreSystemProcesses = ignoreSystem }
            if let interval = params.optInt("detection_interval_seconds") {
                guard HangDetectionConfig.intervalRange.contains(interval) else {
                    throw ControlError.invalidParams("detection_interval_seconds 需要在 \(HangDetectionConfig.intervalRange.lowerBound) 到 \(HangDetectionConfig.intervalRange.upperBound) 之间")
                }
                config.detectionIntervalSeconds = interval
            }
            if let whitelist = params.optStringArray("whitelist") {
                config.whitelistBundleIDs = whitelist
            }
            config.save()
            if config.enabled {
                HangDetector.shared.start()
            } else {
                HangDetector.shared.stop()
            }
            return .object(["config": controlHangConfigJSON(config)])
        }

        register("hang_detection_check") { _ in
            let detector = HangDetector.shared
            detector.checkNow()
            return .object(["last_summary": controlHangSummaryJSON(detector.lastSummary)])
        }

        register("hang_ignore") { params in
            let event = try controlHangEvent(from: params)
            HangDetector.shared.ignore(event: event)
            return .object(["ignored": .number(Double(event.pid))])
        }

        register("hang_force_quit") { params in
            let event = try controlHangEvent(from: params)
            HangDetector.shared.forceQuit(event: event)
            return .object(["terminating": .number(Double(event.pid))])
        }

        register("hang_restart") { params in
            let event = try controlHangEvent(from: params)
            HangDetector.shared.restart(event: event)
            return .object(["restarting": .number(Double(event.pid))])
        }

        // MARK: 外部活动

        register("external_activity_status") { _ in
            controlExternalActivityJSON()
        }

        register("external_activity_scan") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            await PowerActivityMonitor.shared.scan()
            return controlExternalActivityJSON()
        }

        register("external_activity_clear_changes") { _ in
            PowerActivityMonitor.shared.clearChanges()
            return controlExternalActivityJSON()
        }

        // MARK: 系统监控

        register("monitor_status") { _ in
            let snapshot = SystemMonitor.shared.liveSnapshot()
            var out: [String: JSONValue] = [
                "ram_percent": .number(snapshot.ramPercent),
                "cpu_percent": .number(snapshot.cpuPercent),
                "cpu_temp_c": snapshot.cpuTempC.map { .number($0) } ?? .null,
                "local_cpu_percent": snapshot.localCPUPercent.map { .number($0) } ?? .null,
                "is_stale": .bool(snapshot.isStale),
                "updated_at": ControlJSON.date(snapshot.updatedAt),
                "load_average": .array(snapshot.loadAverage.map { .number($0) }),
                "per_core_cpu_percent": .array(snapshot.perCoreCPUPercent.map { .number($0) }),
                "top_processes": .array(snapshot.topThree.map { controlProcessRecordJSON($0) }),
                "volumes": .array(snapshot.volumes.map { volume in
                    .object([
                        "name": .string(volume.name),
                        "mount_path": .string(volume.mountPath),
                        "total_bytes": .number(Double(volume.totalBytes)),
                        "available_bytes": volume.availableBytes.map { .number(Double($0)) } ?? .null
                    ])
                })
            ]
            if let uptime = snapshot.uptimeSeconds { out["uptime_seconds"] = .number(uptime) }
            if let state = snapshot.thermalState { out["thermal_state"] = .string(state.rawValue) }
            if let network = snapshot.networkRate {
                out["network_rate"] = .object([
                    "download_bytes_per_second": .number(network.downloadBytesPerSecond),
                    "upload_bytes_per_second": .number(network.uploadBytesPerSecond)
                ])
            }
            if let memory = snapshot.memoryDetail {
                out["memory"] = .object([
                    "total_bytes": .number(Double(memory.totalBytes)),
                    "app_bytes": .number(Double(memory.appBytes)),
                    "wired_bytes": .number(Double(memory.wiredBytes)),
                    "compressed_bytes": .number(Double(memory.compressedBytes)),
                    "cached_bytes": .number(Double(memory.cachedBytes)),
                    "free_bytes": .number(Double(memory.freeBytes)),
                    "swap_used_bytes": .number(Double(memory.swapUsedBytes))
                ])
            }
            return .object(out)
        }

        register("monitor_config_get") { _ in
            controlMonitorConfigJSON(MonitorConfig.load())
        }

        register("monitor_config_set") { params in
            var config = MonitorConfig.load()
            if let enabled = params["enabled"]?.boolValue { config.enabled = enabled }
            if let value = params.optDouble("ram_high_percent") { config.ramHighPercent = value }
            if let value = params.optDouble("cpu_high_percent") { config.cpuHighPercent = value }
            if let value = params.optInt("high_duration_seconds") { config.highDurationSeconds = value }
            if let value = params.optDouble("sample_interval_seconds") { config.sampleIntervalSeconds = value }
            if let value = params["auto_suspend"]?.boolValue { config.autoSuspend = value }
            if let value = params.optDouble("single_process_ram_gb") {
                config.singleProcessRAMBytes = Int(value * 1_073_741_824)
            }
            if let value = params.optDouble("cpu_temp_high_celsius") { config.cpuTempHighCelsius = value }
            if let value = params["cpu_temp_enabled"]?.boolValue { config.cpuTempEnabled = value }
            config.saveIfNotDefault()
            let monitor = SystemMonitor.shared
            monitor.updateConfig(config)
            if config.enabled {
                monitor.start()
            } else {
                monitor.stop()
            }
            return controlMonitorConfigJSON(config)
        }
    }
}

// MARK: - 局部转换

private func controlAlertRule(from params: JSONValue, existing: AlertRule?) throws -> AlertRule {
    let name = try params.reqString("name")
    guard let metricRaw = try? params.reqString("metric") ?? existing.map({ $0.metric.rawValue }) else {
        throw ControlError.invalidParams("需要 metric（cpuPercent / ramPercent / singleProcessRAMGB / cpuTemperature / diskUsagePercent）")
    }
    guard let metric = AlertMetric(rawValue: metricRaw) else {
        throw ControlError.invalidParams("未知的 metric：\(metricRaw)")
    }
    let operatorRaw = params.optString("operator") ?? existing.map { $0.operator.rawValue } ?? "greaterThan"
    let normalizedOperator = operatorRaw
        .replacingOccurrences(of: "greater_than", with: "greaterThan")
        .replacingOccurrences(of: "less_than", with: "lessThan")
    guard let comparison = AlertOperator(rawValue: normalizedOperator) else {
        throw ControlError.invalidParams("operator 只能是 greaterThan / lessThan（或 greater_than / less_than）")
    }
    let threshold = try params.optDouble("threshold").map { $0 } ?? existing?.threshold ?? 0
    let duration = params.optInt("duration_seconds") ?? existing?.durationSeconds ?? 30
    let actionRaw = params.optString("action") ?? existing?.action.rawValue ?? AlertAction.notification.rawValue
    guard let action = AlertAction(rawValue: actionRaw) else {
        throw ControlError.invalidParams("action 只能是 notification / email / both")
    }
    let enabled = params["enabled"]?.boolValue ?? existing?.isEnabled ?? true
    let rule = AlertRule(
        id: existing?.id ?? UUID(),
        name: name,
        isEnabled: enabled,
        metric: metric,
        comparison: comparison,
        threshold: threshold,
        durationSeconds: duration,
        action: action)
    if let problem = AlertRule.validationError(for: rule) {
        throw ControlError.invalidParams(problem)
    }
    return rule
}

private func controlHangEvent(from params: JSONValue) throws -> HangEvent {
    let pid = try params.reqInt("pid")
    guard pid > 0, pid <= Int(Int32.max) else {
        throw ControlError.invalidParams("pid 不合法")
    }
    let bundleID = params.optString("bundle_id") ?? ""
    let appName = params.optString("app_name") ?? "pid \(pid)"
    return HangEvent(
        pid: pid_t(pid),
        bundleID: bundleID,
        appName: appName,
        reason: params.optString("reason") ?? "由 MCP 指定")
}

private func controlProcessRecordJSON(_ record: ProcessStats.Record) -> JSONValue {
    .object([
        "pid": .number(Double(record.pid)),
        "name": .string(record.name),
        "cpu_percent": .number(record.cpuPercent),
        "rss_bytes": .number(Double(record.rssBytes))
    ])
}

private func controlMonitorConfigJSON(_ config: MonitorConfig) -> JSONValue {
    .object([
        "enabled": .bool(config.enabled),
        "ram_high_percent": .number(config.ramHighPercent),
        "cpu_high_percent": .number(config.cpuHighPercent),
        "high_duration_seconds": .number(Double(config.highDurationSeconds)),
        "sample_interval_seconds": .number(config.sampleIntervalSeconds),
        "auto_suspend": .bool(config.autoSuspend),
        "single_process_ram_gb": .number(Double(config.singleProcessRAMBytes) / 1_073_741_824),
        "cpu_temp_high_celsius": .number(config.cpuTempHighCelsius),
        "cpu_temp_enabled": .bool(config.cpuTempEnabled)
    ])
}

@MainActor
private func controlExternalActivityJSON() -> JSONValue {
    let monitor = PowerActivityMonitor.shared
    return .object([
        "blockers": .array(monitor.blockers.map { blocker in
            .object([
                "pid": .number(Double(blocker.pid)),
                "name": .string(blocker.name),
                "is_self": .bool(blocker.isSelf),
                "is_preventing_system_sleep": .bool(blocker.isPreventingSystemSleep),
                "assertions": .array(blocker.assertions.map { item in
                    .object([
                        "type": .string(item.type),
                        "name": .string(item.name),
                        "reason": .string(item.reason)
                    ])
                })
            ])
        }),
        "rivals": .array(monitor.rivals.map { rival in
            .object([
                "bundle_id": .string(rival.bundleID),
                "name": .string(rival.name),
                "note": .string(rival.note)
            ])
        }),
        "changes": .array(monitor.changes.map { change in
            .object([
                "date": ControlJSON.date(change.date),
                "key": .string(change.key),
                "old_value": change.oldValue.map { .string($0) } ?? .null,
                "new_value": .string(change.newValue),
                "by_self": .bool(change.bySelf)
            ])
        }),
        "last_scan_at": ControlJSON.date(monitor.lastScanAt)
    ])
}
