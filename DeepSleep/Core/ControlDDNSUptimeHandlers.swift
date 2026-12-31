//
//  ControlDDNSUptimeHandlers.swift
//  Deep Sleep
//
//  控制接口：DDNS、Mini Uptime（含 WebUI）、网络工具、照片管理。
//

import Foundation

extension ControlRouter {

    func registerDDNSUptimeHandlers() {

        // MARK: DDNS

        register("ddns_status") { _ in
            let service = DDNSService.shared
            var states: [String: JSONValue] = [:]
            for (id, state) in service.ruleStates {
                states[id.uuidString] = .object([
                    "last_checked_at": ControlJSON.date(state.lastCheckedAt),
                    "last_ipv4": state.lastIPv4.map { .string($0) } ?? .null,
                    "last_ipv6": state.lastIPv6.map { .string($0) } ?? .null,
                    "last_action": state.lastAction.map { .string($0) } ?? .null,
                    "last_error": state.lastError.map { .string($0) } ?? .null,
                    "last_success_at": ControlJSON.date(state.lastSuccessAt)
                ])
            }
            return .object([
                "accounts": .array(service.accounts.map { account in
                    .object([
                        "id": .string(account.id.uuidString),
                        "name": .string(account.name),
                        "provider": .string(account.provider.rawValue)
                    ])
                }),
                "rules": .array(service.rules.map { rule in
                    .object([
                        "id": .string(rule.id.uuidString),
                        "account_id": .string(rule.accountID.uuidString),
                        "zone": .string(rule.zone),
                        "name": .string(rule.name),
                        "ipv4_enabled": .bool(rule.ipv4Enabled),
                        "ipv6_enabled": .bool(rule.ipv6Enabled),
                        "ttl": .number(Double(rule.ttl)),
                        "interval_seconds": .number(Double(rule.intervalSeconds)),
                        "is_enabled": .bool(rule.isEnabled)
                    ])
                }),
                "rule_states": .object(states),
                "is_running": .bool(service.isRunning),
                "is_refreshing_records": .bool(service.isRefreshingRecords),
                "last_error": service.lastError.map { .string($0) } ?? .null
            ])
        }

        register("ddns_add_account") { params in
            let name = try params.reqString("name")
            let providerRaw = try params.reqString("provider")
            guard let provider = DDNSProviderKind(rawValue: providerRaw) else {
                throw ControlError.invalidParams("provider 只能是 \(DDNSProviderKind.allCases.map(\.rawValue).joined(separator: "、"))")
            }
            let primary = try params.reqString("primary")
            let secondary = params.optString("secondary")
            let credential = DDNSCredential(primary: primary, secondary: secondary)
            let errors = DDNSService.shared.addAccount(name: name, provider: provider, credential: credential)
            guard errors.isEmpty else {
                throw ControlError.invalidParams(errors.map(\.message).joined(separator: "；"))
            }
            return .object(["accounts": .number(Double(DDNSService.shared.accounts.count))])
        }

        register("ddns_update_account") { params in
            let id = try controlUUID(params, key: "id")
            let service = DDNSService.shared
            guard let account = service.accounts.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到 DDNS 账户 \(id.uuidString)")
            }
            let name = params.optString("name") ?? account.name
            var credential: DDNSCredential?
            if let primary = params.optString("primary") {
                credential = DDNSCredential(primary: primary, secondary: params.optString("secondary"))
            }
            let errors = service.updateAccount(id: id, name: name, credential: credential)
            guard errors.isEmpty else {
                throw ControlError.invalidParams(errors.map(\.message).joined(separator: "；"))
            }
            return .object(["id": .string(id.uuidString), "name": .string(name)])
        }

        register("ddns_remove_account") { params in
            let id = try controlUUID(params, key: "id")
            let removed = DDNSService.shared.removeAccount(id: id)
            return .object(["removed": .bool(removed), "id": .string(id.uuidString)])
        }

        register("ddns_add_rule") { params in
            let accountID = try controlUUID(params, key: "account_id")
            let rule = DDNSRule(
                accountID: accountID,
                zone: try params.reqString("zone"),
                name: params.optString("name") ?? "@",
                ipv4Enabled: params.boolValue("ipv4_enabled", default: true),
                ipv6Enabled: params.boolValue("ipv6_enabled", default: true),
                ttl: params.optInt("ttl") ?? 600,
                intervalSeconds: params.optInt("interval_seconds") ?? 300,
                isEnabled: params.boolValue("is_enabled", default: true))
            let service = DDNSService.shared
            let errors = service.addRule(rule)
            guard errors.isEmpty else {
                throw ControlError.invalidParams(errors.map(\.message).joined(separator: "；"))
            }
            await service.syncRule(id: rule.id)
            return .object([
                "id": .string(rule.id.uuidString),
                "state": controlDDNSStateJSON(service.state(for: rule.id))
            ])
        }

