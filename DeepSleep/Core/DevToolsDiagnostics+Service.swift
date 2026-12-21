//
//  DevToolsDiagnostics+Service.swift
//  Deep Sleep
//
//  开发者工具诊断的采集与修复执行。纯规则在 `DevToolsDiagnostics.swift`；
//  这里只负责「去机器上读事实」和「按确认过的修复动作动手」。
//
//  采集阶段只读：不改权限、不写配置、不启停服务。唯一会做的事是读文件、查端口、
//  探测 TCP 与查询证书能否导出。所有写操作只在用户确认修复清单之后发生。
//

import Foundation
import Network

private struct DevDiagnosticRepairFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
extension DevToolsService {

    // MARK: - 诊断

    /// 跑一轮针对性诊断：读当前目录、软件包、服务、站点与 hosts 状态，产出问题与修复清单。
    public func runDevDiagnostics(now: Date = Date()) async -> DevDiagnosticReport {
        let snapshot = await buildDiagnosticSnapshot()
        return DevToolsDiagnosticPlanner.plan(snapshot: snapshot, now: now)
    }

    /// 按用户确认过的清单逐条执行修复，返回每条的真实结果。
    public func applyDiagnosticRepairs(_ actions: [DevRepairAction]) async -> [DevRepairResult] {
        var results: [DevRepairResult] = []
        for action in actions {
            do {
                let message = try await performRepair(action.kind)
                log("开发者工具：诊断修复「\(action.title)」已完成：\(message)")
                results.append(DevRepairResult(id: action.id, title: action.title,
                                               succeeded: true, message: message))
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                log("开发者工具：诊断修复「\(action.title)」失败：\(message)", isError: true)
                results.append(DevRepairResult(id: action.id, title: action.title,
                                               succeeded: false, message: message))
            }
        }
        return results
    }

    // MARK: - 采集

    private func buildDiagnosticSnapshot() async -> DevToolsDiagnosticSnapshot {
        var snapshot = DevToolsDiagnosticSnapshot()
        let fm = FileManager.default
        snapshot.helperInstalled = HelperInstaller.isInstalled
        snapshot.webServicesOrSitesPresent = !sites.isEmpty
            || installations.contains(where: { isWebServer($0.kind) })
        var checks = 0

        // 1. 目录：核心目录必须存在且可写。没有任何软件包/站点时缺失目录不算问题
        //    （应用会在首次使用时创建），避免新装用户被一串「目录不存在」吓到。
        let rootDirs = [paths.root, paths.packagesDirectory, paths.downloadsDirectory,
                        paths.buildDirectory, paths.dataDirectory, paths.configDirectory,
                        paths.logsDirectory, paths.runtimeDirectory, paths.sitesDirectory,
                        paths.binDirectory]
        let hasContent = !installations.isEmpty || !sites.isEmpty
        var directoryProblems: [DevDiagnosticDirectoryProblem] = []
        var directorySeen = Set<String>()
        func noteDirectory(_ url: URL, required: Bool) {
            let path = url.path
            guard directorySeen.insert(path).inserted else { return }
            checks += 1
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: path, isDirectory: &isDir) {
                if required {
                    directoryProblems.append(DevDiagnosticDirectoryProblem(path: path, missing: true))
                }
                return
            }
            if !isDir.boolValue
                || !fm.isWritableFile(atPath: path)
                || !fm.isReadableFile(atPath: path)
                || !fm.isExecutableFile(atPath: path) {
                directoryProblems.append(DevDiagnosticDirectoryProblem(path: path, missing: false))
            }
        }
        for dir in rootDirs { noteDirectory(dir, required: hasContent) }

