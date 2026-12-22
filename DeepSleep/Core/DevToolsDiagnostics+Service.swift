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
import Darwin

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
        let selfUID = getuid()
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

        // 静态站点与 PHP 站点的根目录：保存时本该创建，但用户可能手动删掉或移动。
        for site in sites where site.siteType == .staticSite || site.siteType == .php {
            let raw = (site.documentRoot as NSString).expandingTildeInPath
            guard !raw.isEmpty else { continue }
            let url = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
            if !fm.fileExists(atPath: url.path) {
                checks += 1
                if directorySeen.insert(url.path).inserted {
                    directoryProblems.append(DevDiagnosticDirectoryProblem(path: url.path, missing: true))
                }
            }
        }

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
                let dirs = [paths.dataDirectory(kind: installation.kind, version: installation.version),
                            paths.configDirectory(kind: installation.kind, version: installation.version),
                            paths.logsDirectory(kind: installation.kind, version: installation.version),
                            paths.runtimeDirectory(kind: installation.kind, version: installation.version)]
                for dir in dirs {
                    // 已存在的目录总是检查权限（root 启动过的服务可能把目录建成了 root 所有）；
                    // 不存在的目录只在服务最近启动过/失败过时才算问题，避免新装用户看到一串「目录不存在」。
                    if fm.fileExists(atPath: dir.path) {
                        noteDirectory(dir, required: false)
                    } else if needsDirs {
                        noteDirectory(dir, required: true)
                    }
                }

                // 目录里的文件：root 启动过的服务会留下 root 所有的 pid / 日志 / 配置文件。
                // nginx 启动时打不开 root 所有的 nginx.pid 就是 Permission denied 的直接原因。
                if state.status == .stopped || state.status == .stopping {
                    var scanned = 0
                    for dir in dirs {
                        guard let enumerator = fm.enumerator(
                            at: dir,
                            includingPropertiesForKeys: nil,
                            options: [.skipsHiddenFiles]) else { continue }
                        while let fileURL = enumerator.nextObject() as? URL {
                            scanned += 1
                            if scanned > 400 { break }
                            let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
                            guard (attrs?[.type] as? FileAttributeType) == .typeRegular else { continue }
                            let owner = uid_t((attrs?[.ownerAccountID] as? NSNumber)?.uint32Value ?? UInt32(selfUID))
                            let writable = fm.isWritableFile(atPath: fileURL.path)
                            if owner != selfUID || !writable {
                                let mode = ((attrs?[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
                                let detail: String
                                if owner != selfUID {
                                    detail = L10n.f("属主 {0}（UID {1}），当前用户不可写，权限 {2}",
                                                    Self.userName(for: UInt32(owner)), Int(owner),
                                                    String(mode, radix: 8))
                                } else {
                                    detail = L10n.f("当前用户不可写，权限 {0}", String(mode, radix: 8))
                                }
                                snapshot.blockedServiceFiles.append(
                                    DevDiagnosticServiceFile(serviceID: installation.id,
                                                             serviceName: installation.displayName,
                                                             path: fileURL.path,
                                                             detail: detail))
                            }
                        }
                    }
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
            var unresolved: [String] = []
            for domain in domains where !domain.contains("*") {
                checks += 1
                if !Self.resolvesToLoopback(domain) {
                    unresolved.append(domain)
                }
            }
            snapshot.unresolvedDomains = unresolved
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
                let plan = try DevToolsLaunchPlans.plan(for: installation, paths: paths, context: context)
                // 与磁盘上的配置文件对比：被手动改过、或者升级后已过期。
                let configDir = paths.configDirectory(kind: installation.kind, version: installation.version)
                for file in plan.configFiles {
                    let expected = installation.rawOverrides[file.relativePath] ?? file.content
                    let target = configDir.appendingPathComponent(file.relativePath)
                    let existing = try? String(contentsOf: target, encoding: .utf8)
                    if let existing, existing != expected {
                        snapshot.configDrift.append(
                            DevDiagnosticConfigDrift(serviceID: installation.id,
                                                     serviceName: installation.displayName,
                                                     path: target.path,
                                                     detail: L10n.t("磁盘内容与当前设置不一致")))
                    } else if existing == nil && (state.status == .running || state.lastError != nil) {
                        snapshot.configDrift.append(
                            DevDiagnosticConfigDrift(serviceID: installation.id,
                                                     serviceName: installation.displayName,
                                                     path: target.path,
                                                     detail: L10n.t("配置文件缺失")))
                    }
                }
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
            // 端口占用：服务没在运行时检查它的配置端口。即使没有「上一次失败」记录，
            // 端口被别的进程占着也是真实问题（启动时会立刻失败）；界面会列出占用者 PID 与用户。
            if state.status != .running, state.status != .starting {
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

        // 6. 残留进程：不在当前服务状态管理范围内、但可执行文件落在 DevTools 软件包目录里的进程。
        //    典型来源：root 启动过的 nginx master（助手重启后丢了对它的跟踪），它会一直占着 80/443
        //    并且让 lsof 只露出 worker，杀 worker 也杀不干净。
        let processNodes = Self.processNodes()
        var managedPIDs = Set<Int32>()
        for installation in serviceInstallations {
            let st = state(for: installation.id)
            if let pid = st.pid ?? (st.status == .starting ? supervisor.pid(for: installation.id) : nil),
               st.status == .running || st.status == .starting {
                managedPIDs.formUnion(DevProcessTree.descendants(of: [pid], in: processNodes))
            }
            if desiredRunningServiceIDs.contains(installation.id) && st.status == .starting {
                let prefix = paths.installationDirectory(for: installation).path + "/"
                managedPIDs.formUnion(processNodes.filter { $0.executablePath.hasPrefix(prefix) }.map(\.pid))
            }
        }
        if let adminerPid = adminerState.pid,
           adminerState.status == .running || adminerState.status == .starting {
            managedPIDs.formUnion(DevProcessTree.descendants(of: [adminerPid], in: processNodes))
        }
        let packagesPrefix = paths.packagesDirectory.path + "/"
        let devToolsPathPIDs = Set(processNodes.filter { $0.executablePath.hasPrefix(packagesPrefix) }.map(\.pid))
        var serviceBinaryNames = Set<String>()
        for installation in installations where installation.kind.hasService {
            for candidate in DevToolSpec.serverBinaryCandidates(for: installation.kind) {
                let base = (candidate as NSString).lastPathComponent.lowercased()
                if !base.isEmpty { serviceBinaryNames.insert(base) }
            }
        }
        let orphanCandidates = processNodes.filter { node in
            guard node.pid > 1, !managedPIDs.contains(node.pid) else { return false }
            guard !DevProcessTree.isProtected(node), !ProcessGuard.protectedNames.contains(node.name.lowercased()) else { return false }
            if node.executablePath.hasPrefix(packagesPrefix) { return true }
            let name = node.name.lowercased()
            guard serviceBinaryNames.contains(name) else { return false }
            if node.executablePath.isEmpty && node.uid == 0 { return true }
            let family = DevProcessTree.descendants(of: [node.pid], in: processNodes)
            return !family.isDisjoint(with: devToolsPathPIDs)
        }
        if !orphanCandidates.isEmpty {
            checks += 1
            var seenOrphanPIDs = Set<Int32>()
            for root in DevProcessTree.roots(of: orphanCandidates) where seenOrphanPIDs.insert(root.pid).inserted {
                let familyPIDs = DevProcessTree.descendants(of: [root.pid], in: processNodes)
                let relevant = processNodes.filter { node in
                    guard familyPIDs.contains(node.pid) else { return false }
                    if node.pid == root.pid { return true }
                    if DevProcessTree.isProtected(node) { return false }
                    return node.executablePath.hasPrefix(packagesPrefix)
                        || node.name.caseInsensitiveCompare(root.name) == .orderedSame
                }
                // 确认这一组确实是 DevTools 的进程；只按名字匹配到的系统同名进程（例如系统装过的 nginx）不算。
                let hasDevToolsPath = relevant.contains { $0.executablePath.hasPrefix(packagesPrefix) }
                    || root.executablePath.hasPrefix(packagesPrefix)
                let rootServiceName = root.name.lowercased()
                let rootOnlyByName = root.uid == 0
                    && serviceBinaryNames.contains(rootServiceName)
                    && !root.executablePath.lowercased().contains("homebrew")
                    && !root.executablePath.hasPrefix("/usr/")
                    && !root.executablePath.hasPrefix("/opt/")
                guard hasDevToolsPath || rootOnlyByName else { continue }
                let pids = relevant.map(\.pid).sorted()
                var matchingID: UUID?
                let rootName = root.name.lowercased()
                for installation in serviceInstallations where state(for: installation.id).status != .running {
                    let bases = DevToolSpec.serverBinaryCandidates(for: installation.kind).map {
                        ($0 as NSString).lastPathComponent.lowercased()
                    }
                    if bases.contains(rootName) {
                        matchingID = installation.id
                        break
                    }
                }
                snapshot.orphanProcesses.append(
                    DevDiagnosticOrphanProcess(name: root.name,
                                               user: Self.userName(for: root.uid),
                                               pids: pids,
                                               executablePath: root.executablePath,
                                               rootPID: root.pid,
                                               descendantCount: max(0, pids.count - 1),
                                               matchingServiceID: matchingID))
            }
            // 这些端口占用者全部属于刚发现的残留进程时，端口问题由「结束残留进程」那一项覆盖，
            // 不再重复列出第二条「结束占用端口进程」的动作。
            let orphanPIDs = snapshot.orphanProcesses.flatMap(\.pids)
            if !orphanPIDs.isEmpty {
                snapshot.portConflicts.removeAll { conflict in
                    conflict.occupants.allSatisfy { desc in
                        orphanPIDs.contains { desc.contains("PID \($0)") }
                    }
                }
            }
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

        case .removeStaleServiceFiles(let paths):
            return try performRemoveStaleServiceFiles(paths)

        case .terminateOrphanProcesses(let pids):
            return try await performTerminateOrphanProcesses(pids)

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
        var stoppedPIDs = Set<Int32>()
        for port in ports {
            let result = await terminatePortProcesses(port)
            stoppedPIDs.formUnion(result.killedPIDs)
            if let failure = result.failure {
                failures.append(failure)
            } else {
                clearPortConflictState(port: port)
            }
        }
        if !failures.isEmpty {
            let prefix: [String] = stoppedPIDs.isEmpty
                ? []
                : [L10n.f("已结束 {0} 个进程，但仍有未解决的问题：", stoppedPIDs.count)]
            throw DevDiagnosticRepairFailure(message: (prefix + failures).joined(separator: "\n"))
        }
        return L10n.f("已结束 {0} 个占用端口的进程", stoppedPIDs.count)
    }

    /// 结束一个端口的占用进程。
    ///
    /// 关键点（nginx master / worker 那类树状进程）：
    /// - lsof 只列出持有监听套接字的 worker，root 启动的 master 不在列表里；
    ///   只杀 worker 会被 master 立刻重新拉起，看起来「杀完端口还占着」。
    /// - 先按父子关系把同族进程（master + 全部 worker）一起算进目标，再走
    ///   5 秒正常退出，超过 5 秒由特权助手 SIGKILL（root master 只有助手能杀）。
    /// - 强杀后重新查端口；如果还有新拉起的 worker 或漏网进程，再枚举、再强杀，
    ///   直到端口真的空出来或者连续没有进展为止。
    private func terminatePortProcesses(_ port: Int) async -> (killedPIDs: Set<Int32>, failure: String?) {
        var killed = Set<Int32>()
        var lastFailure: String?
        for attempt in 0..<4 {
            let base = await occupyingOccupants(port: port)
            if base.isEmpty { return (killed, nil) }
            let nodes = Self.processNodes()
            var targets = DevProcessTree.killTargets(for: base.map(\.pid), in: nodes)
            if targets.isEmpty {
                let basePIDs = Set(base.map(\.pid))
                targets = nodes.filter { basePIDs.contains($0.pid) && !DevProcessTree.isProtected($0) }
            }
            guard !targets.isEmpty else {
                lastFailure = L10n.f("端口 {0} 仍被占用：{1}", port, base.map(\.summary).joined(separator: "、"))
                break
            }
            var madeProgress = false
            if attempt == 0 {
                let occupants = targets.map {
                    DevPortOccupant(pid: $0.pid, name: $0.name,
                                    user: Self.userName(for: $0.uid), port: port)
                }
                let conflict = DevPortConflict(port: port, occupants: occupants.isEmpty ? base : occupants)
                let outcome = await DevPortTerminationRunner(driver: .live).run(conflict) { _ in }
                killed.formUnion(outcome.normalExited)
                killed.formUnion(outcome.forcedKilled)
                madeProgress = !outcome.normalExited.isEmpty || !outcome.forcedKilled.isEmpty
                if !outcome.failed.isEmpty {
                    let reasons = outcome.failed.keys.sorted().map { pid -> String in
                        let who = conflict.occupants.first { $0.pid == pid }?.summary ?? "PID \(pid)"
                        return "\(who)：\(outcome.failed[pid] ?? L10n.t("未知错误"))"
                    }.joined(separator: "；")
                    lastFailure = L10n.f("端口 {0}：{1}", port, reasons)
                } else {
                    lastFailure = nil
                }
            } else {
                let pids = targets.map(\.pid)
                let report = await DevPortTerminationLive.forceKill(pids)
                killed.formUnion(report.killed)
                madeProgress = !report.killed.isEmpty
                var reasons: [String] = []
                for (pid, reason) in report.refused {
                    reasons.append("\(Self.processSummary(pid: pid, in: targets))：\(reason)")
                }
                for (pid, reason) in report.failed {
                    reasons.append("\(Self.processSummary(pid: pid, in: targets))：\(reason)")
                }
                if !reasons.isEmpty {
                    lastFailure = L10n.f("端口 {0}：{1}", port, reasons.joined(separator: "；"))
                }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
            let remaining = await occupyingOccupants(port: port)
            if remaining.isEmpty { return (killed, nil) }
            if !madeProgress {
                lastFailure = lastFailure ?? L10n.f("端口 {0} 仍被占用：{1}", port,
                                                    remaining.map(\.summary).joined(separator: "、"))
                break
            }
            lastFailure = L10n.f("端口 {0} 仍被占用：{1}", port,
                                 remaining.map(\.summary).joined(separator: "、"))
        }
        let remaining = await occupyingOccupants(port: port)
        if remaining.isEmpty { return (killed, nil) }
        return (killed, lastFailure ?? L10n.f("端口 {0} 仍被占用：{1}", port,
                                              remaining.map(\.summary).joined(separator: "、")))
    }

    // MARK: 遗留文件 / 残留进程

    private func performRemoveStaleServiceFiles(_ paths: [String]) throws -> String {
        let fm = FileManager.default
        let rootPrefix = pathsRootPrefix()
        var removed = 0
        var failures: [String] = []
        for path in paths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard url.path.hasPrefix(rootPrefix) else {
                failures.append(L10n.f("{0}：不在开发者工具目录内，已跳过", path))
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            do {
                try fm.removeItem(at: url)
                removed += 1
            } catch {
                failures.append(L10n.f("{0}：{1}", url.path, error.localizedDescription))
            }
        }
        if !failures.isEmpty {
            throw DevDiagnosticRepairFailure(message: failures.joined(separator: "\n"))
        }
        return L10n.f("已删除 {0} 个阻塞启动的遗留文件", removed)
    }

    private func pathsRootPrefix() -> String {
        var prefix = paths.root.standardizedFileURL.path
        if !prefix.hasSuffix("/") { prefix += "/" }
        return prefix
    }

    private func performTerminateOrphanProcesses(_ pids: [Int32]) async throws -> String {
        let firstNodes = Self.processNodes()
        var targetPIDs = DevProcessTree.descendants(of: Set(pids), in: firstNodes)
        for pid in pids {
            for node in DevProcessTree.killTargets(for: [pid], in: firstNodes) {
                targetPIDs.insert(node.pid)
            }
        }
        let initialTargets = firstNodes.filter { targetPIDs.contains($0.pid) && !DevProcessTree.isProtected($0) }
        guard !initialTargets.isEmpty else {
            return L10n.t("残留进程已经退出，无需结束")
        }

        let binaryPaths = Set(initialTargets.map(\.executablePath).filter { !$0.isEmpty })
        let names = Set(initialTargets.map { $0.name.lowercased() })

        var totalKilled = 0
        var pending = initialTargets
        for round in 0..<4 {
            let result = await terminateProcessNodes(pending, grace: round == 0 ? 2.0 : 0.8)
            totalKilled += result.killedCount
            if !result.failures.isEmpty {
                throw DevDiagnosticRepairFailure(message: result.failures.joined(separator: "\n"))
            }
            // nginx 的 master 在被强制结束前可能又拉起下一批 worker（不在上一轮的快照里），
            // 重新抓一次进程表，把同二进制、仍在运行的进程一起收尾。
            let survivorNodes = Self.processNodes()
                .filter { node in
                    guard !DevProcessTree.isProtected(node) else { return false }
                    if !node.executablePath.isEmpty {
                        return binaryPaths.contains(node.executablePath)
                    }
                    return node.uid == 0 && names.contains(node.name.lowercased())
                }
                .filter { DevPortTerminationLive.processIsAlive($0.pid) }
            if survivorNodes.isEmpty {
                return L10n.f("已结束 {0} 个残留进程", totalKilled)
            }
            if round == 3 { break }
            pending = survivorNodes
        }
        let stillAlive = pending.filter { DevPortTerminationLive.processIsAlive($0.pid) }
        if stillAlive.isEmpty { return L10n.f("已结束 {0} 个残留进程", totalKilled) }
        let failureNames = stillAlive.map { "\($0.name) (PID \($0.pid), \(Self.userName(for: $0.uid)))" }
        throw DevDiagnosticRepairFailure(
            message: L10n.f("仍未能结束的进程：{0}", failureNames.joined(separator: "、")))
    }

    private func terminateProcessNodes(_ nodes: [DevProcessNode],
                                       grace: TimeInterval) async -> (killedCount: Int, failures: [String]) {
        let byPID = Dictionary(nodes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var alive = Set(nodes.filter { DevPortTerminationLive.processIsAlive($0.pid) }.map(\.pid))
        guard !alive.isEmpty else { return (0, []) }
        for pid in alive.sorted() {
            _ = Darwin.kill(pid_t(pid), SIGTERM)
        }
        let deadline = Date().addingTimeInterval(grace)
        while !alive.isEmpty && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
            alive = alive.filter { DevPortTerminationLive.processIsAlive($0) }
        }
        var failures: [String] = []
        if !alive.isEmpty {
            let pids = alive.sorted()
            let report = await DevPortTerminationLive.forceKill(pids)
            for pid in alive {
                if let reason = report.refused[pid] ?? report.failed[pid] {
                    let node = byPID[pid]
                    let who = node.map { "\($0.name) (PID \(pid), \(Self.userName(for: $0.uid)))" } ?? "PID \(pid)"
                    failures.append("\(who)：\(reason)")
                }
            }
            let forceDeadline = Date().addingTimeInterval(1.2)
            var stillAlive: Set<Int32> = []
            repeat {
                stillAlive = Set(alive.filter { pid in
                    guard report.refused[pid] == nil, report.failed[pid] == nil else { return false }
                    return DevPortTerminationLive.processIsAlive(pid)
                })
                if stillAlive.isEmpty { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            } while Date() < forceDeadline
            for pid in stillAlive {
                failures.append(L10n.f("PID {0}：发送 SIGKILL 后进程仍在运行", pid))
            }
        }
        let killedCount = nodes.filter { !DevPortTerminationLive.processIsAlive($0.pid) }.count
        return (killedCount, failures)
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

    private static func processNodes() -> [DevProcessNode] {
        DevProcessTree.liveNodes()
    }

    private static func userName(for uid: UInt32) -> String {
        DevProcessTree.userName(for: uid)
    }

    private static func processSummary(pid: Int32, in nodes: [DevProcessNode]) -> String {
        DevProcessTree.processSummary(pid: pid, in: nodes)
    }

    /// 站点域名是否解析到本机回环地址（/etc/hosts 或本地 DNS）。
    private static func resolvesToLoopback(_ domain: String) -> Bool {
        var hints = addrinfo(ai_flags: 0, ai_family: AF_UNSPEC, ai_socktype: SOCK_STREAM,
                             ai_protocol: 0, ai_addrlen: 0, ai_canonname: nil,
                             ai_addr: nil, ai_next: nil)
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(domain, nil, &hints, &result) == 0, let first = result else {
            return false
        }
        defer { freeaddrinfo(first) }
        var current: UnsafeMutablePointer<addrinfo>? = first
        while let info = current {
            if let addr = info.pointee.ai_addr {
                let family = Int32(addr.pointee.sa_family)
                if family == AF_INET {
                    let sin = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in.self).pointee
                    let host = UInt32(bigEndian: sin.sin_addr.s_addr)
                    if (host >> 24) == 127 { return true }
                } else if family == AF_INET6 {
                    let sin6 = UnsafeRawPointer(addr).assumingMemoryBound(to: sockaddr_in6.self).pointee
                    var address = sin6.sin6_addr
                    let bytes = withUnsafeBytes(of: &address) { Array($0) }
                    if bytes.count == 16, bytes[0..<15].allSatisfy({ $0 == 0 }), bytes[15] == 1 {
                        return true
                    }
                }
            }
            current = info.pointee.ai_next
        }
        return false
    }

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
