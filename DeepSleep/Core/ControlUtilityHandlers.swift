//
//  ControlUtilityHandlers.swift
//  Deep Sleep
//
//  控制接口：lsof、权限工具、代码签名、Shell 配置、设备诊断、网络唤醒、
//  智能进程调度、Plist 编辑器、Hermes Web、图片超分。
//

import Foundation

extension ControlRouter {

    func registerUtilityToolHandlers() {

        // MARK: lsof

        register("lsof_listening") { _ in
            do {
                let entries = try await LsofService.listening()
                return controlLsofJSON(entries)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("lsof_port") { params in
            let port = try params.reqInt("port")
            guard (1...65535).contains(port) else {
                throw ControlError.invalidParams("port 需要在 1 到 65535 之间")
            }
            do {
                return controlLsofJSON(try await LsofService.port(port))
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("lsof_pid") { params in
            let pid = try params.reqInt("pid")
            guard pid > 0 else { throw ControlError.invalidParams("pid 不合法") }
            do {
                return controlLsofJSON(try await LsofService.pid(pid))
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("lsof_path") { params in
            let path = try params.reqString("path")
            guard path.hasPrefix("/") || path.hasPrefix("~") else {
                throw ControlError.invalidParams("path 必须是绝对路径")
            }
            do {
                return controlLsofJSON(try await LsofService.path((path as NSString).expandingTildeInPath))
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 权限（chmod）

        register("chmod_read") { params in
            let path = try params.reqString("path")
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.invalidParams("路径不存在：\(url.path)")
            }
            guard let mode = ChmodService.readMode(at: url) else {
                throw ControlError.failed("读不到权限位：\(url.path)")
            }
            return .object([
                "path": .string(url.path),
                "mode": .number(Double(mode)),
                "octal": .string(ChmodService.modeText(mode))
            ])
        }

        register("chmod_apply") { params in
            let path = try params.reqString("path")
            let mode = try params.reqInt("mode")
            guard (0...0o7777).contains(mode) else {
                throw ControlError.invalidParams("mode 需要在 0 到 07777 之间（例如 755 写 493 或用 octal 参数）")
            }
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.invalidParams("路径不存在：\(url.path)")
            }
            do {
                let change = try await ChmodService.apply(mode: mode, to: url)
                return .object([
                    "path": .string(change.path),
                    "previous_mode": .number(Double(change.previousMode)),
                    "new_mode": .number(Double(change.newMode)),
                    "was_elevated": .bool(change.wasElevated)
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 代码签名

        register("codesign_identities") { _ in
            let identities = CodeSignService.availableIdentities()
            return .object([
                "identities": .array(identities.map { identity in
                    .object([
                        "id": .string(identity.id),
                        "common_name": .string(identity.commonName),
                        "has_private_key": .bool(identity.hasPrivateKey),
                        "valid_for_code_signing": .bool(identity.isValidForCodeSigning)
                    ])
                })
            ])
        }

        register("codesign_inspect") { params in
            let path = try params.reqString("path")
            let report = CodeSignService.inspect(path: (path as NSString).expandingTildeInPath)
            return controlCodeSignReportJSON(report)
        }

        register("codesign_sign") { params in
            let path = try params.reqString("path")
            let expanded = (path as NSString).expandingTildeInPath
            guard FileManager.default.fileExists(atPath: expanded) else {
                throw ControlError.invalidParams("路径不存在：\(expanded)")
            }
            var options = CodeSignOptions()
            if let value = params["force"]?.boolValue { options.force = value }
            if let value = params["deep"]?.boolValue { options.deep = value }
            if let value = params["hardened_runtime"]?.boolValue { options.hardenedRuntime = value }
            if let value = params["ad_hoc"]?.boolValue { options.adHoc = value }
            if let value = params["generate_entitlement_der"]?.boolValue { options.generateEntitlementDer = value }
            if let value = params.optString("timestamp") {
                let normalized = value.replacingOccurrences(of: "_", with: "")
                guard let mode = CodeSignOptions.TimestampMode.allCases.first(where: { $0.rawValue.lowercased() == normalized.lowercased() }) else {
                    throw ControlError.invalidParams("timestamp 只能是 none / secure / noneExplicit")
                }
                options.timestamp = mode
            }
            if let value = params.optString("entitlements_path") { options.entitlementsPath = value }
            if let value = params.optString("requirements_path") { options.requirementsPath = value }
            let identity = params.optString("identity")
            do {
                let isBundle = expanded.hasSuffix(".app") || expanded.hasSuffix(".framework") || expanded.hasSuffix(".plugin")
                let report: CodeSignReport
                if isBundle, params.boolValue("bundle", default: true) {
                    report = try await CodeSignService.signBundle(path: expanded, identity: identity, options: options)
                } else {
                    report = try await CodeSignService.sign(path: expanded, identity: identity, options: options)
                }
                return controlCodeSignReportJSON(report)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: Shell 配置

        register("shellconfig_files") { _ in
            let files = ShellConfigService.candidates()
            return .object([
                "files": .array(files.map { file in
                    .object([
                        "name": .string(file.name),
                        "path": .string(file.url.path),
                        "exists": .bool(file.exists),
                        "shell": .string(file.shell.rawValue),
                        "byte_count": file.byteCount.map { .number(Double($0)) } ?? .null,
                        "has_backup": .bool(ShellConfigService.hasBackup(for: file))
                    ])
                })
            ])
        }

        register("shellconfig_read") { params in
            let name = try params.reqString("name")
            guard let file = ShellConfigService.candidates().first(where: { $0.name == name }) else {
                throw ControlError.invalidParams("不支持的 Shell 配置文件：\(name)")
            }
            do {
                let content = try ShellConfigService.read(file)
                return .object([
                    "name": .string(file.name),
                    "path": .string(file.url.path),
                    "content": .string(content)
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("shellconfig_write") { params in
            let name = try params.reqString("name")
            let content = try params.reqString("content")
            guard let file = ShellConfigService.candidates().first(where: { $0.name == name }) else {
                throw ControlError.invalidParams("不支持的 Shell 配置文件：\(name)")
            }
            let warning = ShellConfigService.syntaxCheck(content: content, shell: file.shell, label: file.name)
            do {
                try ShellConfigService.write(content, to: file)
                return .object([
                    "name": .string(file.name),
                    "saved": .bool(true),
                    "syntax_warning": warning.map { .string($0) } ?? .null
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("shellconfig_restore_backup") { params in
            let name = try params.reqString("name")
            guard let file = ShellConfigService.candidates().first(where: { $0.name == name }) else {
                throw ControlError.invalidParams("不支持的 Shell 配置文件：\(name)")
            }
            guard ShellConfigService.hasBackup(for: file) else {
                throw ControlError.failed("\(file.name) 没有备份可以恢复")
            }
            do {
                try ShellConfigService.restoreBackup(for: file)
                return .object(["restored": .string(file.name)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 设备诊断

        register("diagnostics_report") { params in
            let report = await DeviceDiagnostics.collectReport()
            let includeText = params.boolValue("include_text", default: true)
            var out: [String: JSONValue] = [
                "generated_at": ControlJSON.date(report.generatedAt),
                "summary": .string(report.summary),
                "problem_count": .number(Double(report.problemCount)),
                "critical_count": .number(Double(report.criticalCount)),
                "warning_count": .number(Double(report.warningCount)),
                "sections": .array(report.sections.map { section in
                    .object([
                        "id": .string(section.id),
                        "title": .string(section.title),
                        "items": .array(section.items.map { item in
                            .object([
                                "id": .string(item.id),
                                "title": .string(item.title),
                                "value": .string(item.value),
                                "severity": .number(Double(item.severity.rawValue)),
                                "suggestion": item.suggestion.map { .string($0) } ?? .null
                            ])
                        })
                    ])
                })
            ]
            if includeText { out["plain_text"] = .string(report.plainText) }
            return .object(out)
        }

        register("diagnostics_focus") { params in
            let raw = try params.reqString("symptom")
            guard let symptom = DiagnosticSymptom(rawValue: raw) else {
                throw ControlError.invalidParams("symptom 只能是：\(DiagnosticSymptom.allCases.map(\.rawValue).joined(separator: "、"))")
            }
            let outcome = await DiagnosticFocusRunner().run(symptom: symptom, provider: ControlDiagnosticProvider())
            return controlFocusOutcomeJSON(outcome)
        }

        // MARK: 网络唤醒

        register("wol_scan") { _ in
            let devices = await NetworkScanner.shared.scan()
            return .object([
                "devices": .array(devices.map { device in
                    .object([
                        "ip": .string(device.ipAddress),
                        "mac": .string(device.macAddress),
                        "name": .string(device.deviceName),
                        "vendor": .string(device.vendor),
                        "can_wake": .bool(device.canWake)
                    ])
                })
            ])
        }

        register("wol_send") { params in
            let mac = try params.reqString("mac")
            let port = params.optInt("port") ?? Int(WakeOnLAN.defaultPort)
            guard (1...65535).contains(port) else { throw ControlError.invalidParams("port 不合法") }
            let broadcast = params.optString("broadcast") ?? WakeOnLAN.defaultBroadcastAddress
            do {
                try WakeOnLAN.send(macAddress: mac, port: UInt16(port), broadcastAddress: broadcast)
                return .object(["sent": .bool(true), "mac": .string(mac), "port": .number(Double(port)), "broadcast": .string(broadcast)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 智能进程调度

        register("scheduling_status") { _ in
            let store = SchedulingStore.shared
            let scheduler = ProcessScheduler.shared
            let decisions: [JSONValue] = scheduler.lastDecisions.prefix(30).map { decision in
                .object([
                    "pid": .number(Double(decision.pid)),
                    "process_name": .string(decision.processName),
                    "target_nice": .number(Double(decision.targetNice)),
                    "current_nice": .number(Double(decision.currentNice)),
                    "reason": .string(decision.reason)
                ])
            }
            let userRules: [JSONValue] = store.userRules.map { ControlJSON.encode($0) }
            let safetyRules: [JSONValue] = store.safetyRules.map { ControlJSON.encode($0) }
            return .object([
                "enabled": .bool(store.isEnabled),
                "interval_seconds": .number(Double(store.intervalSeconds)),
                "user_rules": .array(userRules),
                "safety_rules": .array(safetyRules),
                "last_run_summary": .string(scheduler.lastRunSummary),
                "last_run_at": ControlJSON.date(scheduler.lastRunAt),
                "adjusted_process_count": .number(Double(scheduler.adjustedProcessCount)),
                "last_decisions": .array(decisions),
                "helper_ready": .bool(SleepController.shared.helperState.isReady)
            ])
        }

        register("scheduling_set_enabled") { params in
            let enabled = try params.reqBool("enabled")
            let store = SchedulingStore.shared
            let scheduler = ProcessScheduler.shared
            store.setEnabled(enabled)
            scheduler.setInterval(store.intervalSeconds)
            if enabled {
                scheduler.start()
            } else {
                scheduler.stop()
            }
            return .object(["enabled": .bool(store.isEnabled)])
        }

        register("scheduling_set_interval") { params in
            let seconds = try params.reqInt("seconds")
            guard seconds >= 5 else { throw ControlError.invalidParams("seconds 不能小于 5") }
            let store = SchedulingStore.shared
            store.setInterval(seconds)
            ProcessScheduler.shared.setInterval(store.intervalSeconds)
            return .object(["interval_seconds": .number(Double(store.intervalSeconds))])
        }

        register("scheduling_run") { _ in
            let scheduler = ProcessScheduler.shared
            await scheduler.runOnce()
            return .object([
                "last_run_summary": .string(scheduler.lastRunSummary),
                "adjusted_process_count": .number(Double(scheduler.adjustedProcessCount))
            ])
        }

        register("scheduling_restore_baselines") { _ in
            await ProcessScheduler.shared.restoreBaselines()
            return .object(["restored": .bool(true)])
        }

        register("scheduling_rule_add") { params in
            let rule = SchedulingRule(
                name: try params.reqString("name"),
                isEnabled: params.boolValue("enabled", default: true),
                match: try controlSchedulingMatch(params.optString("match") ?? "processName"),
                pattern: try params.reqString("pattern"),
                targetNice: try params.reqInt("target_nice"),
                lowersOnly: params.boolValue("lowers_only", default: true))
            SchedulingStore.shared.addUserRule(rule)
            return ControlJSON.encode(rule)
        }

        register("scheduling_rule_update") { params in
            let id = try controlUUID(params, key: "id")
            let store = SchedulingStore.shared
            guard let existing = store.userRules.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到调度规则 \(id.uuidString)")
            }
            var rule = existing
            if let name = params.optString("name") { rule.name = name }
            if let enabled = params["enabled"]?.boolValue { rule.isEnabled = enabled }
            if let match = params.optString("match") { rule.match = try controlSchedulingMatch(match) }
            if let pattern = params.optString("pattern") { rule.pattern = pattern }
            if let nice = params.optInt("target_nice") { rule.targetNice = NiceLevel.clamp(nice) }
            if let lowers = params["lowers_only"]?.boolValue { rule.lowersOnly = lowers }
            store.updateUserRule(rule)
            return ControlJSON.encode(rule)
        }

        register("scheduling_rule_remove") { params in
            let id = try controlUUID(params, key: "id")
            SchedulingStore.shared.removeUserRule(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("scheduling_safety_set") { params in
            let raw = try params.reqString("kind")
            guard let kind = SafetyRule.Kind(rawValue: raw) else {
                throw ControlError.invalidParams("未知的安全规则：\(raw)（可用：\(SafetyRule.Kind.allCases.map(\.rawValue).joined(separator: "、"))）")
            }
            SchedulingStore.shared.updateSafetyRule(
                kind: kind,
                isEnabled: params["enabled"]?.boolValue,
                threshold: params.optDouble("threshold"))
            let rule = SchedulingStore.shared.safetyRules.first { $0.kind == kind }
            return rule.map { ControlJSON.encode($0) } ?? .null
        }

        register("scheduling_safety_reset") { _ in
            SchedulingStore.shared.resetSafetyRules()
            return .object(["safety_rules": .array(SchedulingStore.shared.safetyRules.map { ControlJSON.encode($0) })])
        }

        // MARK: Plist 编辑器

        register("plist_open") { params in
            let path = try params.reqString("path")
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.invalidParams("文件不存在：\(url.path)")
            }
            let explorer = PlistExplorer.shared
            await explorer.open(url)
            return .object([
                "path": .string(url.path),
                "loaded": .bool(explorer.document != nil),
                "load_error": explorer.loadError.map { .string($0) } ?? .null,
                "has_backup": .bool(explorer.hasBackup)
            ])
        }

        register("plist_close") { _ in
            PlistExplorer.shared.close()
            return .object(["closed": .bool(true)])
        }

        register("plist_update_value") { params in
            let path = try params.reqString("path")
            guard let value = params["value"], !value.isNull else {
                throw ControlError.invalidParams("需要 value（字符串、数字或布尔）")
            }
            let ok = await PlistExplorer.shared.updateLeaf(path: path, to: value.rawValue)
            return .object(["updated": .bool(ok), "status": PlistExplorer.shared.statusMessage.map { .string($0) } ?? .null])
        }

        register("plist_set_top_level_key") { params in
            let key = try params.reqString("key")
            let value = params["value"]
            let newValue: Any? = (value == nil || value?.isNull == true) ? nil : value?.rawValue
            let ok = await PlistExplorer.shared.updateTopLevelKey(key, to: newValue)
            return .object(["updated": .bool(ok), "status": PlistExplorer.shared.statusMessage.map { .string($0) } ?? .null])
        }

        register("plist_rename_key") { params in
            let from = try params.reqString("from")
            let to = try params.reqString("to")
            let ok = await PlistExplorer.shared.renameTopLevelKey(from: from, to: to)
            return .object(["renamed": .bool(ok)])
        }

        register("plist_restore_backup") { _ in
            let ok = await PlistExplorer.shared.restoreBackup()
            return .object(["restored": .bool(ok)])
        }

        // MARK: Hermes Web 面板

        register("hermes_web_status") { _ in
            .object([
                "located": HermesWebApp.locate().map { .string($0.path) } ?? .null,
                "shortcut_exists": .bool(HermesWebApp.shortcutExists()),
                "shortcut_name": .string(HermesWebApp.shortcutName())
            ])
        }

        register("hermes_web_open") { _ in
            do {
                let url = try await HermesWebApp.openDashboard()
                return .object(["url": .string(url.absoluteString)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("hermes_web_create_shortcut") { _ in
            do {
                let url = try HermesWebApp.createShortcut()
                return .object(["shortcut": .string(url.path)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("hermes_web_remove_shortcut") { _ in
            do {
                try HermesWebApp.removeShortcut()
                return .object(["removed": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 图片超分

        register("upscale_jobs") { _ in
            let runner = UpscaleQueueRunner.shared
            return .object([
                "jobs": .array(runner.jobs.map { job in
                    .object([
                        "id": .string(job.id.uuidString),
                        "source": .string(job.sourceURL.path),
                        "method": .string(job.method.rawValue),
                        "factor": .number(Double(job.factor)),
                        "state": controlUpscaleStateText(job.state),
                        "output": .string(job.outputURL.path)
                    ])
                }),
                "is_batch_running": .bool(runner.isBatchRunning),
                "max_concurrent": .number(Double(runner.effectiveConcurrency)),
                "is_concurrency_manual": .bool(runner.isConcurrencyManual),
                "output_directory": runner.outputDirectory.map { .string($0.path) } ?? .null
            ])
        }

        register("upscale_add") { params in
            guard let paths = params.optStringArray("paths"), !paths.isEmpty else {
                throw ControlError.invalidParams("需要 paths（图片路径数组）")
            }
            let methodRaw = params.optString("method") ?? UpscaleMethod.lanczos.rawValue
            guard let method = UpscaleMethod(rawValue: methodRaw) else {
                throw ControlError.invalidParams("method 只能是 \(UpscaleMethod.allCases.map(\.rawValue).joined(separator: " / "))")
            }
            let factor = params.optInt("factor") ?? method.supportedFactors.first ?? 2
            guard method.supportedFactors.contains(factor) else {
                throw ControlError.invalidParams("\(method.rawValue) 只支持倍数 \(method.supportedFactors.map(String.init).joined(separator: "、"))")
            }
            var urls: [URL] = []
            for raw in paths {
                let path = (raw as NSString).expandingTildeInPath
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue else {
                    throw ControlError.invalidParams("文件不存在：\(path)")
                }
                urls.append(URL(fileURLWithPath: path))
            }
            let runner = UpscaleQueueRunner.shared
            if let output = params.optString("output_directory") {
                let url = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                runner.outputDirectory = url
            }
            runner.add(urls: urls, method: method, factor: factor)
            return .object(["added": .number(Double(urls.count)), "jobs": .number(Double(runner.jobs.count))])
        }

        register("upscale_set_method") { params in
            let raw = try params.reqString("method")
            guard let method = UpscaleMethod(rawValue: raw) else {
                throw ControlError.invalidParams("method 只能是 \(UpscaleMethod.allCases.map(\.rawValue).joined(separator: " / "))")
            }
            UpscaleQueueRunner.shared.setMethod(method)
            return .object(["method": .string(method.rawValue)])
        }

        register("upscale_set_concurrency") { params in
            let runner = UpscaleQueueRunner.shared
            if let value = params.optInt("max_concurrent") {
                runner.isConcurrencyManual = true
                runner.maxConcurrent = max(1, value)
            } else if params.boolValue("automatic", default: false) {
                runner.useAutomaticConcurrency()
            } else {
                throw ControlError.invalidParams("需要 max_concurrent 整数，或 automatic=true")
            }
            return .object([
                "max_concurrent": .number(Double(runner.effectiveConcurrency)),
                "is_concurrency_manual": .bool(runner.isConcurrencyManual)
            ])
        }

        register("upscale_cancel") { params in
            let runner = UpscaleQueueRunner.shared
            if let raw = params.optString("id"), let id = UUID(uuidString: raw) {
                runner.cancel(id: id)
                return .object(["cancelled": .string(raw)])
            }
            runner.cancelAll()
            return .object(["cancelled_all": .bool(true)])
        }

        register("upscale_clear_finished") { _ in
            UpscaleQueueRunner.shared.clearFinished()
            return .object(["remaining": .number(Double(UpscaleQueueRunner.shared.jobs.count))])
        }

        register("upscale_remove") { params in
            let id = try controlUUID(params, key: "id")
            UpscaleQueueRunner.shared.remove(id: id)
            return .object(["removed": .string(id.uuidString)])
        }
    }
}

// MARK: - 辅助

func controlErrorText(_ error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? String(describing: error)
}

private func controlLsofJSON(_ entries: [LsofEntry]) -> JSONValue {
    .object([
        "count": .number(Double(entries.count)),
        "entries": .array(entries.map { entry in
            .object([
                "command": .string(entry.command),
                "pid": .number(Double(entry.pid)),
                "user": .string(entry.user),
                "fd": .string(entry.fd),
                "type": .string(entry.type),
                "name": .string(entry.name),
                "protocol": entry.protocolName.map { .string($0) } ?? .null
            ])
        })
    ])
}

private func controlCodeSignReportJSON(_ report: CodeSignReport) -> JSONValue {
    .object([
        "path": .string(report.path),
        "is_signed": .bool(report.isSigned),
        "is_valid": .bool(report.isValid),
        "identifier": report.identifier.map { .string($0) } ?? .null,
        "team_identifier": report.teamIdentifier.map { .string($0) } ?? .null,
        "certificate_chain": .array(report.certificateChain.map { .string($0) }),
        "entitlements": .object(report.entitlements.mapValues { .string($0) }),
        "designated_requirement": .string(report.designatedRequirement),
        "status": .string(report.statusDescription),
        "error": report.errorMessage.map { .string($0) } ?? .null
    ])
}

private func controlUpscaleStateText(_ state: UpscaleJobState) -> JSONValue {
    switch state {
    case .queued: return .object(["state": .string("queued")])
    case .running: return .object(["state": .string("running")])
    case .succeeded: return .object(["state": .string("succeeded")])
    case .failed(let reason): return .object(["state": .string("failed"), "reason": .string(reason)])
    case .cancelled: return .object(["state": .string("cancelled")])
    }
}

private func controlSchedulingMatch(_ raw: String) throws -> SchedulingRule.Match {
    switch raw {
    case "processName", "process_name": return .processName
    case "executablePath", "executable_path": return .executablePath
    case "bundleIdentifier", "bundle_identifier": return .bundleIdentifier
    default:
        throw ControlError.invalidParams("match 只能是 processName / executablePath / bundleIdentifier")
    }
}

private struct ControlDiagnosticProvider: DiagnosticFocusReportProvider {
    func collectReport() async throws -> DiagnosticReport {
        await DeviceDiagnostics.collectReport()
    }
}

private func controlFocusOutcomeJSON(_ outcome: DiagnosticFocusRunOutcome) -> JSONValue {
    switch outcome {
    case .completed(let result):
        return .object([
            "status": .string("completed"),
            "symptom": .string(result.symptom.rawValue),
            "verdict": controlFocusVerdictJSON(result.verdict),
            "suggestions": .array(result.suggestions.map { .string($0) }),
            "matched_item_ids": .array(result.matchedItemIDs.map { .string($0) }),
            "summary": .string(result.focusedReport.summary)
        ])
    case .emptyReport:
        return .object(["status": .string("empty_report")])
    case .failed(let reason):
        return .object(["status": .string("failed"), "reason": .string(reason)])
    case .cancelled:
        return .object(["status": .string("cancelled")])
    }
}

private func controlFocusVerdictJSON(_ verdict: DiagnosticFocusVerdict) -> JSONValue {
    switch verdict {
    case .problems(let highest, let criticalCount, let warningCount, let unreadableCount):
        return .object([
            "kind": .string("problems"),
            "highest": .number(Double(highest.rawValue)),
            "critical_count": .number(Double(criticalCount)),
            "warning_count": .number(Double(warningCount)),
            "unreadable_count": .number(Double(unreadableCount))
        ])
    case .normal(let checkedCount):
        return .object(["kind": .string("normal"), "checked_count": .number(Double(checkedCount))])
    case .incomplete(let checkedCount, let unreadableCount):
        return .object([
            "kind": .string("incomplete"),
            "checked_count": .number(Double(checkedCount)),
            "unreadable_count": .number(Double(unreadableCount))
        ])
    case .undetermined(let reason):
        return .object(["kind": .string("undetermined"), "reason": .string(reason)])
    }
}
