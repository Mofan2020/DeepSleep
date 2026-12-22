//
//  DevToolsDiagnostics.swift
//  Deep Sleep
//
//  开发者工具与软件包的自动诊断与修复计划。
//
//  这一文件是**纯逻辑**：只收一份快照（`DevToolsDiagnosticSnapshot`，由服务层采集），
//  输出问题列表与修复动作清单（`DevDiagnosticReport`）。不碰文件系统、不启动进程、
//  不调用网络 —— 采集与执行在 `DevToolsDiagnostics+Service.swift` 里。
//
//  为什么把「有哪些问题、要修哪些东西」跟「怎么修」分开：
//  1. 一键修复必须先**列出全部修复操作**给用户确认，清单必须与真正执行的动作是同一份，
//     不能确认时是一份、执行时另算一份。界面拿的就是这里产出的 `repairs`。
//  2. 分类规则（「日志里出现 Address already in use 就是端口问题」）能单独测，
//     不需要起真 nginx 或真的拥有一个被占用的 80 端口。
//
//  修复动作的 `kind` 带目标参数（路径 / 服务 id / 端口），执行层只认可整类动作，
//  不会自己再猜「应该修哪里」。
//

import Foundation

// MARK: - 基础类型

public enum DevDiagnosticCategory: String, CaseIterable, Sendable {
    case permissions
    case service
    case network

    public var title: String {
        switch self {
        case .permissions: return L10n.t("权限")
        case .service:     return L10n.t("服务")
        case .network:     return L10n.t("网络")
        }
    }

    public var symbolName: String {
        switch self {
        case .permissions: return "lock.shield"
        case .service:     return "gearshape.2"
        case .network:     return "network"
        }
    }
}

public enum DevDiagnosticSeverity: Int, Comparable, Sendable {
    case info = 0
    case warning = 1
    case critical = 2

    public static func < (lhs: DevDiagnosticSeverity, rhs: DevDiagnosticSeverity) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

// MARK: - 快照

public struct DevDiagnosticDirectoryProblem: Equatable, Sendable {
    public var path: String
    /// true = 目录不存在，需要创建；false = 存在但当前用户不可写/不可进入。
    public var missing: Bool

    public init(path: String, missing: Bool) {
        self.path = path
        self.missing = missing
    }
}

public struct DevDiagnosticNamedPath: Equatable, Sendable {
    public var name: String
    public var path: String
    public var detail: String

    public init(name: String, path: String, detail: String) {
        self.name = name
        self.path = path
        self.detail = detail
    }
}

public struct DevDiagnosticServiceRef: Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var isRunning: Bool

    public init(id: UUID, name: String, isRunning: Bool) {
        self.id = id
        self.name = name
        self.isRunning = isRunning
    }
}

public struct DevDiagnosticServiceConfigError: Equatable, Sendable {
    public var serviceID: UUID
    public var serviceName: String
    public var message: String

    public init(serviceID: UUID, serviceName: String, message: String) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.message = message
    }
}

public struct DevDiagnosticServiceCrash: Equatable, Sendable {
    public var serviceID: UUID
    public var serviceName: String
    /// 服务状态里记下的错误原文（例如「Nginx 启动后立即退出（退出码 1）…」）。
    public var errorText: String
    /// 服务日志末尾几行，用来判断退出原因。
    public var logTail: String

    public init(serviceID: UUID, serviceName: String, errorText: String, logTail: String) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.errorText = errorText
        self.logTail = logTail
    }
}

public struct DevDiagnosticPortConflict: Equatable, Sendable {
    public var serviceID: UUID?
    public var serviceName: String
    public var port: Int
    /// 占用者描述，例如 "nginx (PID 123, mofan)"。
    public var occupants: [String]

    public init(serviceID: UUID?, serviceName: String, port: Int, occupants: [String]) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.port = port
        self.occupants = occupants
    }
}

public struct DevDiagnosticSiteCertificateProblem: Equatable, Sendable {
    public var siteID: UUID
    public var domain: String
    public var serverName: String
    public var reason: String

    public init(siteID: UUID, domain: String, serverName: String, reason: String) {
        self.siteID = siteID
        self.domain = domain
        self.serverName = serverName
        self.reason = reason
    }
}

public struct DevDiagnosticUnreachableService: Equatable, Sendable {
    public var serviceID: UUID
    public var serviceName: String
    public var message: String

    public init(serviceID: UUID, serviceName: String, message: String) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.message = message
    }
}

/// 服务目录里属于其他用户（比如 root）或当前用户不可写的文件。
/// 典型来源：root 启动过的 nginx 留下的 `runtime/nginx/<版本>/nginx.pid`。
public struct DevDiagnosticServiceFile: Equatable, Sendable {
    public var serviceID: UUID
    public var serviceName: String
    public var path: String
    public var detail: String

    public init(serviceID: UUID, serviceName: String, path: String, detail: String) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.path = path
        self.detail = detail
    }
}

/// 不在当前服务状态管理范围内的开发者服务进程（孤儿 master / worker）。
public struct DevDiagnosticOrphanProcess: Equatable, Sendable {
    public var name: String
    public var user: String
    public var pids: [Int32]
    public var executablePath: String
    public var rootPID: Int32
    public var descendantCount: Int
    /// 如果这组残留进程对应某个已安装且当前没在运行的服务，修完可以直接把它启动起来。
    public var matchingServiceID: UUID?