        register("ddns_update_rule") { params in
            let id = try controlUUID(params, key: "id")
            let service = DDNSService.shared
            guard let existing = service.rules.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到 DDNS 规则 \(id.uuidString)")
            }
            var rule = existing
            if let zone = params.optString("zone") { rule.zone = zone }
            if let name = params.optString("name") { rule.name = name }
            if let value = params["ipv4_enabled"]?.boolValue { rule.ipv4Enabled = value }
            if let value = params["ipv6_enabled"]?.boolValue { rule.ipv6Enabled = value }
            if let ttl = params.optInt("ttl") { rule.ttl = ttl }
            if let interval = params.optInt("interval_seconds") { rule.intervalSeconds = interval }
            if let value = params["is_enabled"]?.boolValue { rule.isEnabled = value }
            let errors = service.updateRule(rule)
            guard errors.isEmpty else {
                throw ControlError.invalidParams(errors.map(\.message).joined(separator: "；"))
            }
            await service.syncRule(id: rule.id)
            return .object(["id": .string(id.uuidString), "state": controlDDNSStateJSON(service.state(for: rule.id))])
        }

        register("ddns_remove_rule") { params in
            let id = try controlUUID(params, key: "id")
            DDNSService.shared.removeRule(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("ddns_set_rule_enabled") { params in
            let id = try controlUUID(params, key: "id")
            let enabled = try params.reqBool("enabled")
            DDNSService.shared.setRuleEnabled(id: id, enabled: enabled)
            return .object(["id": .string(id.uuidString), "enabled": .bool(enabled)])
        }

        register("ddns_sync_rule") { params in
            let id = try controlUUID(params, key: "id")
            let service = DDNSService.shared
            await service.syncRule(id: id)
            return controlDDNSStateJSON(service.state(for: id))
        }

        register("ddns_sync_all") { _ in
            await DDNSService.shared.syncAllRules()
            return .object([
                "rules": .number(Double(DDNSService.shared.rules.count)),
                "last_error": DDNSService.shared.lastError.map { .string($0) } ?? .null
            ])
        }

        register("ddns_refresh_records") { params in
            let service = DDNSService.shared
            let accountID = params.optString("account_id").flatMap { UUID(uuidString: $0) }
            await service.refreshRecords(accountID: accountID)
            return .object([
                "zones": .number(Double(service.zones.count)),
                "records": .number(Double(service.records.count)),
                "last_error": service.lastError.map { .string($0) } ?? .null
            ])
        }

        // MARK: Mini Uptime

        register("uptime_status") { _ in
            let service = MiniUptimeService.shared
            let web = MiniUptimeWebServer.shared
            return .object([
                "monitors": .array(service.monitors.map { controlUptimeMonitorJSON($0) }),
                "maintenance_events": .array(service.maintenanceEvents.map { event in
                    .object([
                        "id": .string(event.id.uuidString),
                        "title": .string(event.title),
                        "note": .string(event.note),
                        "starts_at": ControlJSON.date(event.startsAt),
                        "ends_at": ControlJSON.date(event.endsAt),
                        "monitor_ids": .array(event.monitorIDs.map { .string($0.uuidString) })
                    ])
                }),
                "is_running": .bool(service.isRunning),
                "is_paused": .bool(service.isPaused),
                "last_tick_at": ControlJSON.date(service.lastTickAt),
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "web": controlUptimeWebStateJSON(web.state, preferredPort: web.preferredPort, ipv6Enabled: web.ipv6Enabled)
            ])
        }

        register("uptime_add_monitor") { params in
            let config = try controlUptimeConfig(from: params, existing: nil)
            let errors = MiniUptimeService.shared.addMonitor(config)
            guard errors.isEmpty else {
                throw ControlError.invalidParams(errors.map(\.rawValue).joined(separator: "；"))
            }
            return .object(["id": .string(config.id.uuidString)])
        }

        register("uptime_update_monitor") { params in
            let id = try controlUUID(params, key: "id")
            let service = MiniUptimeService.shared
            guard let existing = service.monitors.first(where: { $0.id == id })?.config else {
                throw ControlError.failed("找不到监控 \(id.uuidString)")
            }
            let config = try controlUptimeConfig(from: params, existing: existing)
            let errors = service.updateMonitor(config)
            guard errors.isEmpty else {
                throw ControlError.invalidParams(errors.map(\.rawValue).joined(separator: "；"))
            }
            return .object(["id": .string(id.uuidString)])
        }

        register("uptime_remove_monitor") { params in
            let id = try controlUUID(params, key: "id")
            MiniUptimeService.shared.removeMonitor(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("uptime_set_enabled") { params in
            let id = try controlUUID(params, key: "id")
            let enabled = try params.reqBool("enabled")
            MiniUptimeService.shared.setEnabled(enabled, for: id)
            return .object(["id": .string(id.uuidString), "enabled": .bool(enabled)])
        }

        register("uptime_probe_now") { params in
            let id = try controlUUID(params, key: "id")
            let service = MiniUptimeService.shared
            guard service.monitors.contains(where: { $0.id == id }) else {
                throw ControlError.failed("找不到监控 \(id.uuidString)")
            }
            await service.probeNow(id: id)
            if let monitor = service.monitors.first(where: { $0.id == id }) {
                return controlUptimeMonitorJSON(monitor)
            }
            return .object(["probed": .string(id.uuidString)])
        }

        register("uptime_pause") { _ in
            MiniUptimeService.shared.pause()
            return .object(["is_paused": .bool(MiniUptimeService.shared.isPaused)])
        }

        register("uptime_resume") { _ in
            MiniUptimeService.shared.resume()
            return .object(["is_paused": .bool(MiniUptimeService.shared.isPaused)])
        }

        register("uptime_publish_maintenance") { params in
            let startsAt = try ControlDateParser.date(from: params, atKey: "starts_at", inMinutesKey: "starts_in_minutes")
            let endsAt = try ControlDateParser.date(from: params, atKey: "ends_at", inMinutesKey: "ends_in_minutes")
            guard endsAt > startsAt else {
                throw ControlError.invalidParams("ends_at 必须晚于 starts_at")
            }
            let monitorIDs = (params.optStringArray("monitor_ids") ?? []).compactMap { UUID(uuidString: $0) }
            let event = MiniUptimeMaintenanceEvent(
                title: try params.reqString("title"),
                note: params.optString("note") ?? "",
                startsAt: startsAt,
                endsAt: endsAt,
                monitorIDs: monitorIDs)
            MiniUptimeService.shared.publishMaintenanceEvent(event)
            return .object(["id": .string(event.id.uuidString)])
        }

        register("uptime_remove_maintenance") { params in
            let id = try controlUUID(params, key: "id")
            MiniUptimeService.shared.removeMaintenanceEvent(id: id)
            return .object(["removed": .string(id.uuidString)])
        }

        register("uptime_web_start") { params in
            let web = MiniUptimeWebServer.shared
            let port = params.optInt("port").flatMap { UInt16(exactly: $0) }
            web.start(port: port, ipv6: params["ipv6"]?.boolValue)
            return controlUptimeWebStateJSON(web.state, preferredPort: web.preferredPort, ipv6Enabled: web.ipv6Enabled)
        }

        register("uptime_web_stop") { _ in
            let web = MiniUptimeWebServer.shared
            web.stop()
            return controlUptimeWebStateJSON(web.state, preferredPort: web.preferredPort, ipv6Enabled: web.ipv6Enabled)
        }

        register("uptime_web_settings") { params in
            let web = MiniUptimeWebServer.shared
            if let port = params.optInt("port") {
                guard let value = UInt16(exactly: port) else {
                    throw ControlError.invalidParams("port 不合法")
                }
                web.preferredPort = value
            }
            if let ipv6 = params["ipv6"]?.boolValue {
                web.ipv6Enabled = ipv6
            }
            return controlUptimeWebStateJSON(web.state, preferredPort: web.preferredPort, ipv6Enabled: web.ipv6Enabled)
        }

        // MARK: 网络工具

        register("network_whois") { params in
            let target = try params.reqString("target")
            let result = await NetworkToolService().runWhois(target: target)
            return controlNetworkResultJSON(result)
        }

        register("network_dns") { params in
            let host = try params.reqString("host")
            let rawType = params.optString("type") ?? "A"
            guard let type = DNSRecordType(rawValue: rawType) else {
                throw ControlError.invalidParams("type 只能是 A / AAAA / MX / TXT / NS")
            }
            let server = params.optString("server")
            let result = await NetworkToolService().runDNS(host: host, type: type, server: server)
            return controlNetworkResultJSON(result)
        }

        register("network_ping") { params in
            let host = try params.reqString("host")
            let count = min(max(params.optInt("count") ?? 4, 1), 20)
            let result = await NetworkToolService().runPing(host: host, count: count)
            return controlNetworkResultJSON(result)
        }

        // MARK: 照片管理

        register("photo_status") { _ in
            let service = PhotoImportService.shared
            let records: [JSONValue] = service.records.prefix(20).map { record in
                .object([
                    "file_name": .string(record.fileName),
                    "path": .string(record.path),
                    "size": .number(Double(record.size)),
                    "finished_at": ControlJSON.date(record.finishedAt),
                    "imported": .bool(record.imported),
                    "trashed": .bool(record.trashed)
                ])
            }
            return .object([
                "folder_paths": .array(service.folderPaths.map { .string($0) }),
                "is_watching": .bool(service.isWatching),
                "move_to_trash": .bool(service.moveToTrash),
                "photos_permission": .string(service.photosPermission.rawValue),
                "is_scanning": .bool(service.isScanning),
                "ledger_count": .number(Double(service.ledgerCount)),
                "total_imported": .number(Double(service.totalImported)),
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "status_message": .string(service.statusMessage),
                "records": .array(records)
            ])
        }

        register("photo_add_folder") { params in
            let path = (try params.reqString("path") as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw ControlError.invalidParams("文件夹不存在：\(path)")
            }
            let ok = await PhotoImportService.shared.startWatching(folderPath: path)
            if !ok, let error = PhotoImportService.shared.lastError {
                throw ControlError.failed(error)
            }
            return .object([
                "added": .bool(ok),
                "folder_paths": .array(PhotoImportService.shared.folderPaths.map { .string($0) }),
                "is_watching": .bool(PhotoImportService.shared.isWatching)
            ])
        }

        register("photo_remove_folder") { params in
            let path = (try params.reqString("path") as NSString).expandingTildeInPath
            PhotoImportService.shared.removeFolder(path: path)
            return .object(["folder_paths": .array(PhotoImportService.shared.folderPaths.map { .string($0) })])
        }

        register("photo_scan") { _ in
            let service = PhotoImportService.shared
            await service.scanAndProcess()
            return .object([
                "is_scanning": .bool(service.isScanning),
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "status_message": .string(service.statusMessage)
            ])
        }

        register("photo_stop") { _ in
            PhotoImportService.shared.stopWatching()
            return .object(["is_watching": .bool(PhotoImportService.shared.isWatching)])
        }

        register("photo_resume") { _ in
            let ok = PhotoImportService.shared.resumeWatching()
            if !ok, let error = PhotoImportService.shared.lastError {
                throw ControlError.failed(error)
            }
            return .object(["is_watching": .bool(PhotoImportService.shared.isWatching)])
        }

        register("photo_set_move_to_trash") { params in
            let enabled = try params.reqBool("enabled")
            PhotoImportService.shared.setMoveToTrash(enabled)
            return .object(["move_to_trash": .bool(PhotoImportService.shared.moveToTrash)])
        }

        register("photo_clear_records") { _ in
            PhotoImportService.shared.clearRecords()
            return .object(["records": .number(Double(PhotoImportService.shared.records.count))])
        }

        register("photo_request_permission") { _ in
            let permission = await PhotoImportService.shared.requestPhotosAuthorization()
            return .object(["photos_permission": .string(permission.rawValue)])
        }
    }

    func registerPhotoHandlers() {
        // 照片管理的方法统一在 registerDDNSUptimeHandlers 里注册。
    }
}

// MARK: - 辅助编码

private func controlDDNSStateJSON(_ state: DDNSRuleState) -> JSONValue {
    .object([
        "last_checked_at": ControlJSON.date(state.lastCheckedAt),
        "last_ipv4": state.lastIPv4.map { .string($0) } ?? .null,
        "last_ipv6": state.lastIPv6.map { .string($0) } ?? .null,
        "last_action": state.lastAction.map { .string($0) } ?? .null,
        "last_error": state.lastError.map { .string($0) } ?? .null,
        "last_success_at": ControlJSON.date(state.lastSuccessAt)
    ])
}

private func controlUptimeMonitorJSON(_ monitor: MiniUptimeMonitor) -> JSONValue {
    var out: [String: JSONValue] = [
        "id": .string(monitor.id.uuidString),
        "name": .string(monitor.config.name),
        "kind": .string(monitor.config.kind.rawValue),
        "target": .string(monitor.config.target),
        "port": monitor.config.port.map { .number(Double($0)) } ?? .null,
        "path": .string(monitor.config.path),
        "address_family": .string(monitor.config.addressFamily.rawValue),
        "interval_seconds": .number(Double(monitor.config.intervalSeconds)),
        "timeout_seconds": .number(Double(monitor.config.timeoutSeconds)),
        "is_enabled": .bool(monitor.config.isEnabled),
        "status": .string(monitor.status.rawValue),
        "status_text": .string(monitor.statusText)
    ]
    if let result = monitor.lastResult {
        out["last_result"] = .object([
            "timestamp": ControlJSON.date(result.timestamp),
            "succeeded": .bool(result.succeeded),
            "latency_milliseconds": .number(result.latencyMilliseconds),
            "detail": .string(result.detail)
        ])
    } else {
        out["last_result"] = .null
    }
    return .object(out)
}

private func controlUptimeWebStateJSON(_ state: MiniUptimeWebServerState,
                                       preferredPort: UInt16,
                                       ipv6Enabled: Bool) -> JSONValue {
    .object([
        "is_running": .bool(state.isRunning),
        "port": .number(Double(state.port)),
        "preferred_port": .number(Double(preferredPort)),
        "ipv4_bound": .bool(state.ipv4Bound),
        "ipv6_bound": .bool(state.ipv6Bound),
        "ipv6_enabled": .bool(ipv6Enabled),
        "error": state.error.map { .string($0) } ?? .null,
        "request_count": .number(Double(state.requestCount)),
        "started_at": ControlJSON.date(state.startedAt)
    ])
}

private func controlNetworkResultJSON(_ result: NetworkToolRunResult) -> JSONValue {
    var status: JSONValue
    switch result.status {
    case .succeeded: status = .object(["state": .string("succeeded")])
    case .cancelled: status = .object(["state": .string("cancelled")])
    case .timedOut: status = .object(["state": .string("timed_out")])
    case .unavailable(let message): status = .object(["state": .string("unavailable"), "message": .string(message)])
    case .launchFailed(let message): status = .object(["state": .string("launch_failed"), "message": .string(message)])
    case .exited(let code): status = .object(["state": .string("exited"), "code": .number(Double(code))])
    }
    return .object([
        "status": status,
        "stdout": .string(result.rawStdout),
        "stderr": .string(result.rawStderr)
    ])
}

private func controlUptimeConfig(from params: JSONValue, existing: MiniUptimeMonitorConfig?) throws -> MiniUptimeMonitorConfig {
    let fallback = existing ?? MiniUptimeMonitorConfig.empty
    let kindRaw = params.optString("kind") ?? fallback.kind.rawValue
    guard let kind = MiniUptimeProbeKind(rawValue: kindRaw) else {
        throw ControlError.invalidParams("kind 只能是 http / tcp / ping / dns")
    }
    let familyRaw = params.optString("address_family") ?? fallback.addressFamily.rawValue
    guard let family = MiniUptimeAddressFamily(rawValue: familyRaw) else {
        throw ControlError.invalidParams("address_family 只能是 automatic / ipv4 / ipv6")
    }
    return MiniUptimeMonitorConfig(
        id: existing?.id ?? UUID(),
        name: params.optString("name") ?? fallback.name,
        kind: kind,
        target: params.optString("target") ?? fallback.target,
        port: params.optInt("port") ?? existing?.port,
        path: params.optString("path") ?? fallback.path,
        addressFamily: family,
        intervalSeconds: params.optInt("interval_seconds") ?? fallback.intervalSeconds,
        timeoutSeconds: params.optInt("timeout_seconds") ?? fallback.timeoutSeconds,
        retries: params.optInt("retries") ?? fallback.retries,
        retryDelaySeconds: params.optInt("retry_delay_seconds") ?? fallback.retryDelaySeconds,
        failureThreshold: params.optInt("failure_threshold") ?? fallback.failureThreshold,
        recoveryThreshold: params.optInt("recovery_threshold") ?? fallback.recoveryThreshold,
        isEnabled: params["is_enabled"]?.boolValue ?? existing?.isEnabled ?? true,
        notifyOnDown: params["notify_on_down"]?.boolValue ?? existing?.notifyOnDown ?? true)
}