        // 2. 软件包：可执行文件、执行权限、PostgreSQL 数据目录权限、服务目录
        for installation in installations {
            let installDir = paths.installationDirectory(for: installation)
            let candidates = DevToolSpec.serverBinaryCandidates(for: installation.kind)
            if !candidates.isEmpty {
                checks += 1
                let urls = candidates.map { installDir.appendingPathComponent($0) }
                if let existing = urls.first(where: { fm.fileExists(atPath: $0.path) }) {
                    if !fm.isExecutableFile(atPath: existing.path) {
                        snapshot.nonExecutableBinaries.append(
                            DevDiagnosticNamedPath(name: installation.displayName,
                                                   path: existing.path,
                                                   detail: L10n.t("缺少执行权限")))
                    }
                } else {
                    snapshot.missingBinaries.append(
                        DevDiagnosticNamedPath(name: installation.displayName,
                                               path: urls.first?.path ?? installDir.path,
                                               detail: L10n.t("找不到可执行文件")))
                }
            }

            if installation.kind == .postgres {
                let dataDir = paths.dataDirectory(kind: installation.kind, version: installation.version)
                if fm.fileExists(atPath: dataDir.path) {
                    checks += 1
                    let mode = ((try? fm.attributesOfItem(atPath: dataDir.path)[.posixPermissions]) as? NSNumber)?.intValue ?? 0
                    if mode & 0o077 != 0 {
                        snapshot.postgresPermissions.append(
                            DevDiagnosticNamedPath(name: installation.displayName,
                                                   path: dataDir.path,
                                                   detail: L10n.f("当前权限 {0}", String(mode & 0o777, radix: 8))))
                    }
                }
            }

            if installation.kind.hasService {
                let state = state(for: installation.id)
                let needsDirs = state.status == .running || state.status == .starting
                    || state.lastError != nil || state.portConflict != nil
                if needsDirs {
                    let dirs = [paths.dataDirectory(kind: installation.kind, version: installation.version),
                                paths.configDirectory(kind: installation.kind, version: installation.version),
                                paths.logsDirectory(kind: installation.kind, version: installation.version),
                                paths.runtimeDirectory(kind: installation.kind, version: installation.version)]
                    for dir in dirs { noteDirectory(dir, required: true) }
                }
            }
        }
        snapshot.directories = directoryProblems

        // 3. PATH：命令软链接与 zsh 托管区块
        let binDir = paths.binDirectory
        var shimProblems: [String] = []
        var shimSeen = Set<String>()
        func noteShim(_ text: String) {
            if shimSeen.insert(text).inserted { shimProblems.append(text) }
        }
        checks += 1
        for kind in DevToolKind.allCases {
            guard let latest = installedInstallations(of: kind).first else { continue }
            let installDir = paths.installationDirectory(for: latest)
            for relative in DevToolSpec.exposedBinaries(for: kind) {
                let source = installDir.appendingPathComponent(relative)
                guard fm.fileExists(atPath: source.path) else { continue }
                let link = binDir.appendingPathComponent(source.lastPathComponent)
                if let destination = try? fm.destinationOfSymbolicLink(atPath: link.path) {
                    let target = URL(fileURLWithPath: destination, relativeTo: link.deletingLastPathComponent())
                        .standardizedFileURL
                    if target.path != source.standardizedFileURL.path
                        || !fm.fileExists(atPath: target.path) {
                        noteShim(L10n.f("指向旧版本的软链接：{0}（应为 {1}）", link.path, source.path))
                    }
                } else if !fm.fileExists(atPath: link.path) {
                    noteShim(L10n.f("缺少命令软链接：{0} → {1}", link.path, source.path))
                }
            }
        }
        if let entries = try? fm.contentsOfDirectory(at: binDir,
                                                      includingPropertiesForKeys: [.isSymbolicLinkKey]) {
            for entry in entries {
                let isLink = (try? entry.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) ?? false
                if isLink && !fm.fileExists(atPath: entry.path) {
                    noteShim(L10n.f("失效的软链接：{0}", entry.path))
                }
            }
        }
        snapshot.shimProblems = shimProblems