    public init(name: String, user: String, pids: [Int32], executablePath: String,
                rootPID: Int32, descendantCount: Int, matchingServiceID: UUID? = nil) {
        self.name = name
        self.user = user
        self.pids = pids
        self.executablePath = executablePath
        self.rootPID = rootPID
        self.descendantCount = descendantCount
        self.matchingServiceID = matchingServiceID
    }
}

/// 磁盘上的配置文件与当前设置生成的内容不一致（被手动改过或版本升级后过期）。
public struct DevDiagnosticConfigDrift: Equatable, Sendable {
    public var serviceID: UUID
    public var serviceName: String
    public var path: String
    public var detail: String

    public init(serviceID: UUID, serviceName: String, path: String, detail: String) {
        self.serviceID = serviceID
        self.serviceName = serviceName
        self.path = path
        self.detail = detail
    }
}

/// 服务层采集到的原始事实。所有字段都是纯数据，测试可以直接拼。
public struct DevToolsDiagnosticSnapshot: Equatable, Sendable {
    public var directories: [DevDiagnosticDirectoryProblem] = []
    public var postgresPermissions: [DevDiagnosticNamedPath] = []
    public var nonExecutableBinaries: [DevDiagnosticNamedPath] = []
    public var missingBinaries: [DevDiagnosticNamedPath] = []
    public var shimProblems: [String] = []
    public var zshBlockProblem: DevDiagnosticNamedPath?
    public var serviceConfigErrors: [DevDiagnosticServiceConfigError] = []
    public var serviceCrashes: [DevDiagnosticServiceCrash] = []
    public var portConflicts: [DevDiagnosticPortConflict] = []
    public var siteCertificateProblems: [DevDiagnosticSiteCertificateProblem] = []
    public var hostsMismatchDomains: [String] = []
    public var unresolvedDomains: [String] = []
    public var helperInstalled: Bool = false
    public var webServicesOrSitesPresent: Bool = false
    public var runningButUnreachable: [DevDiagnosticUnreachableService] = []
    public var blockedServiceFiles: [DevDiagnosticServiceFile] = []
    public var orphanProcesses: [DevDiagnosticOrphanProcess] = []
    public var configDrift: [DevDiagnosticConfigDrift] = []
    public var services: [DevDiagnosticServiceRef] = []
    public var checkedCount: Int = 0

    public init() {}
}

// MARK: - 修复动作

/// 一类修复要动的目标。执行层按 kind 分派，不自己再查「哪里坏了」。
public enum DevRepairKind: Equatable, Sendable {
    /// 创建缺失目录并把目录权限修到 0755。
    case createDirectories([String])
    /// 把 PostgreSQL 数据目录权限收紧到 0700。
    case fixPostgresPermissions([String])
    /// 给已安装的主程序补执行权限（chmod +x）。
    case fixBinaryPermissions([String])
    /// 重新生成 DevTools/bin 下的命令软链接。
    case refreshShims
    /// 重写 ~/.zshrc 里的 Deep Sleep 托管区块。
    case repairZshBlock(path: String)
    /// 重新导出站点 HTTPS 证书文件（自动模式缺证书时一并补签）。
    case refreshSiteCertificates
    /// 按当前设置重新生成服务配置文件。
    case regenerateServiceConfigs([UUID])
    /// 结束占用端口的进程（先正常退出，5 秒后强制退出）。
    case terminatePortOccupants([Int])
    /// 删除属于其他用户（如 root）而阻塞服务启动的 pid / 日志 / 配置文件。
    case removeStaleServiceFiles([String])
    /// 结束残留的、不受当前服务状态管理的开发者服务进程（例如旧 root nginx master）。
    case terminateOrphanProcesses([Int32])
    /// 启动受影响的服务。
    case startServices([UUID])
    /// 重启显示运行中但端口未监听的服务。
    case restartServices([UUID])
    /// 重写 /etc/hosts 里 Deep Sleep 管理的站点域名区块。
    case syncHosts

    public var stableID: String {
        switch self {
        case .createDirectories:      return "repair-directories"
        case .fixPostgresPermissions: return "fix-postgres-permissions"
        case .fixBinaryPermissions:   return "fix-binary-permissions"
        case .refreshShims:           return "refresh-shims"
        case .repairZshBlock:         return "repair-zsh-block"
        case .refreshSiteCertificates: return "refresh-site-certificates"
        case .regenerateServiceConfigs: return "regenerate-service-configs"
        case .terminatePortOccupants: return "terminate-port-occupants"
        case .removeStaleServiceFiles: return "remove-stale-service-files"
        case .terminateOrphanProcesses: return "terminate-orphan-processes"
        case .startServices:          return "start-services"
        case .restartServices:        return "restart-services"
        case .syncHosts:              return "sync-hosts"
        }
    }
}

/// 一条要执行的修复操作。`detail` 就是二次确认弹窗里逐条展示的内容。
public struct DevRepairAction: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let detail: String
    public let kind: DevRepairKind

    public init(id: String, title: String, detail: String, kind: DevRepairKind) {
        self.id = id
        self.title = title
        self.detail = detail
        self.kind = kind
    }
}

public struct DevRepairResult: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let succeeded: Bool
    public let message: String

    public init(id: String, title: String, succeeded: Bool, message: String) {
        self.id = id
        self.title = title
        self.succeeded = succeeded
        self.message = message
    }
}

