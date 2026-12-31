//
//  ControlToolboxHandlers.swift
//  Deep Sleep
//
//  控制接口：日志、更新、备份、卸载、音频控制、进程优先级、Hosts、Quarantine、AI 保活。
//  对应界面：日志 / 更新 / 备份 / 卸载 / 音频控制 / 进程优先级 / Hosts 编辑 /
//  Quarantine / AI 保活。
//

import Foundation

extension ControlRouter {

    func registerToolboxHandlers() {
        registerToolboxCoreHandlers()
        registerUtilityToolHandlers()
    }

    private func registerToolboxCoreHandlers() {

        // MARK: 日志

        register("log_read") { params in
            let controller = SleepController.shared
            await controller.ensureReady()
            let count = min(max(params.optInt("count") ?? 50, 1), 500)
            let errorsOnly = params.boolValue("errors_only", default: false)
            var entries = controller.log
            if errorsOnly { entries = entries.filter(\.isError) }
            let slice = entries.prefix(count)
            return .object([
                "entries": .array(slice.map { entry in
                    .object([
                        "date": ControlJSON.date(entry.date),
                        "text": .string(entry.text),
                        "is_error": .bool(entry.isError)
                    ])
                }),
                "total": .number(Double(controller.log.count)),
                "file_path": controller.logFilePath.map { .string($0) } ?? .null
            ])
        }

        register("log_clear") { _ in
            let controller = SleepController.shared
            await controller.ensureReady()
            controller.clearLog()
            return .object(["cleared": .bool(true)])
        }

        // MARK: 更新

        register("update_status") { _ in
            let manager = UpdateManager.shared
            return .object([
                "phase": controlUpdatePhaseJSON(manager.phase),
                "current_version": .string(manager.currentVersion),
                "automatically_checks": .bool(manager.automaticallyChecks),
                "asks_before_installing": .bool(manager.asksBeforeInstalling),
                "channel": .string(manager.updateChannel.rawValue),
                "needs_administrator": .bool(manager.installNeedsAdministrator)
            ])
        }

        register("update_check") { _ in
            let manager = UpdateManager.shared
            await manager.checkForUpdates()
            return .object([
                "phase": controlUpdatePhaseJSON(manager.phase),
                "current_version": .string(manager.currentVersion)
            ])
        }

        register("update_settings_set") { params in
            let manager = UpdateManager.shared
            if let value = params["automatically_checks"]?.boolValue { manager.automaticallyChecks = value }
            if let value = params["asks_before_installing"]?.boolValue { manager.asksBeforeInstalling = value }
            if let raw = params.optString("channel") {
                guard let channel = UpdateChannel(rawValue: raw) else {
                    throw ControlError.invalidParams("channel 只能是 stable / prerelease / nightly")
                }
                manager.updateChannel = channel
            }
            return .object([
                "automatically_checks": .bool(manager.automaticallyChecks),
                "asks_before_installing": .bool(manager.asksBeforeInstalling),
                "channel": .string(manager.updateChannel.rawValue)
            ])
        }

        register("update_install") { _ in
            let manager = UpdateManager.shared
            await manager.installAndRelaunch()
            return .object(["phase": controlUpdatePhaseJSON(manager.phase)])
        }

        register("update_discard_prepared") { _ in
            UpdateManager.shared.discardPreparedUpdate()
            return .object(["phase": controlUpdatePhaseJSON(UpdateManager.shared.phase)])
        }

        register("helper_update_check") { _ in
            let manager = HelperVersionManager.shared
            let state = await manager.refresh()
            return .object(["state": .string(String(describing: state))])
        }

        register("helper_update_now") { _ in
            let manager = HelperVersionManager.shared
            let outcome = await manager.updateNow()
            return .object(["outcome": .string(String(describing: outcome))])
        }

        // MARK: 备份

        register("backup_list") { _ in
            let service = BackupCenter.shared
            service.reload()
            return .object([
                "records": .array(service.records.map(controlBackupRecordJSON)),
                "settings": controlBackupSettingsJSON(service.settings),
                "next_scheduled": ControlJSON.date(service.nextScheduledDate),
                "last_error": service.lastError.map { .string($0) } ?? .null
            ])
        }

        register("backup_create") { params in
            let service = BackupCenter.shared
            var categories: Set<BackupCategory>?
            if let raw = params.optStringArray("categories") {
                let parsed = raw.compactMap { BackupCategory(rawValue: $0) }
                guard parsed.count == raw.count else {
                    throw ControlError.invalidParams("categories 只能包含：\(BackupCategory.allCases.map(\.rawValue).joined(separator: "、"))")
                }
                categories = Set(parsed)
            }
            guard let record = await service.createBackup(categories: categories) else {
                throw ControlError.failed(service.lastError ?? "备份失败")
            }
            return controlBackupRecordJSON(record)
        }

        register("backup_restore") { params in
            let fileName = try params.reqString("file_name")
            let service = BackupCenter.shared
            service.reload()
            guard let record = service.records.first(where: { $0.fileName == fileName }) else {
                throw ControlError.invalidParams("找不到备份文件 \(fileName)")
            }
            await service.restoreBackup(record)
            if let error = service.lastError { throw ControlError.failed(error) }
            var out: [String: JSONValue] = ["restored": .string(fileName)]
            if let summary = service.lastRestoreSummary {
                out["summary"] = .object([
                    "categories": .array(summary.categories.map { .string($0.rawValue) }),
                    "file_count": .number(Double(summary.fileCount)),
                    "requires_restart": .bool(summary.requiresRestart),
                    "notes": .array(summary.notes.map { .string($0) })
                ])
            }
            return .object(out)
        }

        register("backup_delete") { params in
            let fileName = try params.reqString("file_name")
            let service = BackupCenter.shared
            service.reload()
            guard let record = service.records.first(where: { $0.fileName == fileName }) else {
                throw ControlError.invalidParams("找不到备份文件 \(fileName)")
            }
            service.deleteBackup(record)
            return .object(["deleted": .string(fileName)])
        }

        register("backup_import") { params in
            let path = try params.reqString("path")
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.invalidParams("找不到文件 \(url.path)")
            }
            do {
                let record = try BackupCenter.shared.importBackup(from: url)
                return controlBackupRecordJSON(record)
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("backup_export") { params in
            let fileName = try params.reqString("file_name")
            let to = try params.reqString("to")
            let service = BackupCenter.shared
            service.reload()
            guard let record = service.records.first(where: { $0.fileName == fileName }) else {
                throw ControlError.invalidParams("找不到备份文件 \(fileName)")
            }
            let url = URL(fileURLWithPath: (to as NSString).expandingTildeInPath)
            do {
                try service.exportBackup(record, to: url)
                return .object(["exported_to": .string(url.path)])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("backup_settings_set") { params in
            let service = BackupCenter.shared
            if let raw = params.optStringArray("categories") {
                let parsed = raw.compactMap { BackupCategory(rawValue: $0) }
                guard parsed.count == raw.count else {
                    throw ControlError.invalidParams("categories 只能包含：\(BackupCategory.allCases.map(\.rawValue).joined(separator: "、"))")
                }
                for category in BackupCategory.allCases {
                    service.setCategory(category, enabled: parsed.contains(category))
                }
            }
            if let value = params["schedule_enabled"]?.boolValue { service.setScheduleEnabled(value) }
            if let raw = params.optString("frequency") {
                guard let frequency = BackupFrequency(rawValue: raw) else {
                    throw ControlError.invalidParams("frequency 只能是 daily / weekly")
                }
                service.setFrequency(frequency)
            }
            if let weekday = params.optInt("weekday") {
                guard (1...7).contains(weekday) else { throw ControlError.invalidParams("weekday 需要在 1 到 7 之间") }
                service.setWeekday(weekday)
            }
            if params.optInt("hour") != nil || params.optInt("minute") != nil {
                let settings = service.settings
                service.setTime(hour: max(0, min(params.optInt("hour") ?? settings.hour, 23)),
                                minute: max(0, min(params.optInt("minute") ?? settings.minute, 59)))
            }
            if let value = params["auto_cleanup"]?.boolValue { service.setAutoCleanup(value) }
            if let count = params.optInt("retention_count") { service.setRetentionCount(max(1, min(count, 365))) }
            return controlBackupSettingsJSON(service.settings)
        }

        // MARK: 卸载

        register("uninstall") { params in
            let confirm = params.optString("confirm") ?? ""
            guard confirm == "UNINSTALL" else {
                throw ControlError.invalidParams("卸载会删掉应用、配置和助手。请在参数里传 confirm=\"UNINSTALL\" 确认执行。")
            }
            let report = await Uninstaller.shared.execute()
            if report.appDeleted {
                // 先把响应送出去，再退出。
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 400_000_000)
                    Uninstaller.shared.quitApplication()
                }
            }
            return .object([
                "released_assertions": .bool(report.releasedAssertions),
                "disabled_sleep": .bool(report.disabledSleep),
                "helper_uninstalled": .bool(report.helperUninstalled),
                "configs_cleared": .bool(report.configsCleared),
                "auto_start_disabled": .bool(report.autoStartDisabled),
                "app_deleted": .bool(report.appDeleted),
                "errors": .array(report.errors.map { .string($0) })
            ])
        }

        // MARK: 音频控制

        register("audio_status") { _ in
            let manager = AudioControlManager.shared
            return .object([
                "enabled": .bool(manager.isEnabled),
                "menu_bar_enabled": .bool(manager.isMenuBarEnabled),
                "permission": .string(manager.permission.rawValue),
                "last_error": manager.lastError.map { .string($0) } ?? .null,
                "apps": .array(manager.controlledApps.map { app in
                    .object([
                        "key": .string(app.uniqueKey),
                        "display_name": .string(app.displayName),
                        "bundle_id": app.bundleID.map { .string($0) } ?? .null,
                        "volume": .number(app.volume),
                        "is_producing_audio": .bool(app.isProducingAudio)
                    ])
                })
            ])
        }

        register("audio_set_enabled") { params in
            let enabled = try params.reqBool("enabled")
            let manager = AudioControlManager.shared
            manager.setEnabled(enabled)
            return .object(["enabled": .bool(manager.isEnabled)])
        }

        register("audio_set_menu_bar") { params in
            let enabled = try params.reqBool("enabled")
            let manager = AudioControlManager.shared
            manager.setMenuBarEnabled(enabled)
            return .object(["menu_bar_enabled": .bool(manager.isMenuBarEnabled)])
        }

        register("audio_set_volume") { params in
            let key = try params.reqString("key")
            let volume = try params.reqDouble("volume")
            guard (0...1).contains(volume) else {
                throw ControlError.invalidParams("volume 需要在 0 到 1 之间")
            }
            let manager = AudioControlManager.shared
            guard let app = manager.controlledApps.first(where: { $0.uniqueKey == key || $0.bundleID == key || $0.displayName == key }) else {
                throw ControlError.invalidParams("找不到音频应用 \(key)，可先用 audio_status 查看 key")
            }
            manager.setVolume(volume, for: app)
            return .object(["key": .string(app.uniqueKey), "volume": .number(volume)])
        }

        register("audio_toggle_mute") { params in
            let key = try params.reqString("key")
            let manager = AudioControlManager.shared
            guard let app = manager.controlledApps.first(where: { $0.uniqueKey == key || $0.bundleID == key || $0.displayName == key }) else {
                throw ControlError.invalidParams("找不到音频应用 \(key)，可先用 audio_status 查看 key")
            }
            manager.toggleMute(forKey: app.uniqueKey)
            return .object(["key": .string(app.uniqueKey)])
        }

        // MARK: 进程优先级（nice）

        register("nice_list") { params in
            let query = params.optString("query")?.lowercased() ?? ""
            let limit = min(max(params.optInt("limit") ?? 60, 1), 400)
            let all = ProcessInventory.snapshot()
            var filtered = query.isEmpty ? all : all.filter { process in
                process.name.lowercased().contains(query) || process.executablePath.lowercased().contains(query)
            }
            filtered.sort { $0.pid < $1.pid }
            let slice = filtered.prefix(limit)
            return .object([
                "total": .number(Double(all.count)),
                "processes": .array(slice.map { process in
                    .object([
                        "pid": .number(Double(process.pid)),
                        "name": .string(process.name),
                        "nice": process.nice.map { .number(Double($0)) } ?? .null,
                        "path": .string(process.executablePath),
                        "bundle_id": process.bundleIdentifier.map { .string($0) } ?? .null
                    ])
                })
            ])
        }

        register("nice_set") { params in
            let pid = try params.reqInt("pid")
            let value = try params.reqInt("value")
            guard (-20...19).contains(value) else {
                throw ControlError.invalidParams("value 需要在 -20 到 19 之间")
            }
            guard pid > 0, pid <= Int(Int32.max) else {
                throw ControlError.invalidParams("pid 不合法")
            }
            do {
                let verified = try await ProcessNiceService.shared.setNice(value, of: pid_t(pid))
                return .object(["pid": .number(Double(pid)), "nice": .number(Double(verified))])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        // MARK: Hosts

        register("hosts_read") { _ in
            do {
                let snapshot = try await HostsService.shared.read()
                return .object([
                    "content": .string(snapshot.content),
                    "byte_count": .number(Double(snapshot.byteCount))
                ])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("hosts_write") { params in
            let content = try params.reqString("content")
            guard !content.isEmpty else { throw ControlError.invalidParams("content 不能为空") }
            do {
                let message = try await HostsService.shared.write(content)
                return .object(["message": .string(message)])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("hosts_editors_get") { _ in
            do {
                let snapshot = try await HostsService.shared.editors()
                return .object([
                    "uids": .array(snapshot.uids.map { .number(Double($0)) }),
                    "usernames": .array(snapshot.usernames.map { .string($0) }),
                    "is_empty": .bool(snapshot.isEmpty)
                ])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("hosts_editors_set") { params in
            let uids = params.optIntArray("uids") ?? []
            let usernames = params.optStringArray("usernames") ?? []
            do {
                let saved = try await HostsService.shared.setEditors(uids: uids, usernames: usernames)
                return .object([
                    "uids": .array(saved.uids.map { .number(Double($0)) }),
                    "usernames": .array(saved.usernames.map { .string($0) }),
                    "is_empty": .bool(saved.isEmpty)
                ])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        // MARK: Quarantine

        register("quarantine_scan") { params in
            let path = try controlExpandedDirectory(params.optString("path") ?? "~/Downloads")
            let recursive = params.boolValue("recursive", default: true)
            let includeHidden = params.boolValue("include_hidden", default: false)
            do {
                let entries = try QuarantineService.shared.scan(root: path, recursive: recursive, includeHidden: includeHidden)
                return .object([
                    "root": .string(path),
                    "count": .number(Double(entries.count)),
                    "entries": .array(entries.map(controlQuarantineEntryJSON))
                ])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("quarantine_clear_all") { params in
            let path = try controlExpandedDirectory(params.optString("path") ?? "~/Downloads")
            let recursive = params.boolValue("recursive", default: true)
            let includeHidden = params.boolValue("include_hidden", default: false)
            do {
                let report = try QuarantineService.shared.clearAll(root: path, recursive: recursive, includeHidden: includeHidden)
                return .object([
                    "root": .string(report.root),
                    "total_scanned": .number(Double(report.totalScanned)),
                    "total_cleared": .number(Double(report.totalCleared)),
                    "cleared_all": .bool(report.clearedAll)
                ])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }

        register("quarantine_clear_paths") { params in
            guard let paths = params.optStringArray("paths"), !paths.isEmpty else {
                throw ControlError.invalidParams("需要 paths 数组")
            }
            let expanded = paths.map { ($0 as NSString).expandingTildeInPath }
            let result = QuarantineService.shared.clear(paths: expanded)
            return .object([
                "cleared": .number(Double(result.cleared)),
                "failed": .array(result.failed.map { .object(["path": .string($0.0), "reason": .string($0.1)]) })
            ])
        }

        register("quarantine_repair_app") { params in
            let path = try controlExpandedDirectory(params.optString("path") ?? "")
            let outcomes = QuarantineService.shared.repairDamagedApp(at: path)
            return .object([
                "outcomes": .array(outcomes.map { outcome in
                    .object([
                        "step": .string(outcome.step),
                        "success": .bool(outcome.success),
                        "detail": .string(outcome.detail)
                    ])
                })
            ])
        }

        // MARK: AI 保活

        register("keepalive_tasks_list") { _ in
            let engine = KeepAliveEngine.shared
            return .object([
                "tasks": .array(engine.tasks.map { ControlJSON.encode($0) }),
                "is_running": .bool(engine.isRunning),
                "status": .string(controlKeepAliveStatusText(engine.status))
            ])
        }

        register("keepalive_task_upsert") { params in
            let engine = KeepAliveEngine.shared
            let existingID = params.optString("id").flatMap { UUID(uuidString: $0) }
            let existing = existingID.flatMap { id in engine.tasks.first { $0.id == id } }
            let name = params.optString("name") ?? existing?.name ?? ""
            let baseURL = params.optString("base_url") ?? existing?.baseURL ?? ""
            let model = params.optString("model") ?? existing?.model ?? ""
            guard !baseURL.isEmpty else { throw ControlError.invalidParams("需要 base_url") }
            let rawFormat = params.optString("format") ?? existing?.format.rawValue ?? KeepAliveFormat.openAI.rawValue
            guard let format = KeepAliveFormat(rawValue: rawFormat) else {
                throw ControlError.invalidParams("format 只能是 openai / anthropic")
            }
            var schedule = existing?.schedule ?? .default
            if let rawTimes = params.optStringArray("times") {
                var times: [KeepAliveTime] = []
                for text in rawTimes {
                    let parts = text.split(separator: ":")
                    guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]),
                          (0..<24).contains(hour), (0..<60).contains(minute) else {
                        throw ControlError.invalidParams("times 里的「\(text)」不是 HH:mm")
                    }
                    times.append(KeepAliveTime(hour: hour, minute: minute))
                }
                schedule.times = times
            }
            if let weekdays = params.optIntArray("weekdays") {
                guard weekdays.allSatisfy({ (1...7).contains($0) }) else {
                    throw ControlError.invalidParams("weekdays 只能是 1 到 7（1=周日）")
                }
                schedule.weekdays = Set(weekdays)
            }
            let id = existing?.id ?? UUID()
            var task = KeepAliveTask(
                id: id,
                name: name,
                baseURL: baseURL,
                format: format,
                model: model,
                apiKeyRef: existing?.apiKeyRef ?? KeepAliveStore.keychainAccount(for: id),
                schedule: schedule,
                requestTemplate: params.optString("request_template") ?? existing?.requestTemplate ?? KeepAliveDefaults.defaultRequestTemplate,
                isEnabled: params["is_enabled"]?.boolValue ?? existing?.isEnabled ?? true,
                lastRunAt: existing?.lastRunAt,
                lastResult: existing?.lastResult,
                createdAt: existing?.createdAt ?? Date())
            if let template = params.optString("request_template") { task.requestTemplate = template }
            let saved = engine.upsert(task)
            let stored = saved.first { $0.id == id } ?? task
            return ControlJSON.encode(stored)
        }

        register("keepalive_task_toggle") { params in
            let id = try controlUUID(params, key: "id")
            let enabled = try params.reqBool("enabled")
            let saved = KeepAliveEngine.shared.setEnabled(id, enabled)
            guard let task = saved.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到保活任务 \(id.uuidString)")
            }
            return ControlJSON.encode(task)
        }

        register("keepalive_task_remove") { params in
            let id = try controlUUID(params, key: "id")
            _ = KeepAliveEngine.shared.remove(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("keepalive_task_trigger") { params in
            let id = try controlUUID(params, key: "id")
            guard KeepAliveEngine.shared.tasks.contains(where: { $0.id == id }) else {
                throw ControlError.failed("找不到保活任务 \(id.uuidString)")
            }
            KeepAliveEngine.shared.triggerNow(id: id)
            return .object(["triggered": .string(id.uuidString)])
        }

        register("keepalive_task_restore_template") { params in
            let id = try controlUUID(params, key: "id")
            let saved = KeepAliveEngine.shared.restoreDefaultTemplate(id: id)
            guard let task = saved.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到保活任务 \(id.uuidString)")
            }
            return ControlJSON.encode(task)
        }

        register("keepalive_set_api_key") { params in
            let id = try controlUUID(params, key: "id")
            let apiKey = try params.reqString("api_key")
            guard let task = KeepAliveEngine.shared.tasks.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到保活任务 \(id.uuidString)")
            }
            do {
                try await KeepAliveStore.writeAPIKey(apiKey, account: task.apiKeyRef)
                return .object(["saved": .bool(true), "account": .string(task.apiKeyRef)])
            } catch {
                throw ControlError.failed((error as? LocalizedError)?.errorDescription ?? String(describing: error))
            }
        }
    }
}

// MARK: - 编码辅助

private func controlExpandedDirectory(_ raw: String) throws -> String {
    let path = (raw as NSString).expandingTildeInPath
    var isDirectory: ObjCBool = false
    guard !path.isEmpty, FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
        throw ControlError.invalidParams("目录不存在：\(raw)")
    }
    return path
}

private func controlQuarantineEntryJSON(_ entry: QuarantineService.Entry) -> JSONValue {
    .object([
        "path": .string(entry.path),
        "size": .number(Double(entry.size)),
        "modified_at": ControlJSON.date(entry.modifiedAt),
        "value": .string(entry.value),
        "is_app_bundle": .bool(entry.isAppBundle),
        "app_contents_quarantined": .number(Double(entry.appContentsQuarantined))
    ])
}

private func controlBackupRecordJSON(_ record: BackupRecord) -> JSONValue {
    .object([
        "file_name": .string(record.fileName),
        "path": .string(record.url.path),
        "size_bytes": .number(Double(record.sizeBytes)),
        "created_at": ControlJSON.date(record.createdAt),
        "categories": .array(record.categories.map { .string($0.rawValue) })
    ])
}

private func controlBackupSettingsJSON(_ settings: BackupSettings) -> JSONValue {
    .object([
        "categories": .array(settings.selectedCategories.map(\.rawValue).sorted().map { .string($0) }),
        "schedule_enabled": .bool(settings.scheduleEnabled),
        "frequency": .string(settings.frequency.rawValue),
        "weekday": .number(Double(settings.weekday)),
        "hour": .number(Double(settings.hour)),
        "minute": .number(Double(settings.minute)),
        "auto_cleanup": .bool(settings.autoCleanup),
        "retention_count": .number(Double(settings.retentionCount))
    ])
}

private func controlKeepAliveStatusText(_ status: KeepAliveEngine.Status) -> String {
    switch status {
    case .running: return "running"
    case .paused: return "paused"
    case .notConfigured: return "not_configured"
    case .unavailable(let message): return "unavailable: \(message)"
    }
}

func controlUpdatePhaseJSON(_ phase: UpdateManager.Phase) -> JSONValue {
    switch phase {
    case .idle:
        return .object(["state": .string("idle"), "busy": .bool(false), "text": .string(phase.text)])
    case .checking:
        return .object(["state": .string("checking"), "busy": .bool(true), "text": .string(phase.text)])
    case .upToDate(let current):
        return .object(["state": .string("up_to_date"), "busy": .bool(false), "current": .string(current), "text": .string(phase.text)])
    case .available(let version):
        return .object(["state": .string("available"), "busy": .bool(false), "version": .string(version), "text": .string(phase.text)])
    case .downloading(let version, let progress):
        return .object(["state": .string("downloading"), "busy": .bool(true), "version": .string(version), "progress": .number(progress), "text": .string(phase.text)])
    case .verifying(let version):
        return .object(["state": .string("verifying"), "busy": .bool(true), "version": .string(version), "text": .string(phase.text)])
    case .ready(let version):
        return .object(["state": .string("ready"), "busy": .bool(true), "version": .string(version), "text": .string(phase.text)])
    case .installing(let version):
        return .object(["state": .string("installing"), "busy": .bool(true), "version": .string(version), "text": .string(phase.text)])
    case .awaitingAuthorization(let version):
        return .object(["state": .string("awaiting_authorization"), "busy": .bool(true), "version": .string(version), "text": .string(phase.text)])
    case .relaunching(let version):
        return .object(["state": .string("relaunching"), "busy": .bool(true), "version": .string(version), "text": .string(phase.text)])
    case .installFailed(let version, let reason):
        return .object(["state": .string("install_failed"), "busy": .bool(false), "version": .string(version), "reason": .string(reason), "text": .string(phase.text)])
    case .failed(let message):
        return .object(["state": .string("failed"), "busy": .bool(false), "message": .string(message), "text": .string(phase.text)])
    }
}