        if settings.zshBlockEnabled {
            checks += 1
            let zshrc = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".zshrc")
            let existing = (try? String(contentsOf: zshrc, encoding: .utf8)) ?? ""
            let updated = DevToolsZshBlock.apply(to: existing, binDirectory: binDir.path)
            if updated != existing {
                snapshot.zshBlockProblem = DevDiagnosticNamedPath(
                    name: zshrc.path,
                    path: zshrc.path,
                    detail: L10n.t("托管区块缺失或与当前 bin 目录不一致"))
            }
        }

        // 4. 站点证书与 hosts
        var siteCertProblems: [DevDiagnosticSiteCertificateProblem] = []
        for site in sites where site.protocolMode.servesHTTPS {
            checks += 1
            let serverName = installation(site.serverInstallationID)?.displayName ?? L10n.t("Web 服务器")
            if let certID = site.certificateID {
                do {
                    let pem = try CertificateService.shared.exportCertificatePEM(id: certID, includePrivateKey: true)
                    let parts = DevToolsPEM.split(pem)
                    if parts.certificate == nil || parts.privateKey == nil {
                        siteCertProblems.append(DevDiagnosticSiteCertificateProblem(
                            siteID: site.id, domain: site.domain, serverName: serverName,
                            reason: L10n.t("证书文件不完整（缺少证书或私钥）")))
                    }
                } catch {
                    siteCertProblems.append(DevDiagnosticSiteCertificateProblem(
                        siteID: site.id, domain: site.domain, serverName: serverName,
                        reason: (error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
                }
            } else if site.certificateMode == .automatic {
                siteCertProblems.append(DevDiagnosticSiteCertificateProblem(
                    siteID: site.id, domain: site.domain, serverName: serverName,
                    reason: L10n.t("还没有签发证书")))
            } else {
                siteCertProblems.append(DevDiagnosticSiteCertificateProblem(
                    siteID: site.id, domain: site.domain, serverName: serverName,
                    reason: L10n.t("没有选择证书")))
            }
        }
        snapshot.siteCertificateProblems = siteCertProblems

        let domains = uniqueLowercased(sites.map(\.domain))
        if !domains.isEmpty {
            checks += 1
            if let hosts = try? await HostsService.shared.read() {
                let blockDomains = Set(DevToolsHostsBlock.domains(in: hosts.content).map { $0.lowercased() })
                let missing = domains.filter { !blockDomains.contains($0) }
                let expected = DevToolsHostsBlock.apply(to: hosts.content, domains: domains)
                if !missing.isEmpty || expected != hosts.content {
                    snapshot.hostsMismatchDomains = missing.isEmpty ? domains : missing
                }
            }
        }

        // 5. 服务：配置是否可生成、是否崩溃、端口是否被占用、运行中是否真的在监听
        let serviceInstallations = installations.filter { $0.kind.hasService }
        for installation in serviceInstallations {
            let state = state(for: installation.id)
            let schema = DevToolSpec.schema(for: installation.kind)
            let values = DevConfigValidation.resolvedValues(installation: installation, schema: schema)

            // 配置校验：不写文件、不创建证书，只按当前数据算一遍启动计划。
            checks += 1
            do {
                try DevConfigValidation.validate(values: values, schema: schema)
                let forwarding = try await planForwarding(for: installation, values: values)
                let context = try diagnosticSpecContext(for: installation, forwarding: forwarding)
                _ = try DevToolsLaunchPlans.plan(for: installation, paths: paths, context: context)
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                snapshot.serviceConfigErrors.append(
                    DevDiagnosticServiceConfigError(serviceID: installation.id,
                                                    serviceName: installation.displayName,
                                                    message: message))
            }

            // 端口占用：只在服务当前没跑起来、或者它记着上一次失败时检查，
            // 避免把用户手动停掉的服务旁边恰好在监听的其它程序也报成冲突。
            var ports: [Int] = []
            if let forwarding = try? await planForwarding(for: installation, values: values) {
                if isWebServer(installation.kind) {
                    ports = Array(Set(forwarding.portMap.values)).sorted()
                } else {
                    ports = schema.fields.compactMap { field -> Int? in
                        guard case .port = field.type else { return nil }
                        return values[field.key]?.intValue
                    }
                }
            } else {
                ports = schema.fields.compactMap { field -> Int? in
                    guard case .port = field.type else { return nil }
                    return values[field.key]?.intValue
                }
            }
            if state.status != .running, state.status != .starting,
               state.lastError != nil || state.portConflict != nil {
                for port in ports {
                    checks += 1
                    let occupants = await occupyingOccupants(port: port)
                    var descriptions = occupants.map(\.summary)
                    if descriptions.isEmpty, let conflict = state.portConflict, conflict.port == port {
                        descriptions = conflict.occupants.map(\.summary)
                    }
                    if !descriptions.isEmpty {
                        snapshot.portConflicts.append(
                            DevDiagnosticPortConflict(serviceID: installation.id,
                                                      serviceName: installation.displayName,
                                                      port: port,
                                                      occupants: descriptions))
                    }
                }
            }

            // 启动后立即退出 / 上一次启动失败
            let exitRecord = supervisor.lastExit[installation.id]
            let failed = state.status != .running && state.lastError != nil
            let unexpectedExit = exitRecord?.unexpected == true && state.status != .running
            let isPurePortConflict = state.portConflict != nil
                && !(state.lastError ?? "").contains("立即退出")
                && !(state.lastError ?? "").contains("意外退出")
            if (failed || unexpectedExit) && !isPurePortConflict {
                let errorText: String
                if let lastError = state.lastError, !lastError.isEmpty {
                    errorText = lastError
                } else if let exitRecord {
                    errorText = L10n.f("进程意外退出（退出码 {0}）", Int(exitRecord.code))
                } else {
                    errorText = L10n.t("启动失败")
                }
                let logURL = logFileURL(for: installation.id)
                let logTail = logURL.map { readLogFile(at: $0, maxBytes: 4096) } ?? ""
                snapshot.serviceCrashes.append(
                    DevDiagnosticServiceCrash(serviceID: installation.id,
                                              serviceName: installation.displayName,
                                              errorText: errorText,
                                              logTail: logTail))
            }

            // 显示运行中：真的在监听吗？
            if state.status == .running, !ports.isEmpty {
                checks += 1
                var deadPorts: [Int] = []
                for port in ports {
                    let listening = await Self.isListening(host: "127.0.0.1", port: port, timeout: 0.6)
                    if !listening { deadPorts.append(port) }
                }
                if !deadPorts.isEmpty {
                    snapshot.runningButUnreachable.append(
                        DevDiagnosticUnreachableService(
                            serviceID: installation.id,
                            serviceName: installation.displayName,
                            message: L10n.f("端口 {0} 没有在监听（进程 PID {1}）",
                                            deadPorts.map(String.init).joined(separator: "、"),
                                            state.pid.map(String.init) ?? "未知")))
                }
            }
        }

        snapshot.services = installations
            .filter { $0.kind.hasService }
            .map { item in
                DevDiagnosticServiceRef(id: item.id, name: item.displayName,
                                        isRunning: state(for: item.id).status == .running)
            }
        snapshot.checkedCount = checks
        return snapshot
    }

    /// 诊断用启动上下文：和 `makeSpecContext` 等价，但不往磁盘写证书文件、不创建目录。
    private func diagnosticSpecContext(for installation: DevInstallation,
                                       forwarding: ForwardingPlan) throws -> DevSpecContext {
        var context = DevSpecContext(sites: [], siteCertificates: [:], phpFPMEndpoint: nil,
                                     phpEndpointBySite: [:], sitesRoot: paths.sitesDirectory,
                                     portMap: forwarding.portMap,
                                     directListen: forwarding.directListen,
                                     postgresPasswordRequired: installation.kind == .postgres
                                        && databaseAccounts.hasRootPassword(for: installation.id))
        guard isWebServer(installation.kind) else { return context }
        let mySites = sites.filter { $0.serverInstallationID == installation.id }
        context.sites = mySites
        for site in mySites where site.siteType == .php {
            guard let phpID = site.phpInstallationID, let php = self.installation(phpID) else {
                throw DevToolsError.configError(L10n.f("站点 {0} 是 PHP 网站，但没有选择 PHP 版本", site.domain))
            }
            let values = resolvedConfig(for: php)
            let reader = DevConfigReader(values)
            let bind = reader.string("bind", "127.0.0.1")
            let port = reader.int("port", 9000)
            context.phpEndpointBySite[site.id] = "\(bind == "0.0.0.0" ? "127.0.0.1" : bind):\(port)"
        }
        if context.phpFPMEndpoint == nil { context.phpFPMEndpoint = context.phpEndpointBySite.values.first }
        let certDir = paths.configDirectory(kind: installation.kind, version: installation.version)
            .appendingPathComponent("certs", isDirectory: true)
        for site in mySites where site.protocolMode.servesHTTPS {
            let certURL = certDir.appendingPathComponent("\(site.id.uuidString).crt")
            let keyURL = certDir.appendingPathComponent("\(site.id.uuidString).key")
            context.siteCertificates[site.id] = DevSiteCertificateFiles(certificatePath: certURL.path,
                                                                      privateKeyPath: keyURL.path)
        }
        return context
    }

    // MARK: - 修复执行

    private func performRepair(_ kind: DevRepairKind) async throws -> String {
        switch kind {
        case .createDirectories(let paths):
            let fm = FileManager.default
            for path in paths {
                try fm.createDirectory(at: URL(fileURLWithPath: path, isDirectory: true),
                                       withIntermediateDirectories: true)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
            }
            return L10n.f("已创建或修复 {0} 个目录", paths.count)

        case .fixPostgresPermissions(let paths):
            for path in paths {
                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            }
            return L10n.f("已把 {0} 个 PostgreSQL 数据目录权限改为 0700", paths.count)

        case .fixBinaryPermissions(let paths):
            let fm = FileManager.default
            for path in paths {
                let current = ((try? fm.attributesOfItem(atPath: path)[.posixPermissions]) as? NSNumber)?.intValue ?? 0o644
                let updated = current | 0o111
                try fm.setAttributes([.posixPermissions: updated], ofItemAtPath: path)
            }
            return L10n.f("已为 {0} 个程序补上执行权限", paths.count)

        case .refreshShims:
            refreshShims()
            return L10n.t("已重建命令行软链接")

        case .repairZshBlock(let path):
            let url = URL(fileURLWithPath: path)
            let fm = FileManager.default
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let updated = DevToolsZshBlock.apply(to: existing, binDirectory: paths.binDirectory.path)
            if updated != existing {
                try updated.write(to: url, atomically: true, encoding: .utf8)
            }
            return L10n.t("已更新 ~/.zshrc 中的 Deep Sleep 托管区块")

        case .refreshSiteCertificates:
            return try await performRefreshSiteCertificates()

        case .regenerateServiceConfigs(let ids):
            return try await performRegenerateConfigs(ids)

        case .terminatePortOccupants(let ports):
            return try await performTerminatePortOccupants(ports)

        case .startServices(let ids):
            return try await performStartServices(ids, forceRestart: false)

        case .restartServices(let ids):
            return try await performStartServices(ids, forceRestart: true)

        case .syncHosts:
            try await syncHostsEntries()
            return L10n.t("已同步站点域名到 /etc/hosts")
        }
    }

    private func performRefreshSiteCertificates() async throws -> String {
        let fm = FileManager.default
        var fixed = 0
        var failures: [String] = []
        var serverIDsToReload = Set<UUID>()
        let certService = CertificateService.shared
        certService.loadIfNeeded()

        for index in sites.indices where sites[index].protocolMode.servesHTTPS {
            var site = sites[index]
            let serverName = installation(site.serverInstallationID)?.displayName ?? L10n.t("Web 服务器")
            var certificateID = site.certificateID
            do {
                if site.certificateMode == .automatic {
                    if certificateID == nil
                        || !selectableCertificates().contains(where: { $0.id == certificateID }) {
                        let issued = try await ensureTLSCertificate(domain: site.domain,
                                                                    caID: site.certificateCAID)
                        site.certificateID = issued.certificateID
                        sites[index] = site
                        certificateID = issued.certificateID
                        persist()
                    }
                } else {
                    guard let id = certificateID,
                          selectableCertificates().contains(where: { $0.id == id }) else {
                        failures.append(L10n.f("站点 {0}：手动选择的证书不存在，请在「网站」里重新选择", site.domain))
                        continue
                    }
                }
                guard let certID = certificateID else {
                    failures.append(L10n.f("站点 {0}：没有可用的证书编号", site.domain))
                    continue
                }
                let pem = try certService.exportCertificatePEM(id: certID, includePrivateKey: true)
                let parts = DevToolsPEM.split(pem)
                guard let certPEM = parts.certificate, let keyPEM = parts.privateKey else {
                    failures.append(L10n.f("站点 {0}：证书文件不完整", site.domain))
                    continue
                }
                guard let server = installation(site.serverInstallationID) else {
                    failures.append(L10n.f("站点 {0}：找不到 Web 服务器 {1}", site.domain, serverName))
                    continue
                }
                let certDir = paths.configDirectory(kind: server.kind, version: server.version)
                    .appendingPathComponent("certs", isDirectory: true)
                try fm.createDirectory(at: certDir, withIntermediateDirectories: true)
                let certURL = certDir.appendingPathComponent("\(site.id.uuidString).crt")
                let keyURL = certDir.appendingPathComponent("\(site.id.uuidString).key")
                try Data(certPEM.utf8).write(to: certURL, options: .atomic)
                try Data(keyPEM.utf8).write(to: keyURL, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyURL.path)
                fixed += 1
                if state(for: server.id).status == .running {
                    serverIDsToReload.insert(server.id)
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                failures.append(L10n.f("站点 {0}：{1}", site.domain, message))
            }
        }

        for serverID in serverIDsToReload {
            await restart(serverID)
        }
        if !failures.isEmpty {
            throw DevDiagnosticRepairFailure(message: failures.joined(separator: "\n"))
        }
        return L10n.f("已重新导出 {0} 张站点证书", fixed)
    }

    private func performRegenerateConfigs(_ ids: [UUID]) async throws -> String {
        let fm = FileManager.default
        var written = 0
        var failures: [String] = []
        for id in ids {
            guard let installation = installation(id) else { continue }
            do {
                let schema = DevToolSpec.schema(for: installation.kind)
                let values = DevConfigValidation.resolvedValues(installation: installation, schema: schema)
                try DevConfigValidation.validate(values: values, schema: schema)
                let forwarding = try await planForwarding(for: installation, values: values)
                // 用真实上下文（含证书导出）生成配置；证书问题已经在修复清单前面的证书动作里处理过。
                if isWebServer(installation.kind) {
                    let context = try await makeSpecContext(for: installation, forwarding: forwarding)
                    let plan = try DevToolsLaunchPlans.plan(for: installation, paths: paths, context: context)
                    try writeConfigFiles(plan: plan, for: installation)
                } else {
                    let context = try await makeSpecContext(for: installation, forwarding: forwarding)
                    let plan = try DevToolsLaunchPlans.plan(for: installation, paths: paths, context: context)
                    try writeConfigFiles(plan: plan, for: installation)
                }
                written += 1
                if state(for: id).status == .running {
                    await restart(id)
                    if state(for: id).status != .running, let last = state(for: id).lastError {
                        failures.append(L10n.f("{0}：重启失败：{1}", installation.displayName, last))
                    }
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                failures.append(L10n.f("{0}：{1}", installation.displayName, message))
            }
        }
        if !failures.isEmpty {
            throw DevDiagnosticRepairFailure(message: failures.joined(separator: "\n"))
        }
        return L10n.f("已重新生成 {0} 个服务的配置文件", written)
    }

    /// 把启动计划里的配置文件写到磁盘（与 `start` 写配置的逻辑一致）。
    private func writeConfigFiles(plan: DevLaunchPlan, for installation: DevInstallation) throws {
        let fm = FileManager.default
        let configDir = paths.configDirectory(kind: installation.kind, version: installation.version)
        let sitesConfigDir = configDir.appendingPathComponent("sites", isDirectory: true)
        if fm.fileExists(atPath: sitesConfigDir.path) {
            let stale = (try? fm.contentsOfDirectory(at: sitesConfigDir, includingPropertiesForKeys: nil)) ?? []
            for item in stale { try fm.removeItem(at: item) }
        }
        for file in plan.configFiles {
            let content = installation.rawOverrides[file.relativePath] ?? file.content
            let target = configDir.appendingPathComponent(file.relativePath)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: target, options: .atomic)
            try? fm.setAttributes([.posixPermissions: file.mode], ofItemAtPath: target.path)
        }
    }

    private func performTerminatePortOccupants(_ ports: [Int]) async throws -> String {
        var failures: [String] = []
        var stopped = 0
        for port in ports {
            let occupants = await occupyingOccupants(port: port)
            guard !occupants.isEmpty else { continue }
            let conflict = DevPortConflict(port: port, occupants: occupants)
            let runner = DevPortTerminationRunner(driver: .live)
            let outcome = await runner.run(conflict) { _ in }
            if outcome.succeeded {
                stopped += conflict.pids.count
                resolvePortConflict(conflict)
            } else {
                let details = outcome.failed.keys.sorted().map { pid -> String in
                    let who = conflict.occupants.first { $0.pid == pid }?.summary ?? "PID \(pid)"
                    return "\(who)：\(outcome.failed[pid] ?? L10n.t("未知错误"))"
                }.joined(separator: "；")
                failures.append(L10n.f("端口 {0}：{1}", port, details.isEmpty ? L10n.t("部分进程未能退出") : details))
            }
        }
        if !failures.isEmpty {
            throw DevDiagnosticRepairFailure(message: failures.joined(separator: "\n"))
        }
        return L10n.f("已结束 {0} 个占用端口的进程", stopped)
    }

    private func performStartServices(_ ids: [UUID], forceRestart: Bool) async throws -> String {
        var failures: [String] = []
        var started = 0
        for id in ids {
            guard let installation = self.installation(id) else { continue }
            if forceRestart {
                await restart(id)
            } else if state(for: id).status != .running {
                await start(id)
            } else {
                started += 1
                continue
            }
            if state(for: id).status == .running {
                started += 1
            } else {
                failures.append(L10n.f("{0}：{1}", installation.displayName,
                                       state(for: id).lastError ?? L10n.t("启动后没有运行")))
            }
        }
        if !failures.isEmpty {
            throw DevDiagnosticRepairFailure(message: failures.joined(separator: "\n"))
        }
        return forceRestart
            ? L10n.f("已重启 {0} 个服务", started)
            : L10n.f("已启动 {0} 个服务", started)
    }

    // MARK: - 小工具

    private func uniqueLowercased(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// 向本机端口发一次 TCP 连接，判断服务是否真的在监听。
    private static func isListening(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let queue = DispatchQueue(label: "com.skyc8266.deepsleep.devtools.diag.probe")
        return await withCheckedContinuation { continuation in
            let once = ProbeGate()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.claim() {
                        connection.cancel()
                        continuation.resume(returning: true)
                    }
                case .failed, .cancelled, .waiting:
                    if once.claim() {
                        connection.cancel()
                        continuation.resume(returning: false)
                    }
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if once.claim() {
                    connection.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }
}

/// 保证续体只 resume 一次（连接状态回调与超时计时器可能同时到）。
private final class ProbeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