// MARK: - 问题与报告

public struct DevDiagnosticIssue: Identifiable, Equatable, Sendable {
    public let id: String
    public let category: DevDiagnosticCategory
    public let severity: DevDiagnosticSeverity
    public let title: String
    public let detail: String
    public let suggestion: String?
    /// 对应 `DevDiagnosticReport.repairs` 里的 action id。
    public let repairIDs: [String]

    public init(id: String,
                category: DevDiagnosticCategory,
                severity: DevDiagnosticSeverity,
                title: String,
                detail: String,
                suggestion: String? = nil,
                repairIDs: [String] = []) {
        self.id = id
        self.category = category
        self.severity = severity
        self.title = title
        self.detail = detail
        self.suggestion = suggestion
        self.repairIDs = repairIDs
    }
}

public struct DevDiagnosticReport: Equatable, Sendable {
    public let generatedAt: Date
    public let issues: [DevDiagnosticIssue]
    /// 按执行顺序排列的、去重后的全部修复动作。
    public let repairs: [DevRepairAction]
    public let checkedCount: Int

    public init(generatedAt: Date,
                issues: [DevDiagnosticIssue],
                repairs: [DevRepairAction],
                checkedCount: Int) {
        self.generatedAt = generatedAt
        self.issues = issues
        self.repairs = repairs
        self.checkedCount = checkedCount
    }

    public var criticalCount: Int { issues.filter { $0.severity == .critical }.count }

    public var repairableIssueCount: Int { issues.filter { !$0.repairIDs.isEmpty }.count }

    public var summary: String {
        if issues.isEmpty {
            return L10n.f("检查了 {0} 项，没有发现问题。", checkedCount)
        }
        if repairableIssueCount > 0 {
            return L10n.f("检查了 {0} 项，发现 {1} 个问题，其中 {2} 个可以自动修复。",
                          checkedCount, issues.count, repairableIssueCount)
        }
        return L10n.f("检查了 {0} 项，发现 {1} 个问题，需要手动处理。", checkedCount, issues.count)
    }
}

// MARK: - 计划器

public enum DevToolsDiagnosticPlanner {

    enum CrashCause: Equatable {
        case port([Int])
        case certificate
        case permission
        case config
        case unknown
    }

    /// 从崩溃信息与日志尾部判断退出原因。只做字符串匹配，不读文件。
    static func classifyCrash(_ crash: DevDiagnosticServiceCrash) -> CrashCause {
        let text = (crash.errorText + "\n" + crash.logTail).lowercased()
        if text.contains("address already in use")
            || text.contains("eaddrinuse")
            || (text.contains("bind() to") && text.contains("failed"))
            || text.contains("已被占用") {
            return .port(portsMentioned(in: crash.logTail + "\n" + crash.errorText))
        }
        if text.contains("permission denied")
            || text.contains("operation not permitted")
            || text.contains("权限不够")
            || text.contains("权限不足") {
            return .permission
        }
        if (text.contains("certificate") || text.contains("ssl"))
            && (text.contains("no such file") || text.contains("cannot load")
                || text.contains("failed to load") || text.contains("expired")
                || text.contains("invalid")) {
            return .certificate
        }
        if text.contains("unknown directive")
            || text.contains("syntax error")
            || text.contains("conftest failed")
            || text.contains("[emerg]")
            || text.contains("invalid number")
            || text.contains("invalid value") {
            return .config
        }
        return .unknown
    }

