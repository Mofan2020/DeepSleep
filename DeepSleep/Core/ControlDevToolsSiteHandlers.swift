//
//  ControlDevToolsSiteHandlers.swift
//  Deep Sleep
//
//  控制接口：开发者工具（网站、站点文件、数据库 / Adminer、部署、Cloudflare 隧道）。
//

import Foundation

extension ControlRouter {

    func registerDevToolsSiteHandlers() {

        // MARK: 网站

        register("devtools_sites") { _ in
            let service = DevToolsService.shared
            return .object([
                "sites": .array(service.sites.map { ControlJSON.encode($0) }),
                "hosts_warning": service.hostsWarning.map { .string($0) } ?? .null
            ])
        }

        register("devtools_site_add") { params in
            let draft = try controlBuildSite(params: params, existing: nil)
            do {
                let saved = try await DevToolsService.shared.addSite(draft)
                return ControlJSON.encode(saved)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_update") { params in
            let id = try controlUUID(params, key: "id")
            let service = DevToolsService.shared
            guard let existing = service.sites.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到站点 \(id.uuidString)")
            }
            let draft = try controlBuildSite(params: params, existing: existing)
            do {
                try await service.updateSite(draft)
                return ControlJSON.encode(draft)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_delete") { params in
            let id = try controlUUID(params, key: "id")
            await DevToolsService.shared.deleteSite(id)
            return .object(["deleted": .string(id.uuidString)])
        }

        register("devtools_site_ensure_tls") { params in
            let domain = try params.reqString("domain")
            let caID = params.optString("ca_id").flatMap { UUID(uuidString: $0) }
            do {
                let result = try await DevToolsService.shared.ensureTLSCertificate(domain: domain, caID: caID)
                return .object([
                    "certificate_id": .string(result.certificateID.uuidString),
                    "ca_id": .string(result.caID.uuidString)
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_sites_sync_hosts") { _ in
            do {
                try await DevToolsService.shared.syncHostsEntries()
                return .object(["synced": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 站点文件

        register("devtools_site_file_list") { params in
            let browser = try controlSiteBrowser(params)
            let path = params.optString("path") ?? ""
            do {
                let entries = try browser.list(path)
                return .object([
                    "path": .string(path),
                    "entries": .array(entries.map { entry in
                        .object([
                            "relative_path": .string(entry.relativePath),
                            "name": .string(entry.name),
                            "is_directory": .bool(entry.isDirectory),
                            "size_bytes": entry.sizeBytes.map { .number(Double($0)) } ?? .null,
                            "modified_at": ControlJSON.date(entry.modifiedAt)
                        ])
                    })
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_file_read") { params in
            let browser = try controlSiteBrowser(params)
            let path = try params.reqString("path")
            do {
                let text = try browser.readText(path)
                return .object(["path": .string(path), "content": .string(text)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_file_write") { params in
            let browser = try controlSiteBrowser(params)
            let path = try params.reqString("path")
            let content = try params.reqString("content")
            do {
                try browser.writeText(path, content: content)
                return .object(["path": .string(path), "written": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_file_create_directory") { params in
            let browser = try controlSiteBrowser(params)
            let path = try params.reqString("path")
            do {
                let created = try browser.createDirectory(path)
                return .object(["path": .string(created)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_file_create") { params in
            let browser = try controlSiteBrowser(params)
            let path = try params.reqString("path")
            do {
                let created = try browser.createFile(path, content: params.optString("content") ?? "")
                return .object(["path": .string(created)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_file_rename") { params in
            let browser = try controlSiteBrowser(params)
            let from = try params.reqString("from")
            let to = try params.reqString("to")
            do {
                let renamed = try browser.rename(from, to: to)
                return .object(["path": .string(renamed)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_site_file_delete") { params in
            let browser = try controlSiteBrowser(params)
            let path = try params.reqString("path")
            do {
                try browser.delete(path)
                return .object(["deleted": .string(path)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: 数据库 / Adminer

        register("devtools_databases") { _ in
            let service = DevToolsService.shared
            return .object([
                "databases": .array(service.runningDatabases().map { database in
                    .object([
                        "id": .string(database.id.uuidString),
                        "kind": .string(database.kind.rawValue),
                        "display_name": .string(database.displayName),
                        "host": .string(database.host),
                        "port": .number(Double(database.port)),
                        "driver": .string(database.driver),
                        "username": .string(database.username),
                        "password_is_empty": .bool(database.passwordIsEmpty)
                    ])
                }),
                "adminer_state": .string(service.adminerState.status.rawValue),
                "adminer_version": service.adminerVersion.map { .string($0) } ?? .null,
                "adminer_installing": .bool(service.adminerInstalling),
                "adminer_error": service.adminerError.map { .string($0) } ?? .null,
                "adminer_port": .number(Double(service.settings.adminerPort))
            ])
        }

        register("devtools_database_reveal_password") { params in
            let id = try controlUUID(params, key: "id")
            do {
                let password = try await DevToolsService.shared.revealDatabasePassword(for: id)
                return .object(["password": .string(password)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_database_change_password") { params in
            let id = try controlUUID(params, key: "id")
            let newPassword = try params.reqString("new_password")
            do {
                try await DevToolsService.shared.changeDatabasePassword(for: id, newPassword: newPassword)
                return .object(["changed": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_database_users") { params in
            let id = try controlUUID(params, key: "id")
            do {
                let users = try await DevToolsService.shared.mysqlUsers(for: id)
                return .object([
                    "users": .array(users.map { user in
                        .object(["user": .string(user.user), "host": .string(user.host), "grants": .string(user.grants)])
                    })
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_database_create_user") { params in
            let id = try controlUUID(params, key: "id")
            let privileges = try controlMySQLPrivileges(params)
            do {
                let users = try await DevToolsService.shared.createMySQLUser(
                    for: id,
                    user: try params.reqString("user"),
                    host: params.optString("host") ?? "localhost",
                    password: try params.reqString("password"),
                    database: try params.reqString("database"),
                    privileges: privileges)
                return .object([
                    "users": .array(users.map { user in
                        .object(["user": .string(user.user), "host": .string(user.host), "grants": .string(user.grants)])
                    })
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_database_update_user_privileges") { params in
            let id = try controlUUID(params, key: "id")
            let privileges = try controlMySQLPrivileges(params)
            do {
                try await DevToolsService.shared.updateMySQLUserPrivileges(
                    for: id,
                    user: try params.reqString("user"),
                    host: params.optString("host") ?? "localhost",
                    database: try params.reqString("database"),
                    privileges: privileges)
                return .object(["updated": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_database_delete_user") { params in
            let id = try controlUUID(params, key: "id")
            do {
                try await DevToolsService.shared.deleteMySQLUser(
                    for: id,
                    user: try params.reqString("user"),
                    host: params.optString("host") ?? "localhost")
                return .object(["deleted": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("devtools_adminer_install") { _ in
            await DevToolsService.shared.installAdminer()
            return .object([
                "state": .string(DevToolsService.shared.adminerState.status.rawValue),
                "error": DevToolsService.shared.adminerError.map { .string($0) } ?? .null
            ])
        }

        register("devtools_adminer_start") { _ in
            await DevToolsService.shared.startAdminer()
            return .object(["state": .string(DevToolsService.shared.adminerState.status.rawValue)])
        }

        register("devtools_adminer_stop") { _ in
            await DevToolsService.shared.stopAdminer()
            return .object(["state": .string(DevToolsService.shared.adminerState.status.rawValue)])
        }

        // MARK: 部署（DevDeployService）

        register("deploy_status") { _ in
            let deploy = DevDeployService.shared
            return .object([
                "busy": .bool(deploy.busy),
                "status_message": deploy.statusMessage.map { .string($0) } ?? .null,
                "last_error": deploy.lastError.map { .string($0) } ?? .null,
                "deployed_count": .number(Double(deploy.deployedApps.count)),
                "hexo_count": .number(Double(deploy.hexoSites.count))
            ])
        }

        register("deploy_apps") { _ in
            .object([
                "apps": .array(DeployCatalog.apps.map { app in
                    .object([
                        "id": .string(app.id),
                        "name": .string(app.name),
                        "category": .string(app.category.rawValue),
                        "requirements": .array(app.requirements.map { .string($0.rawValue) }),
                        "needs_database": .bool(app.needsDatabase),
                        "requires_mysql": .bool(app.requiresMySQL)
                    ])
                })
            ])
        }

        register("deploy_records") { _ in
            let deploy = DevDeployService.shared
            return .object([
                "deployed_apps": .array(deploy.deployedApps.map { ControlJSON.encode($0) }),
                "hexo_sites": .array(deploy.hexoSites.map { ControlJSON.encode($0) })
            ])
        }

        register("deploy_app") { params in
            let appID = try params.reqString("app_id")
            guard let app = DeployCatalog.apps.first(where: { $0.id == appID }) else {
                throw ControlError.invalidParams("未知的部署应用：\(appID)（先用 deploy_apps 查看）")
            }
            let name = params.optString("name") ?? app.defaultName
            let domain = params.optString("domain") ?? ""
            do {
                let record = try await DevDeployService.shared.deploy(app: app, name: name, domain: domain)
                return ControlJSON.encode(record)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("deploy_record_update") { params in
            let id = try controlUUID(params, key: "id")
            let deploy = DevDeployService.shared
            guard let record = deploy.deployedApps.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到部署记录 \(id.uuidString)")
            }
            let protocolMode: DevSiteProtocol
            if let raw = params.optString("protocol_mode") {
                guard let mode = DevSiteProtocol(rawValue: raw) else {
                    throw ControlError.invalidParams("protocol_mode 只能是 http / https / both")
                }
                protocolMode = mode
            } else {
                protocolMode = .http
            }
            do {
                try await deploy.updateDeploymentRecord(
                    record,
                    name: params.optString("name") ?? record.name,
                    domain: params.optString("domain") ?? record.domain,
                    protocolMode: protocolMode)
                return .object(["updated": .bool(true)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("deploy_record_remove") { params in
            let id = try controlUUID(params, key: "id")
            let deploy = DevDeployService.shared
            guard let record = deploy.deployedApps.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到部署记录 \(id.uuidString)")
            }
            deploy.removeDeploymentRecord(record)
            return .object(["removed": .string(id.uuidString)])
        }

        register("hexo_add_project") { params in
            let path = (try params.reqString("path") as NSString).expandingTildeInPath
            do {
                try DevDeployService.shared.addHexoProject(atPath: path)
                if let record = DevDeployService.shared.hexoSites.first(where: { $0.path == path }) {
                    return ControlJSON.encode(record)
                }
                return .object(["path": .string(path)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("hexo_create_project") { params in
            let parent = (try params.reqString("parent_directory") as NSString).expandingTildeInPath
            do {
                let record = try await DevDeployService.shared.createHexoProject(
                    parentDirectory: URL(fileURLWithPath: parent),
                    name: try params.reqString("name"))
                return ControlJSON.encode(record)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("hexo_generate") { params in
            let record = try controlHexoRecord(params)
            do {
                _ = try await DevDeployService.shared.generateHexo(record)
                return .object([
                    "path": .string(record.path),
                    "last_action": DevDeployService.shared.hexoSites.first { $0.id == record.id }?.lastAction.map { .string($0) } ?? .null
                ])
            }
        }

        register("hexo_preview") { params in
            let record = try controlHexoRecord(params)
            do {
                let site = try await DevDeployService.shared.previewHexo(record, domain: params.optString("domain"))
                return ControlJSON.encode(site)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("hexo_git_deploy") { params in
            let record = try controlHexoRecord(params)
            do {
                let message = try await DevDeployService.shared.gitDeployHexo(record)
                return .object(["message": .string(message)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("hexo_remove") { params in
            let record = try controlHexoRecord(params)
            DevDeployService.shared.removeHexoProject(record)
            return .object(["removed": .string(record.path)])
        }

        register("hexo_refresh") { _ in
            DevDeployService.shared.refreshHexoSites()
            return .object(["hexo_sites": .array(DevDeployService.shared.hexoSites.map { ControlJSON.encode($0) })])
        }

        // MARK: Cloudflare Tunnel

        register("tunnel_status") { _ in
            controlTunnelStatusJSON()
        }

        register("tunnel_refresh") { _ in
            let tunnel = CloudflareTunnelService.shared
            tunnel.refresh()
            await tunnel.refreshTunnels()
            return controlTunnelStatusJSON()
        }

        register("tunnel_login") { _ in
            throw ControlError.needsUserPresence("Cloudflare 登录授权要打开浏览器完成授权，请在开发者工具 → 内网穿透页点「登录授权」。")
        }

        register("tunnel_set_zone") { params in
            CloudflareTunnelService.shared.updateZone(try params.reqString("zone"))
            return controlTunnelStatusJSON()
        }

        register("tunnel_add_route") { params in
            let ok = CloudflareTunnelService.shared.addRoute(
                localDomain: try params.reqString("local_domain"),
                subdomain: try params.reqString("subdomain"))
            guard ok else {
                throw ControlError.failed(CloudflareTunnelService.shared.lastError ?? "添加映射失败")
            }
            return controlTunnelStatusJSON()
        }

        register("tunnel_remove_route") { params in
            let tunnel = CloudflareTunnelService.shared
            let localDomain = try params.reqString("local_domain")
            let subdomain = try params.reqString("subdomain")
            guard let route = tunnel.state.routes.first(where: { $0.localDomain == localDomain && $0.subdomain == subdomain }) else {
                throw ControlError.failed("没有这条映射：\(localDomain) → \(subdomain)")
            }
            tunnel.removeRoute(route)
            return controlTunnelStatusJSON()
        }

        register("tunnel_apply_start") { _ in
            await CloudflareTunnelService.shared.applyAndStart()
            return controlTunnelStatusJSON()
        }

        register("tunnel_stop") { _ in
            await CloudflareTunnelService.shared.stopService()
            return controlTunnelStatusJSON()
        }

        register("tunnel_install_cloudflared") { _ in
            CloudflareTunnelService.shared.installCloudflared()
            return controlTunnelStatusJSON()
        }

        register("tunnel_refresh_tunnels") { _ in
            await CloudflareTunnelService.shared.refreshTunnels()
            return controlTunnelStatusJSON()
        }
    }
}

// MARK: - 辅助

private func controlBuildSite(params: JSONValue, existing: DevSite?) throws -> DevSite {
    let domain = params.optString("domain") ?? existing?.domain ?? ""
    guard DevToolPathSanitizer.isValidDomain(domain) else {
        throw ControlError.invalidParams("domain 不是合法域名：\(domain)")
    }
    let name = params.optString("name") ?? existing?.name ?? domain
    let documentRoot = params.optString("document_root") ?? existing?.documentRoot ?? ""
    let serverID: UUID
    if let raw = params.optString("server_installation_id") {
        guard let id = UUID(uuidString: raw) else {
            throw ControlError.invalidParams("server_installation_id 不是合法的 UUID")
        }
        serverID = id
    } else if let existing {
        serverID = existing.serverInstallationID
    } else {
        throw ControlError.invalidParams("需要 server_installation_id（nginx / caddy / apache 的安装 id）")
    }
    func optionalUUID(_ key: String, fallback: UUID?) throws -> UUID? {
        guard let raw = params.optString(key) else { return fallback }
        if raw.isEmpty { return nil }
        guard let id = UUID(uuidString: raw) else {
            throw ControlError.invalidParams("\(key) 不是合法的 UUID")
        }
        return id
    }
    let protocolMode: DevSiteProtocol = try params.optString("protocol_mode").map {
        guard let mode = DevSiteProtocol(rawValue: $0) else {
            throw ControlError.invalidParams("protocol_mode 只能是 http / https / both")
        }
        return mode
    } ?? existing?.protocolMode ?? .http
    let siteType: DevSiteType = try params.optString("site_type").map {
        guard let type = DevSiteType(rawValue: $0) else {
            throw ControlError.invalidParams("site_type 只能是 static / php / reverse-proxy / redirect")
        }
        return type
    } ?? existing?.siteType ?? .staticSite
    let certificateMode: DevSiteCertificateMode = try params.optString("certificate_mode").map {
        guard let mode = DevSiteCertificateMode(rawValue: $0) else {
            throw ControlError.invalidParams("certificate_mode 只能是 automatic / custom")
        }
        return mode
    } ?? existing?.certificateMode ?? .automatic
    return DevSite(
        id: existing?.id ?? UUID(),
        name: name,
        domain: domain,
        documentRoot: documentRoot,
        serverInstallationID: serverID,
        phpInstallationID: try optionalUUID("php_installation_id", fallback: existing?.phpInstallationID),
        protocolMode: protocolMode,
        siteType: siteType,
        httpPort: params.optInt("http_port") ?? existing?.httpPort,
        httpsPort: params.optInt("https_port") ?? existing?.httpsPort,
        certificateMode: certificateMode,
        certificateCAID: try optionalUUID("certificate_ca_id", fallback: existing?.certificateCAID),
        certificateID: try optionalUUID("certificate_id", fallback: existing?.certificateID),
        upstreamURL: params.optString("upstream_url") ?? existing?.upstreamURL,
        redirectTarget: params.optString("redirect_target") ?? existing?.redirectTarget,
        redirectStatus: params.optInt("redirect_status") ?? existing?.redirectStatus ?? 301,
        rewriteRuleFileID: params.optString("rewrite_rule_file_id") ?? existing?.rewriteRuleFileID,
        rewriteRules: existing?.rewriteRules ?? [],
        cors: existing?.cors ?? DevCORSConfig(),
        manualConfig: params["manual_config"]?.boolValue ?? existing?.manualConfig ?? false,
        rawConfig: params.optString("raw_config") ?? existing?.rawConfig,
        extraConfig: params.optString("extra_config") ?? existing?.extraConfig,
        createdAt: existing?.createdAt ?? Date())
}

@MainActor
private func controlSiteBrowser(_ params: JSONValue) throws -> DevSiteFileBrowser {
    let id = try controlUUID(params, key: "site_id")
    guard let site = DevToolsService.shared.sites.first(where: { $0.id == id }) else {
        throw ControlError.failed("找不到站点 \(id.uuidString)")
    }
    guard !site.documentRoot.isEmpty else {
        throw ControlError.unsupported("站点 \(site.domain) 没有设置文档根目录")
    }
    return DevSiteFileBrowser(rootURL: URL(fileURLWithPath: site.documentRoot))
}

private func controlMySQLPrivileges(_ params: JSONValue) throws -> Set<DevMySQLPrivilege> {
    guard let raw = params.optStringArray("privileges") else {
        return [.select, .insert, .update, .delete]
    }
    var result: Set<DevMySQLPrivilege> = []
    for text in raw {
        guard let privilege = DevMySQLPrivilege(rawValue: text) else {
            throw ControlError.invalidParams("未知的 MySQL 权限：\(text)（可用：\(DevMySQLPrivilege.allCases.map(\.rawValue).joined(separator: "、"))）")
        }
        result.insert(privilege)
    }
    return result
}

@MainActor
private func controlHexoRecord(_ params: JSONValue) throws -> HexoRecord {
    let deploy = DevDeployService.shared
    let raw = params.optString("id") ?? params.optString("path") ?? ""
    let expanded = (raw as NSString).expandingTildeInPath
    if let record = deploy.hexoSites.first(where: { $0.path == expanded || $0.path == raw || $0.id == raw }) {
        return record
    }
    throw ControlError.failed("找不到 Hexo 项目 \(raw)，可先用 deploy_records 查看")
}

@MainActor
private func controlTunnelStatusJSON() -> JSONValue {
    let tunnel = CloudflareTunnelService.shared
    return .object([
        "tunnel_name": .string(tunnel.state.tunnelName),
        "tunnel_id": tunnel.state.tunnelID.map { .string($0) } ?? .null,
        "zone": .string(tunnel.state.zone),
        "routes": .array(tunnel.state.routes.map { route in
            .object(["local_domain": .string(route.localDomain), "subdomain": .string(route.subdomain)])
        }),
        "authorized": .bool(tunnel.authorized),
        "tunnels": .array(tunnel.tunnels.map { .object(["id": .string($0.id), "name": .string($0.name)]) }),
        "busy": .bool(tunnel.busy),
        "status_message": tunnel.statusMessage.map { .string($0) } ?? .null,
        "last_error": tunnel.lastError.map { .string($0) } ?? .null,
        "is_installed": .bool(tunnel.isInstalled),
        "is_running": .bool(tunnel.isRunning)
    ])
}
