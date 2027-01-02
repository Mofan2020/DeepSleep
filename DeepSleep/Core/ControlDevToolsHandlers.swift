//
//  ControlDevToolsHandlers.swift
//  Deep Sleep
//
//  控制接口：开发者工具（软件包目录 / 安装 / 服务 / 日志 / 端口 / 运行环境 / 诊断）。
//

import Foundation

extension ControlRouter {

    func registerDevToolsHandlers() {

        // MARK: 总览与目录

        register("devtools_status") { _ in
            let service = DevToolsService.shared
            return .object([
                "installation_count": .number(Double(service.installations.count)),
                "running_count": .number(Double(service.runningCount())),
                "site_count": .number(Double(service.sites.count)),
                "catalog_kind_count": .number(Double(service.catalog.fileRepresentation.entries.count)),
                "refreshing_catalog": .bool(service.refreshingCatalog),
                "catalog_refresh_summary": service.catalogRefreshSummary.map { .string($0) } ?? .null,
                "catalog_last_refreshed_at": ControlJSON.date(service.catalogLastRefreshedAt),
                "hosts_warning": service.hostsWarning.map { .string($0) } ?? .null,
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "root_path": .string(service.paths.root.path),
                "bin_path": .string(service.paths.binDirectory.path)
            ])
        }

        register("devtools_catalog") { _ in
            let service = DevToolsService.shared
            let file = service.catalog.fileRepresentation
            var out = ControlJSON.encode(file)
            if out["generated_at"] == nil {
                out = .object([
                    "version": .number(Double(file.version)),
                    "generated_at": file.generatedAt.map { .string($0) } ?? .null,
                    "entries": .array(file.entries.map { ControlJSON.encode($0) })
                ])
            }
            return out
        }

        register("devtools_refresh_catalog") { _ in
            let service = DevToolsService.shared
            await service.refreshCatalog()
            return .object([
                "summary": service.catalogRefreshSummary.map { .string($0) } ?? .null,
                "last_refreshed_at": ControlJSON.date(service.catalogLastRefreshedAt),
                "kind_count": .number(Double(service.catalog.fileRepresentation.entries.count)),
                "refreshing": .bool(service.refreshingCatalog)
            ])
        }

        register("devtools_settings_get") { _ in
            let service = DevToolsService.shared
            return .object([
                "settings": ControlJSON.encode(service.settings),
                "auto_refresh_catalog_interval_hours": .number(Double(DevToolsSettings.autoRefreshCatalogIntervalHours))
            ])
        }

        register("devtools_settings_set") { params in
            let service = DevToolsService.shared
            var failure: String?
            service.updateSettings { settings in
                if let raw = params.optString("download_policy") {
                    if let policy = DevDownloadPolicy(rawValue: raw) {
                        settings.downloadPolicy = policy
                    } else {
                        failure = "download_policy 只能是 automatic / chinaFirst / officialOnly"
                    }
                }
                if let value = params.optString("custom_github_proxy_prefix") {
                    settings.customGitHubProxyPrefix = value
                }
                if let value = params["zsh_block_enabled"]?.boolValue {
                    settings.zshBlockEnabled = value
                }
                if let value = params["confirm_quit_with_services"]?.boolValue {
                    settings.confirmQuitWithServices = value
                }
                if let value = params.optInt("adminer_port") {
                    settings.adminerPort = max(1, min(value, 65535))
                }
                if let value = params["auto_refresh_catalog"]?.boolValue {
                    settings.autoRefreshCatalog = value
                }
            }
            if let failure { throw ControlError.invalidParams(failure) }
            return .object(["settings": ControlJSON.encode(service.settings)])
        }

        // MARK: 安装与安装进度

        register("devtools_installations") { _ in
            let service = DevToolsService.shared
            let items: [JSONValue] = service.installations.map { installation in
                let state = service.state(for: installation.id)
                return .object([
                    "installation": ControlJSON.encode(installation),
                    "status": .string(state.status.rawValue),
                    "pid": state.pid.map { .number(Double($0)) } ?? .null,
                    "last_error": state.lastError.map { .string($0) } ?? .null,
                    "port_conflict": state.portConflict.map { controlDevPortConflictJSON($0) } ?? .null
                ])
            }
            return .object(["installations": .array(items)])
        }

        register("devtools_install") { params in
            let kind = try controlDevToolKind(params)
            let version = try params.reqString("version")
            let method = try controlDevInstallMethod(params)
            let routeURL = params.optString("preferred_route_url").flatMap { URL(string: $0) }
            let sourceArguments = params.optString("source_arguments")
            let phpExtensions = try controlDevPHPExtensions(params)
            if phpExtensions != nil && kind != .php {
                throw ControlError.invalidParams("extensions 只适用于 php")
            }
            let service = DevToolsService.shared
            guard service.catalog.release(kind: kind, version: version) != nil else {
                throw ControlError.invalidParams("目录里没有 \(kind.rawValue) 的版本 \(version)，先用 devtools_catalog 查看可用版本")
            }
            if service.isInstalled(kind: kind, version: version) {
                throw ControlError.unsupported("\(kind.rawValue) \(version) 已经安装")
            }
            let task = service.startInstall(kind: kind, version: version, method: method,
                                            preferredRouteURL: routeURL, phpExtensions: phpExtensions,
                                            sourceArguments: sourceArguments)
            guard task != nil else {
                throw ControlError.failed("没有开始安装（可能同一个版本正在安装，或者不支持这种安装方式）")
            }
            var payload: [String: JSONValue] = [
                "started": .bool(true),
                "kind": .string(kind.rawValue),
                "version": .string(version),
                "method": .string(method.rawValue)
            ]
            if let phpExtensions {
                payload["extensions"] = .array(phpExtensions.map { .string($0.rawValue) })
            }
            return .object(payload)
        }

        register("devtools_install_progress") { params in
            let kind = try controlDevToolKind(params)
            let version = try params.reqString("version")
            let service = DevToolsService.shared
            let key = service.installKey(kind, version)
            var out: [String: JSONValue] = [
                "key": .string(key),
                "installing": .bool(service.installingKeys.contains(key)),
                "cancelling": .bool(service.cancellingKeys.contains(key)),
                "error": service.installErrors[key].map { .string($0) } ?? .null
            ]
            if let progress = service.installProgress[key] {
                out["progress"] = .object([
                    "stage": .string(progress.stage.rawValue),
                    "detail": .string(progress.detail),
                    "fraction": progress.fraction.map { .number($0) } ?? .null
                ])
            } else {
                out["progress"] = .null
            }
            return .object(out)
        }

        register("devtools_cancel_install") { params in
            let kind = try controlDevToolKind(params)
            let version = try params.reqString("version")
            DevToolsService.shared.cancelInstall(kind: kind, version: version)
            return .object([
                "cancelling": .bool(DevToolsService.shared.cancellingKeys.contains(
                    DevToolsService.shared.installKey(kind, version)))
            ])
        }

        register("devtools_uninstall") { params in
            let id = try controlUUID(params, key: "id")
            await DevToolsService.shared.uninstall(id)
            return .object(["uninstalled": .string(id.uuidString)])
        }

        // MARK: 服务生命周期

        register("devtools_start") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard service.installations.contains(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            await service.start(id)
            return controlDevServiceStateJSON(id)
        }

        register("devtools_stop") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard service.installations.contains(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            await service.stop(id)
            return controlDevServiceStateJSON(id)
        }

        register("devtools_restart") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard service.installations.contains(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            await service.restart(id)
            return controlDevServiceStateJSON(id)
        }

        register("devtools_service_state") { params in
            let service = DevToolsService.shared
            if let raw = params.optString("id"), let id = UUID(uuidString: raw) {
                return controlDevServiceStateJSON(id)
            }
            // 不带 id：列出所有在运行 / 有状态的服务。
            let running = service.runningInstallations()
            return .object([
                "running": .array(running.map { installation in
                    .object([
                        "id": .string(installation.id.uuidString),
                        "display_name": .string(installation.displayName),
                        "status": .string(service.state(for: installation.id).status.rawValue),
                        "pid": service.state(for: installation.id).pid.map { .number(Double($0)) } ?? .null
                    ])
                })
            ])
        }

        // MARK: 配置

        register("devtools_update_config") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard let installation = service.installations.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            guard let rawValues = params.optObject("values") else {
                throw ControlError.invalidParams("需要 values 对象（键是配置项名，值是字符串 / 数字 / 布尔）")
            }
            var values: [String: DevConfigValue] = [:]
            for (key, value) in rawValues.objectValue ?? [:] {
                if let text = value.stringValue {
                    values[key] = .string(text)
                } else if let flag = value.boolValue {
                    values[key] = .bool(flag)
                } else if let number = value.intValue {
                    values[key] = .int(number)
                } else if value.isNull {
                    continue
                } else {
                    throw ControlError.invalidParams("配置项 \(key) 的值必须是字符串、整数或布尔")
                }
            }
            var rawOverrides: [String: String] = installation.rawOverrides
            if let raw = params.optObject("raw_overrides") {
                for (key, value) in raw.objectValue ?? [:] {
                    if value.isNull {
                        rawOverrides.removeValue(forKey: key)
                    } else if let text = value.stringValue {
                        rawOverrides[key] = text
                    }
                }
            }
            do {
                try service.updateConfig(id: id, values: values, rawOverrides: rawOverrides)
                return .object([
                    "id": .string(id.uuidString),
                    "config": ControlJSON.encode(service.resolvedConfig(for: installation))
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_reset_config") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard let installation = service.installations.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            service.resetConfig(id: id)
            return .object([
                "id": .string(id.uuidString),
                "config": ControlJSON.encode(service.resolvedConfig(for: installation))
            ])
        }

        // MARK: 日志与运行环境

        register("devtools_read_log") { params in
            let id = try controlUUID(params, key: "id")
            let maxBytes = min(max(params.optInt("max_bytes") ?? 65536, 1024), 1_048_576)
            let service = DevToolsService.shared
            guard service.installations.contains(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            let text = service.readLog(for: id, maxBytes: maxBytes)
            return .object([
                "text": .string(text),
                "log_path": service.logFileURL(for: id).map { .string($0.path) } ?? .null
            ])
        }

        register("devtools_build_log") { params in
            let kind = try controlDevToolKind(params)
            let version = try params.reqString("version")
            let maxBytes = min(max(params.optInt("max_bytes") ?? 65536, 1024), 1_048_576)
            let service = DevToolsService.shared
            let url = service.buildLogFileURL(kind: kind, version: version)
            let text = service.readLogFile(at: url, maxBytes: maxBytes)
            return .object(["text": .string(text), "log_path": .string(url.path)])
        }

        register("devtools_php_modules") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard let installation = service.installations.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到已安装的软件包 \(id.uuidString)")
            }
            let modules = await service.phpModules(for: installation)
            return .object([
                "modules": .array(modules.map { module in
                    .object([
                        "name": .string(module.name),
                        "is_built_in": .bool(module.isBuiltIn),
                        "is_enabled": .bool(module.isEnabled)
                    ])
                })
            ])
        }

        register("devtools_refresh_shims") { _ in
            DevToolsService.shared.refreshShims()
            return .object(["refreshed": .bool(true)])
        }

        register("devtools_apply_zsh_block") { _ in
            DevToolsService.shared.applyZshBlock()
            return .object(["applied": .bool(true)])
        }

        // MARK: 端口

        register("devtools_port_occupants") { params in
            let port = try params.reqInt("port")
            guard (1...65535).contains(port) else {
                throw ControlError.invalidParams("port 需要在 1 到 65535 之间")
            }
            let occupants = await DevToolsService.shared.occupyingOccupants(port: port)
            return .object([
                "port": .number(Double(port)),
                "occupants": .array(occupants.map { occupant in
                    .object([
                        "pid": .number(Double(occupant.pid)),
                        "name": .string(occupant.name),
                        "user": .string(occupant.user),
                        "port": .number(Double(occupant.port))
                    ])
                })
            ])
        }

        register("devtools_terminate_port_occupants") { params in
            let port = try params.reqInt("port")
            guard params.boolValue("confirm", default: false) else {
                throw ControlError.invalidParams("会强制结束占用端口的进程，请传 confirm=true 确认")
            }
            let service = DevToolsService.shared
            let occupants = await service.occupyingOccupants(port: port)
            guard !occupants.isEmpty else {
                return .object(["port": .number(Double(port)), "terminated": .bool(false), "message": .string("端口没有被占用")])
            }
            let conflict = DevPortConflict(port: port, occupants: occupants)
            service.resolvePortConflict(conflict)
            return .object([
                "port": .number(Double(port)),
                "requested": .array(occupants.map { .number(Double($0.pid)) })
            ])
        }

        // MARK: 诊断

        register("devtools_run_diagnostics") { _ in
            let report = await DevToolsService.shared.runDevDiagnostics()
            return controlDevDiagnosticReportJSON(report)
        }

        register("devtools_apply_repairs") { params in
            guard let kinds = params.optStringArray("kinds"), !kinds.isEmpty else {
                throw ControlError.invalidParams("需要 kinds（要执行的修复项 stable id 数组，例如 [\"repair-directories\"]）")
            }
            let wanted = Set(kinds)
            let service = DevToolsService.shared
            let report = await service.runDevDiagnostics()
            let actions = report.repairs.filter { wanted.contains($0.kind.stableID) }
            guard !actions.isEmpty else {
                throw ControlError.invalidParams("当前诊断报告里没有匹配这些 kinds 的修复项：\(report.repairs.map { $0.kind.stableID }.joined(separator: "、"))")
            }
            let results = await service.applyDiagnosticRepairs(actions)
            return .object([
                "results": .array(results.map { result in
                    .object([
                        "id": .string(result.id),
                        "title": .string(result.title),
                        "succeeded": .bool(result.succeeded),
                        "message": .string(result.message)
                    ])
                })
            ])
        }
    }
}

// MARK: - 转换

func controlDevToolKind(_ params: JSONValue) throws -> DevToolKind {
    let raw = try params.reqString("kind")
    guard let kind = DevToolKind(rawValue: raw) else {
        throw ControlError.invalidParams("未知的工具 kind：\(raw)（可用：\(DevToolKind.allCases.map(\.rawValue).joined(separator: "、"))）")
    }
    return kind
}

func controlDevInstallMethod(_ params: JSONValue) throws -> DevInstallMethod {
    let raw = params.optString("method") ?? DevInstallMethod.prebuilt.rawValue
    guard let method = DevInstallMethod(rawValue: raw) else {
        throw ControlError.invalidParams("method 只能是 prebuilt / sourceBuild / pythonVenv")
    }
    return method
}

/// PHP 源码编译的扩展选择；不传时用默认选择，传空数组表示不启用额外扩展。
func controlDevPHPExtensions(_ params: JSONValue) throws -> [DevPHPExtension]? {
    guard let raw = params["extensions"], let array = raw.arrayValue else { return nil }
    var result: [DevPHPExtension] = []
    for item in array {
        guard let name = item.stringValue else {
            throw ControlError.invalidParams("extensions 必须是扩展名字符串数组")
        }
        guard let ext = DevPHPExtension(rawValue: name) else {
            throw ControlError.invalidParams("未知的 PHP 扩展：\(name)（可用：\(DevPHPExtension.allCases.map(\.rawValue).joined(separator: "、"))）")
        }
        if !result.contains(ext) { result.append(ext) }
    }
    return result
}

@MainActor
func controlDevServiceStateJSON(_ id: UUID) -> JSONValue {
    let service = DevToolsService.shared
    let state = service.state(for: id)
    return .object([
        "id": .string(id.uuidString),
        "status": .string(state.status.rawValue),
        "pid": state.pid.map { .number(Double($0)) } ?? .null,
        "started_at": ControlJSON.date(state.startedAt),
        "last_error": state.lastError.map { .string($0) } ?? .null,
        "port_conflict": state.portConflict.map { controlDevPortConflictJSON($0) } ?? .null
    ])
}

func controlDevPortConflictJSON(_ conflict: DevPortConflict) -> JSONValue {
    .object([
        "port": .number(Double(conflict.port)),
        "occupants": .array(conflict.occupants.map { occupant in
            .object([
                "pid": .number(Double(occupant.pid)),
                "name": .string(occupant.name),
                "user": .string(occupant.user)
            ])
        })
    ])
}

func controlDevDiagnosticReportJSON(_ report: DevDiagnosticReport) -> JSONValue {
    .object([
        "generated_at": ControlJSON.date(report.generatedAt),
        "checked_count": .number(Double(report.checkedCount)),
        "critical_count": .number(Double(report.criticalCount)),
        "repairable_issue_count": .number(Double(report.repairableIssueCount)),
        "summary": .string(report.summary),
        "issues": .array(report.issues.map { issue in
            .object([
                "id": .string(issue.id),
                "category": .string(issue.category.rawValue),
                "severity": .number(Double(issue.severity.rawValue)),
                "title": .string(issue.title),
                "detail": .string(issue.detail),
                "suggestion": issue.suggestion.map { .string($0) } ?? .null,
                "repair_ids": .array(issue.repairIDs.map { .string($0) })
            ])
        }),
        "repairs": .array(report.repairs.map { action in
            .object([
                "id": .string(action.id),
                "title": .string(action.title),
                "detail": .string(action.detail),
                "kind": .string(action.kind.stableID)
            ])
        })
    ])
}