    /// 取出日志里出现的监听端口（`:80`、`port 8080` 这类写法）。
    static func portsMentioned(in text: String) -> [Int] {
        var found: [Int] = []
        let pattern = "(?::|port\\s+)(\\d{2,5})\\b"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = text as NSString
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 1,
                  let value = Int(ns.substring(with: match.range(at: 1))),
                  (1...65535).contains(value),
                  !found.contains(value) else { continue }
            found.append(value)
        }
        return found
    }

    public static func plan(snapshot: DevToolsDiagnosticSnapshot,
                            now: Date = Date()) -> DevDiagnosticReport {
        let serviceNameByID = Dictionary(uniqueKeysWithValues: snapshot.services.map { ($0.id, $0.name) })
        let runningIDs = Set(snapshot.services.filter(\.isRunning).map(\.id))

        // 先给每个崩溃归类，决定要不要给「启动服务」动作。
        let classified = snapshot.serviceCrashes.map { (crash: $0, cause: classifyCrash($0)) }
        var startIDs: [UUID] = []
        var restartIDs: [UUID] = []
        func addStart(_ id: UUID) {
            if runningIDs.contains(id) {
                if !restartIDs.contains(id) { restartIDs.append(id) }
            } else if !startIDs.contains(id) {
                startIDs.append(id)
            }
        }
        for (crash, _) in classified { addStart(crash.serviceID) }
        for error in snapshot.serviceConfigErrors where !Self.configErrorIsManualOnly(error.message) {
            addStart(error.serviceID)
        }
        for conflict in snapshot.portConflicts {
            if let id = conflict.serviceID, !runningIDs.contains(id) {
                if !startIDs.contains(id) { startIDs.append(id) }
            }
        }
        for file in snapshot.blockedServiceFiles where serviceNameByID[file.serviceID] != nil {
            addStart(file.serviceID)
        }
        for orphan in snapshot.orphanProcesses {
            if let id = orphan.matchingServiceID { addStart(id) }
        }
        for item in snapshot.runningButUnreachable where !restartIDs.contains(item.serviceID) {
            restartIDs.append(item.serviceID)
        }

        var repairs: [DevRepairAction] = []

        if !snapshot.directories.isEmpty {
            let lines = snapshot.directories.map { problem -> String in
                problem.missing
                    ? L10n.f("创建目录：{0}", problem.path)
                    : L10n.f("修复目录权限为 0755：{0}", problem.path)
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.createDirectories([]).stableID,
                title: L10n.f("修复开发者工具目录（{0} 处）", snapshot.directories.count),
                detail: lines.joined(separator: "\n"),
                kind: .createDirectories(snapshot.directories.map(\.path))))
        }

        if !snapshot.postgresPermissions.isEmpty {
            let lines = snapshot.postgresPermissions.map {
                L10n.f("{0}：{1}（{2}，改为 0700）", $0.name, $0.path, $0.detail)
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.fixPostgresPermissions([]).stableID,
                title: L10n.t("修正 PostgreSQL 数据目录权限"),
                detail: lines.joined(separator: "\n"),
                kind: .fixPostgresPermissions(snapshot.postgresPermissions.map(\.path))))
        }

        if !snapshot.nonExecutableBinaries.isEmpty {
            let lines = snapshot.nonExecutableBinaries.map {
                L10n.f("{0}：为 {1} 添加执行权限", $0.name, $0.path)
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.fixBinaryPermissions([]).stableID,
                title: L10n.f("修复可执行文件权限（{0} 个）", snapshot.nonExecutableBinaries.count),
                detail: lines.joined(separator: "\n"),
                kind: .fixBinaryPermissions(snapshot.nonExecutableBinaries.map(\.path))))
        }

        if !snapshot.blockedServiceFiles.isEmpty {
            let lines = snapshot.blockedServiceFiles.map {
                L10n.f("{0}：{1}（{2}）", $0.serviceName, $0.path, $0.detail)
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.removeStaleServiceFiles([]).stableID,
                title: L10n.f("清理阻塞服务启动的遗留文件（{0} 个）", snapshot.blockedServiceFiles.count),
                detail: lines.joined(separator: "\n"),
                kind: .removeStaleServiceFiles(snapshot.blockedServiceFiles.map(\.path))))
        }

        if !snapshot.shimProblems.isEmpty {
            repairs.append(DevRepairAction(
                id: DevRepairKind.refreshShims.stableID,
                title: L10n.t("重建命令行软链接"),
                detail: snapshot.shimProblems.joined(separator: "\n"),
                kind: .refreshShims))
        }

        if let zsh = snapshot.zshBlockProblem {
            repairs.append(DevRepairAction(
                id: DevRepairKind.repairZshBlock(path: "").stableID,
                title: L10n.t("重写 ~/.zshrc 的 Deep Sleep 托管区块"),
                detail: L10n.f("{0}：{1}", zsh.path, zsh.detail),
                kind: .repairZshBlock(path: zsh.path)))
        }

        if !snapshot.siteCertificateProblems.isEmpty {
            let lines = snapshot.siteCertificateProblems.map {
                L10n.f("{0}（{1}）：{2}", $0.domain, $0.serverName, $0.reason)
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.refreshSiteCertificates.stableID,
                title: L10n.f("重新导出站点 HTTPS 证书（{0} 个）", snapshot.siteCertificateProblems.count),
                detail: lines.joined(separator: "\n"),
                kind: .refreshSiteCertificates))
        }

        let repairableConfigErrors = snapshot.serviceConfigErrors.filter { !Self.configErrorIsManualOnly($0.message) }
        let driftPairs = snapshot.configDrift.map { ($0.serviceID, $0.serviceName) }
        let configPairs = repairableConfigErrors.map { ($0.serviceID, $0.serviceName) } + driftPairs
        if !configPairs.isEmpty {
            let names = uniqueNames(configPairs)
            var lines = repairableConfigErrors.map {
                L10n.f("{0}：{1}", $0.serviceName, $0.message)
            }
            lines += snapshot.configDrift.map {
                L10n.f("{0}：{1}（{2}）", $0.serviceName, $0.detail, $0.path)
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.regenerateServiceConfigs([]).stableID,
                title: L10n.t("重新生成服务配置文件"),
                detail: L10n.f("重新生成并写回：{0}", names.joined(separator: "、"))
                    + "\n" + lines.joined(separator: "\n"),
                kind: .regenerateServiceConfigs(uniqueIDs(configPairs))))
        } else {
            // 崩溃原因指向配置或证书时，也把重新生成配置列进修复清单。
            let needsConfig = classified.contains { entry in
                switch entry.cause {
                case .config, .unknown: return true
                case .certificate: return false
                case .port, .permission: return false
                }
            }
            if needsConfig {
                let ids = uniqueIDs(classified.compactMap { entry -> (UUID, String)? in
                    switch entry.cause {
                    case .config, .unknown: return (entry.crash.serviceID, entry.crash.serviceName)
                    case .certificate, .port, .permission: return nil
                    }
                })
                let names = ids.map { serviceNameByID[$0] ?? $0.uuidString }
                repairs.append(DevRepairAction(
                    id: DevRepairKind.regenerateServiceConfigs([]).stableID,
                    title: L10n.t("重新生成服务配置文件"),
                    detail: L10n.f("按当前设置重新生成并写回：{0}", names.joined(separator: "、")),
                    kind: .regenerateServiceConfigs(ids)))
            }
        }

        if !snapshot.portConflicts.isEmpty {
            let byPort = Dictionary(grouping: snapshot.portConflicts, by: \.port)
            let lines = byPort.keys.sorted().map { port -> String in
                let entries = byPort[port] ?? []
                let occupants = uniqueStrings(entries.flatMap(\.occupants))
                let services = uniqueStrings(entries.map(\.serviceName))
                return L10n.f("端口 {0}（{1}）：{2}", port, services.joined(separator: "、"),
                              occupants.isEmpty ? L10n.t("占用进程未知") : occupants.joined(separator: "、"))
            }
            repairs.append(DevRepairAction(
                id: DevRepairKind.terminatePortOccupants([]).stableID,
                title: L10n.f("结束占用端口的进程（{0} 个端口）", byPort.count),
                detail: lines.joined(separator: "\n")
                    + "\n" + L10n.t("先请求正常退出，5 秒后仍未退出则强制结束。"),
                kind: .terminatePortOccupants(byPort.keys.sorted())))
        }

        if !snapshot.orphanProcesses.isEmpty {
            let lines = snapshot.orphanProcesses.map { process -> String in
                let pids = process.pids.sorted().map(String.init).joined(separator: "、")
                if process.descendantCount > 0 {
                    return L10n.f("{0}（{1}）：PID {2}（根进程 {3}，含 {4} 个子进程）",
                                  process.name, process.user, pids, process.rootPID,
                                  process.descendantCount)
                }
                return L10n.f("{0}（{1}）：PID {2}", process.name, process.user, pids)
            }
            let allPids = snapshot.orphanProcesses.flatMap(\.pids)
            repairs.append(DevRepairAction(
                id: DevRepairKind.terminateOrphanProcesses([]).stableID,
                title: L10n.f("结束残留的开发者服务进程（{0} 个）", allPids.count),
                detail: lines.joined(separator: "\n")
                    + "\n" + L10n.t("先请求正常退出，仍未退出则通过特权助手强制结束。"),
                kind: .terminateOrphanProcesses(allPids)))
        }

        if !startIDs.isEmpty {
            let names = startIDs.map { serviceNameByID[$0] ?? $0.uuidString }
            repairs.append(DevRepairAction(
                id: DevRepairKind.startServices([]).stableID,
                title: L10n.f("启动受影响的服务（{0} 个）", startIDs.count),
                detail: L10n.f("修复完成后依次启动：{0}", names.joined(separator: "、")),
                kind: .startServices(startIDs)))
        }

        if !restartIDs.isEmpty {
            let names = restartIDs.map { serviceNameByID[$0] ?? $0.uuidString }
            repairs.append(DevRepairAction(
                id: DevRepairKind.restartServices([]).stableID,
                title: L10n.f("重启异常服务（{0} 个）", restartIDs.count),
                detail: L10n.f("重新启动：{0}", names.joined(separator: "、")),
                kind: .restartServices(restartIDs)))
        }

        let hostsRepairable = snapshot.helperInstalled
            && !(snapshot.hostsMismatchDomains.isEmpty && snapshot.unresolvedDomains.isEmpty)
        if hostsRepairable {
            let domains = uniqueStrings(snapshot.hostsMismatchDomains + snapshot.unresolvedDomains).sorted()
            repairs.append(DevRepairAction(
                id: DevRepairKind.syncHosts.stableID,
                title: L10n.f("同步站点域名到 /etc/hosts（{0} 个）", domains.count),
                detail: L10n.f("写入 Deep Sleep 管理的 hosts 区块：{0}", domains.joined(separator: "、")),
                kind: .syncHosts))
        }

        let repairIDSet = Set(repairs.map(\.id))
        func existing(_ ids: String...) -> [String] { ids.filter { repairIDSet.contains($0) } }

        var issues: [DevDiagnosticIssue] = []

        if !snapshot.directories.isEmpty {
            let lines = snapshot.directories.map { problem -> String in
                problem.missing
                    ? L10n.f("目录不存在：{0}", problem.path)
                    : L10n.f("目录不可写或不可进入：{0}", problem.path)
            }
            issues.append(DevDiagnosticIssue(
                id: "permissions.directories",
                category: .permissions,
                severity: .warning,
                title: L10n.f("开发者工具目录有 {0} 处缺失或权限不对", snapshot.directories.count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("目录缺失或不可写会导致安装、日志写入与服务启动失败。"),
                repairIDs: existing(DevRepairKind.createDirectories([]).stableID)))
        }

        if !snapshot.postgresPermissions.isEmpty {
            let lines = snapshot.postgresPermissions.map {
                L10n.f("{0}：{1}（{2}）", $0.name, $0.path, $0.detail)
            }
            issues.append(DevDiagnosticIssue(
                id: "permissions.postgres",
                category: .permissions,
                severity: .critical,
                title: L10n.t("PostgreSQL 数据目录权限过宽"),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("PostgreSQL 只接受 0700 或 0750 的数据目录，权限过宽会直接拒绝启动。"),
                repairIDs: existing(DevRepairKind.fixPostgresPermissions([]).stableID)))
        }

        if !snapshot.nonExecutableBinaries.isEmpty {
            let lines = snapshot.nonExecutableBinaries.map {
                L10n.f("{0}：{1}", $0.name, $0.path)
            }
            issues.append(DevDiagnosticIssue(
                id: "permissions.binaries",
                category: .permissions,
                severity: .critical,
                title: L10n.f("有 {0} 个程序缺少执行权限", snapshot.nonExecutableBinaries.count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("程序文件没有执行权限时服务无法启动。"),
                repairIDs: existing(DevRepairKind.fixBinaryPermissions([]).stableID)))
        }

        if !snapshot.missingBinaries.isEmpty {
            let lines = snapshot.missingBinaries.map {
                L10n.f("{0}：找不到 {1}", $0.name, $0.path)
            }
            issues.append(DevDiagnosticIssue(
                id: "permissions.missing-binaries",
                category: .permissions,
                severity: .critical,
                title: L10n.f("有 {0} 个已安装软件包找不到主程序", snapshot.missingBinaries.count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("安装目录可能不完整：请先在「软件包」里卸载，再重新安装这个版本。"),
                repairIDs: []))
        }

        if !snapshot.blockedServiceFiles.isEmpty {
            let lines = snapshot.blockedServiceFiles.map {
                L10n.f("{0}：{1}（{2}）", $0.serviceName, $0.path, $0.detail)
            }
            issues.append(DevDiagnosticIssue(
                id: "permissions.service-files",
                category: .permissions,
                severity: .critical,
                title: L10n.f("有 {0} 个服务文件属于其他用户或当前用户不可写", snapshot.blockedServiceFiles.count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("服务曾以 root 启动时，留下的 pid 或日志文件会阻止普通权限再次启动（Permission denied）。一键修复会删除这些遗留文件。"),
                repairIDs: existing(DevRepairKind.removeStaleServiceFiles([]).stableID)))
        }

        if !snapshot.shimProblems.isEmpty {
            issues.append(DevDiagnosticIssue(
                id: "permissions.shims",
                category: .permissions,
                severity: .warning,
                title: L10n.f("命令行软链接需要重建（{0} 处）", snapshot.shimProblems.count),
                detail: snapshot.shimProblems.joined(separator: "\n"),
                suggestion: L10n.t("终端里找不到新装的命令，或者命令指向已经删除的旧版本。"),
                repairIDs: existing(DevRepairKind.refreshShims.stableID)))
        }

        if let zsh = snapshot.zshBlockProblem {
            issues.append(DevDiagnosticIssue(
                id: "permissions.zsh-block",
                category: .permissions,
                severity: .warning,
                title: L10n.t("~/.zshrc 里的 Deep Sleep PATH 区块缺失或过期"),
                detail: "\(zsh.path)：\(zsh.detail)",
                suggestion: L10n.t("新开终端后仍然找不到 npm、php 等刚安装的命令。"),
                repairIDs: existing(DevRepairKind.repairZshBlock(path: "").stableID)))
        }

        for (index, error) in snapshot.serviceConfigErrors.enumerated() {
            if Self.configErrorIsManualOnly(error.message) {
                issues.append(DevDiagnosticIssue(
                    id: "service.config.\(index)",
                    category: .service,
                    severity: .critical,
                    title: L10n.f("{0} 的启动配置无法生成", error.serviceName),
                    detail: error.message,
                    suggestion: Self.manualConfigSuggestion(for: error.message),
                    repairIDs: []))
                continue
            }
            let lower = error.message.lowercased()
            let mentionsCert = lower.contains("证书") || lower.contains("certificate") || lower.contains("pem")
            var ids: [String] = []
            if mentionsCert { ids += existing(DevRepairKind.refreshSiteCertificates.stableID) }
            ids += existing(DevRepairKind.regenerateServiceConfigs([]).stableID)
            ids += existing(DevRepairKind.startServices([]).stableID)
            issues.append(DevDiagnosticIssue(
                id: "service.config.\(index)",
                category: .service,
                severity: .critical,
                title: L10n.f("{0} 的启动配置无法生成", error.serviceName),
                detail: error.message,
                suggestion: Self.manualConfigSuggestion(for: error.message),
                repairIDs: uniqueStrings(ids)))
        }

        if !snapshot.configDrift.isEmpty {
            let lines = snapshot.configDrift.map {
                L10n.f("{0}：{1}（{2}）", $0.serviceName, $0.detail, $0.path)
            }
            issues.append(DevDiagnosticIssue(
                id: "service.config-drift",
                category: .service,
                severity: .warning,
                title: L10n.f("有 {0} 个服务配置文件与当前设置不一致", snapshot.configDrift.count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("配置文件被手动改过或已过期；按当前设置重新生成，正在运行的服务会重启后生效。"),
                repairIDs: existing(DevRepairKind.regenerateServiceConfigs([]).stableID)))
        }

        for (index, entry) in classified.enumerated() {
            let crash = entry.crash
            var ids: [String] = []
            var reasonText = L10n.t("未能从日志判断具体原因。")
            switch entry.cause {
            case .port(let ports):
                let matched = snapshot.portConflicts.filter { ports.isEmpty || ports.contains($0.port) }
                let portsText = ports.isEmpty
                    ? L10n.t("端口被占用")
                    : L10n.f("端口 {0} 被占用", ports.map(String.init).joined(separator: "、"))
                reasonText = L10n.f("日志显示{0}。", portsText)
                if !matched.isEmpty {
                    ids += existing(DevRepairKind.terminatePortOccupants([]).stableID)
                }
            case .permission:
                reasonText = L10n.t("日志显示权限不足（Permission denied）。")
                ids += existing(DevRepairKind.createDirectories([]).stableID)
                ids += existing(DevRepairKind.fixBinaryPermissions([]).stableID)
                ids += existing(DevRepairKind.fixPostgresPermissions([]).stableID)
                ids += existing(DevRepairKind.removeStaleServiceFiles([]).stableID)
            case .certificate:
                reasonText = L10n.t("日志显示证书文件加载失败。")
                ids += existing(DevRepairKind.refreshSiteCertificates.stableID)
                ids += existing(DevRepairKind.regenerateServiceConfigs([]).stableID)
            case .config:
                reasonText = L10n.t("日志显示配置文件存在语法或指令错误。")
                ids += existing(DevRepairKind.regenerateServiceConfigs([]).stableID)
            case .unknown:
                ids += existing(DevRepairKind.regenerateServiceConfigs([]).stableID)
            }
            ids += existing(DevRepairKind.startServices([]).stableID)
            ids += existing(DevRepairKind.restartServices([]).stableID)

            let tail = tailLines(crash.logTail)
            var detailParts = [reasonText, L10n.f("上次错误：{0}", crash.errorText)]
            if !tail.isEmpty {
                detailParts.append(L10n.f("日志末尾：{0}", tail))
            }
            let crashText = crash.errorText.lowercased()
            let isImmediate = crash.errorText.contains("启动后立即退出")
                || crash.errorText.contains("意外退出")
                || crashText.contains("exited immediately")
                || crashText.contains("exited unexpectedly")
                || crashText.contains("unexpectedly exited")
            issues.append(DevDiagnosticIssue(
                id: "service.crash.\(index)",
                category: .service,
                severity: isImmediate ? .critical : .warning,
                title: isImmediate
                    ? L10n.f("{0} 启动后立即退出", crash.serviceName)
                    : L10n.f("{0} 上次启动失败", crash.serviceName),
                detail: detailParts.joined(separator: "\n"),
                suggestion: ids.isEmpty
                    ? L10n.t("请打开该服务的日志确认原因。")
                    : L10n.t("一键修复会先修复上述原因，再重新启动服务并保留原日志。"),
                repairIDs: uniqueStrings(ids)))
        }

        if !snapshot.portConflicts.isEmpty {
            let byPort = Dictionary(grouping: snapshot.portConflicts, by: \.port)
            for port in byPort.keys.sorted() {
                let entries = byPort[port] ?? []
                let services = uniqueStrings(entries.map(\.serviceName))
                let occupants = uniqueStrings(entries.flatMap(\.occupants))
                var ids = existing(DevRepairKind.terminatePortOccupants([]).stableID)
                ids += existing(DevRepairKind.startServices([]).stableID)
                issues.append(DevDiagnosticIssue(
                    id: "service.port.\(port)",
                    category: .service,
                    severity: .critical,
                    title: L10n.f("端口 {0} 被占用（{1} 无法启动）", port, services.joined(separator: "、")),
                    detail: occupants.isEmpty
                        ? L10n.t("占用进程未知，请用网络工具确认后再启动服务。")
                        : L10n.f("占用者：{0}", occupants.joined(separator: "、")),
                    suggestion: L10n.t("结束占用端口的进程后，Deep Sleep 会按清单重新启动受影响的服务。"),
                    repairIDs: uniqueStrings(ids)))
            }
        }

        if !snapshot.orphanProcesses.isEmpty {
            let lines = snapshot.orphanProcesses.map { process -> String in
                let pids = process.pids.sorted().map(String.init).joined(separator: "、")
                return L10n.f("{0}（{1}）：PID {2}；程序 {3}", process.name, process.user, pids,
                              process.executablePath.isEmpty ? "—" : process.executablePath)
            }
            let count = snapshot.orphanProcesses.reduce(0) { $0 + $1.pids.count }
            var ids = existing(DevRepairKind.terminateOrphanProcesses([]).stableID)
            ids += existing(DevRepairKind.terminatePortOccupants([]).stableID)
            ids += existing(DevRepairKind.startServices([]).stableID)
            issues.append(DevDiagnosticIssue(
                id: "service.orphan-processes",
                category: .service,
                severity: .critical,
                title: L10n.f("发现 {0} 个残留的开发者服务进程", count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("这些进程不在当前服务状态里（可能是旧版本启动或助手重启后遗留），会占用端口或让新服务起不来。一键修复会连同其子进程一起结束。"),
                repairIDs: uniqueStrings(ids)))
        }

        if !snapshot.siteCertificateProblems.isEmpty {
            let lines = snapshot.siteCertificateProblems.map {
                L10n.f("{0}（{1}）：{2}", $0.domain, $0.serverName, $0.reason)
            }
            issues.append(DevDiagnosticIssue(
                id: "service.site-certificates",
                category: .service,
                severity: .critical,
                title: L10n.f("有 {0} 个 HTTPS 站点证书不可用", snapshot.siteCertificateProblems.count),
                detail: lines.joined(separator: "\n"),
                suggestion: L10n.t("证书文件缺失或读不出来时，Web 服务器会启动失败或浏览器显示不安全。"),
                repairIDs: existing(DevRepairKind.refreshSiteCertificates.stableID)))
        }

        for (index, item) in snapshot.runningButUnreachable.enumerated() {
            issues.append(DevDiagnosticIssue(
                id: "service.unreachable.\(index)",
                category: .service,
                severity: .warning,
                title: L10n.f("{0} 显示运行中，但端口没有在监听", item.serviceName),
                detail: item.message,
                suggestion: L10n.t("进程可能已经异常，重启服务后重新检查。"),
                repairIDs: existing(DevRepairKind.restartServices([]).stableID)))
        }

        if snapshot.webServicesOrSitesPresent && !snapshot.helperInstalled {
            issues.append(DevDiagnosticIssue(
                id: "network.helper-missing",
                category: .network,
                severity: .warning,
                title: L10n.t("未安装特权助手：80/443 端口转发与 hosts 写入不可用"),
                detail: L10n.t("没有特权助手时，Web 服务器只能使用 1024 以上端口，站点域名也不会自动写进 /etc/hosts。"),
                suggestion: L10n.t("请在「完全控制」页安装特权助手；这一步需要管理员密码，自动修复不会代你执行。"),
                repairIDs: []))
        }

        if !snapshot.hostsMismatchDomains.isEmpty {
            let domains = snapshot.hostsMismatchDomains.sorted()
            if snapshot.helperInstalled {
                issues.append(DevDiagnosticIssue(
                    id: "network.hosts-mismatch",
                    category: .network,
                    severity: .warning,
                    title: L10n.f("有 {0} 个站点域名没有写进 /etc/hosts", domains.count),
                    detail: domains.joined(separator: "、"),
                    suggestion: L10n.t("浏览器访问这些域名会解析不到本机；一键修复会重写 hosts 区块。"),
                    repairIDs: existing(DevRepairKind.syncHosts.stableID)))
            } else {
                issues.append(DevDiagnosticIssue(
                    id: "network.hosts-mismatch",
                    category: .network,
                    severity: .warning,
                    title: L10n.f("有 {0} 个站点域名没有写进 /etc/hosts", domains.count),
                    detail: domains.joined(separator: "、") + "\n" + L10n.t("当前未安装特权助手，无法自动修改 /etc/hosts。"),
                    suggestion: L10n.t("请在「完全控制」页安装特权助手后重试。"),
                    repairIDs: []))
            }
        }

        if !snapshot.unresolvedDomains.isEmpty {
            let domains = snapshot.unresolvedDomains.sorted()
            var ids = existing(DevRepairKind.syncHosts.stableID)
            if snapshot.helperInstalled && !snapshot.hostsMismatchDomains.isEmpty && ids.isEmpty {
                ids = existing(DevRepairKind.syncHosts.stableID)
            }
            issues.append(DevDiagnosticIssue(
                id: "network.unresolved",
                category: .network,
                severity: .warning,
                title: L10n.f("有 {0} 个站点域名解析不到本机", domains.count),
                detail: domains.joined(separator: "、"),
                suggestion: ids.isEmpty
                    ? L10n.t("请检查 /etc/hosts 中的站点条目，必要时刷新 DNS 缓存后重试。")
                    : L10n.t("一键修复会重写 /etc/hosts 中 Deep Sleep 管理的站点域名。"),
                repairIDs: ids))
        }

        issues.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity > rhs.severity }
            return lhs.id < rhs.id
        }

        return DevDiagnosticReport(generatedAt: now,
                                   issues: issues,
                                   repairs: repairs,
                                   checkedCount: snapshot.checkedCount)
    }

    // MARK: 小工具

    /// 有些配置错误不是「配置文件坏了」，重新生成多少遍也没用（缺特权助手、站点没选 PHP 版本等），
    /// 这类问题不能给修复按钮，否则用户点了只会得到一条一模一样的失败。
    static func configErrorIsManualOnly(_ message: String) -> Bool {
        let lower = message.lowercased()
        return message.contains("特权助手")
            || lower.contains("privileged helper")
            || message.contains("管理员权限")
            || lower.contains("没有选择 php")
            || message.contains("手动配置")
    }

    private static func manualConfigSuggestion(for message: String) -> String {
        let lower = message.lowercased()
        if message.contains("特权助手") || lower.contains("privileged helper") || message.contains("管理员权限") {
            return L10n.t("请先在「完全控制」安装特权助手，或把端口改到 1024 以上。")
        }
        if lower.contains("没有选择 php") {
            return L10n.t("请到「网站」里为该 PHP 站点选择已安装的 PHP 版本。")
        }
        return L10n.t("按当前设置重新生成配置；如果仍然失败，请检查对应站点的设置或手动配置内容。")
    }

    private static func uniqueStrings(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    private static func uniqueIDs(_ pairs: [(UUID, String)]) -> [UUID] {
        var seen = Set<UUID>()
        return pairs.map(\.0).filter { seen.insert($0).inserted }
    }

    private static func uniqueNames(_ pairs: [(UUID, String)]) -> [String] {
        var seen = Set<String>()
        return pairs.map(\.1).filter { seen.insert($0).inserted }
    }

    /// 只保留日志尾部最后几行非空内容，避免把几百行日志塞进详情。
    private static func tailLines(_ text: String) -> String {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.suffix(4).joined(separator: "\n")
    }
}
