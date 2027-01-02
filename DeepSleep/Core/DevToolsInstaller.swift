//
//  DevToolsInstaller.swift
//  Deep Sleep
//
//  安装流程总控：
//    - 预编译包：下载（主归档 + 附加归档）→ 解压 → 布局归一化 → 校验可执行文件 → 生成安装记录；
//    - 源码编译：下载源码与依赖 → 构建依赖 → configure / make / make install → 校验；
//    - Python 虚拟环境（MLX）：用已安装的 Python 创建 venv 并 pip 安装 mlx、mlx-lm。
//  所有工作目录放在 build/ 下，成功后才把 staging 目录搬到 packages/，失败不留半成品。
//

import Foundation

public struct DevInstallProgress: Sendable {
    public enum Stage: String, Sendable {
        case preparing
        case downloading
        case extracting
        case building
        case verifying
        case done

        public var title: String {
            switch self {
            case .preparing:   return L10n.t("准备中")
            case .downloading: return L10n.t("下载中")
            case .extracting:  return L10n.t("解压中")
            case .building:    return L10n.t("编译中")
            case .verifying:   return L10n.t("校验中")
            case .done:        return L10n.t("已完成")
            }
        }
    }

    public var stage: Stage
    public var detail: String
    public var fraction: Double?

    public init(stage: Stage, detail: String = "", fraction: Double? = nil) {
        self.stage = stage
        self.detail = detail
        self.fraction = fraction
    }
}

public final class DevToolsInstaller {

    private let paths: DevToolsPaths
    private let downloader: DevToolsDownloader
    private let catalog: DevToolsCatalog

    public init(paths: DevToolsPaths,
                downloader: DevToolsDownloader = DevToolsDownloader(sdm: SDMDownloadService.shared),
                catalog: DevToolsCatalog = .shared) {
        self.paths = paths
        self.downloader = downloader
        self.catalog = catalog
    }

    public typealias ProgressHandler = @Sendable (DevInstallProgress) -> Void

    private func checkCancelled() throws {
        if Task.isCancelled { throw DevToolsError.cancelled }
    }

    private func checkCommand(_ result: DevToolsCommandResult) throws {
        if result.cancelled || Task.isCancelled { throw DevToolsError.cancelled }
    }

    // MARK: - 安装入口

    public func install(kind: DevToolKind,
                        version: String,
                        option: DevInstallOption,
                        policy: DevDownloadPolicy = .automatic,
                        customProxyPrefix: String? = nil,
                        preferredRouteURL: URL? = nil,
                        pythonExecutable: URL? = nil,
                        phpExtensions: [DevPHPExtension]? = nil,
                        sourceArguments: String? = nil,
                        progress: ProgressHandler? = nil) async throws -> DevInstallation {
        try checkCancelled()
        try paths.ensureDirectories()
        progress?(DevInstallProgress(stage: .preparing, detail: L10n.f("准备安装 {0} {1}", kind.displayName, version), fraction: 0))

        let staging = paths.buildDirectory
            .appendingPathComponent("staging-\(kind.rawValue)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }

        switch option.method {
        case .prebuilt:
            try await installPrebuilt(kind: kind, version: version, option: option, staging: staging,
                                      policy: policy, customProxyPrefix: customProxyPrefix,
                                      preferredRouteURL: preferredRouteURL, progress: progress)
        case .sourceBuild:
            try await installFromSource(kind: kind, version: version, option: option, staging: staging,
                                        policy: policy, customProxyPrefix: customProxyPrefix,
                                        preferredRouteURL: preferredRouteURL,
                                        phpExtensions: phpExtensions,
                                        sourceArguments: sourceArguments,
                                        progress: progress)
        case .pythonVenv:
            try await installPythonVenv(kind: kind, version: version, staging: staging,
                                        pythonExecutable: pythonExecutable, progress: progress)
        }

        try checkCancelled()
        progress?(DevInstallProgress(stage: .verifying, detail: L10n.t("检查可执行文件"), fraction: 0.94))
        if kind.hasService {
            guard DevToolSpec.resolveBinary(for: kind, in: staging) != nil else {
                throw DevToolsError.missingExecutable(L10n.f("{0} 安装后找不到服务可执行文件", kind.displayName))
            }
        }

        try checkCancelled()
        let destination = paths.packageDirectory(kind: kind, version: version)
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if manager.fileExists(atPath: destination.path) {
            try manager.removeItem(at: destination)
        }
        try manager.moveItem(at: staging, to: destination)
        if Task.isCancelled {
            try? manager.removeItem(at: destination)
            throw DevToolsError.cancelled
        }

        let size = directorySize(destination)
        let relativePath = "packages/\(kind.rawValue)/\(DevToolPathSanitizer.safeComponent(version))"
        var installation = DevInstallation(kind: kind,
                                           version: version,
                                           method: option.method,
                                           arch: option.arch ?? .current,
                                           relativePath: relativePath,
                                           sizeBytes: size,
                                           config: DevToolSpec.schema(for: kind).defaults(),
                                           binaryHint: option.binaryHint)
        installation.initialised = !needsInitialisation(kind)
        progress?(DevInstallProgress(stage: .done, detail: L10n.t("安装完成"), fraction: 1.0))
        return installation
    }

    private func needsInitialisation(_ kind: DevToolKind) -> Bool {
        switch kind {
        case .postgres, .mysql: return false
        default: return true
        }
    }

    // MARK: - 预编译包

    private func installPrebuilt(kind: DevToolKind,
                                 version: String,
                                 option: DevInstallOption,
                                 staging: URL,
                                 policy: DevDownloadPolicy,
                                 customProxyPrefix: String?,
                                 preferredRouteURL: URL? = nil,
                                 progress: ProgressHandler?) async throws {
        let parts = option.parts
        let manager = FileManager.default
        for (index, part) in parts.enumerated() {
            try checkCancelled()
            let weight = Double(index) / Double(max(1, parts.count))
            progress?(DevInstallProgress(stage: .downloading,
                                         detail: L10n.f("下载 {0}（{1}/{2}）", part.fileName, index + 1, parts.count),
                                         fraction: weight * 0.8))
            let archive = try await downloadPart(part,
                                                 destination: paths.downloadsDirectory.appendingPathComponent(part.fileName),
                                                 policy: policy,
                                                 customProxyPrefix: customProxyPrefix,
                                                 preferredRouteURL: preferredRouteURL) { p in
                let base = weight * 0.8
                let span = 0.8 / Double(max(1, parts.count))
                progress?(DevInstallProgress(stage: .downloading,
                                             detail: L10n.f("下载 {0}（{1}）", part.fileName, p.routeLabel),
                                             fraction: base + (p.fraction ?? 0) * span))
            }
            try checkCancelled()
            progress?(DevInstallProgress(stage: .extracting, detail: L10n.f("解压 {0}", part.fileName), fraction: 0.8))
            // 每个归档先解到独立目录再归并进 staging：否则第二个归档会看到
            // 已经存在的 bin/ 而跳过布局归一化（PHP 的 php-fpm 就会落在包根目录）。
            let partDir = paths.buildDirectory.appendingPathComponent("part-\(UUID().uuidString)", isDirectory: true)
            try manager.createDirectory(at: partDir, withIntermediateDirectories: true)
            defer { try? manager.removeItem(at: partDir) }
            try await DevToolsArchiveExtractor.extract(archiveURL: archive,
                                                       format: part.archive,
                                                       into: partDir,
                                                       stripRoot: part.stripRoot,
                                                       normalizeExecutables: option.normalizeExecutables)
            try checkCancelled()
            try mergeDirectory(partDir, into: staging)
            try checkCancelled()
        }
    }

    /// 把 `source` 里的内容移进 `destination`；同名目录递归合并。
    private func mergeDirectory(_ source: URL, into destination: URL) throws {
        let manager = FileManager.default
        let items = try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey], options: [])
        for item in items {
            let target = destination.appendingPathComponent(item.lastPathComponent)
            var isDir: ObjCBool = false
            let itemIsDir = manager.fileExists(atPath: item.path, isDirectory: &isDir) && isDir.boolValue
            var targetIsDir: ObjCBool = false
            let targetExists = manager.fileExists(atPath: target.path, isDirectory: &targetIsDir)
            if itemIsDir && targetExists && targetIsDir.boolValue {
                try mergeDirectory(item, into: target)
            } else {
                if targetExists { try manager.removeItem(at: target) }
                try manager.moveItem(at: item, to: target)
            }
        }
    }

    private func downloadPart(_ part: DevInstallPart,
                              destination: URL,
                              policy: DevDownloadPolicy,
                              customProxyPrefix: String?,
                              preferredRouteURL: URL? = nil,
                              progress: (@Sendable (DevDownloadProgress) -> Void)? = nil) async throws -> URL {
        try checkCancelled()
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 已有缓存且校验通过，不再重复下载。
        if manager.fileExists(atPath: destination.path), try verifyCachedFile(destination, part: part) {
            try checkCancelled()
            return destination
        }
        return try await {
            _ = try await downloader.download(part: part, destination: destination,
                                              policy: policy, customProxyPrefix: customProxyPrefix,
                                              preferredRouteURL: preferredRouteURL,
                                              progress: progress)
            try checkCancelled()
            return destination
        }()
    }

    private func verifyCachedFile(_ url: URL, part: DevInstallPart) throws -> Bool {
        if let sha = part.sha256?.lowercased(), !sha.isEmpty {
            return (try? DevToolsFileHasher.sha256Hex(of: url)) == sha
        }
        if let md5 = part.md5?.lowercased(), !md5.isEmpty {
            return (try? DevToolsFileHasher.md5Hex(of: url)) == md5
        }
        if let size = part.sizeBytes {
            let actual = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            return actual == size
        }
        return false
    }

    // MARK: - 源码编译

    private func installFromSource(kind: DevToolKind,
                                   version: String,
                                   option: DevInstallOption,
                                   staging: URL,
                                   policy: DevDownloadPolicy,
                                   customProxyPrefix: String?,
                                   preferredRouteURL: URL?,
                                   phpExtensions: [DevPHPExtension]?,
                                   sourceArguments: String?,
                                   progress: ProgressHandler?) async throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/xcrun") else {
            throw DevToolsError.missingXcode
        }
        // 真正检查命令行工具是否可用
        try checkCancelled()
        let clt = await DevToolsProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/xcode-select"),
                                                  arguments: ["-p"], timeout: 10)
        try checkCommand(clt)
        guard clt.succeeded else { throw DevToolsError.missingXcode }

        let manager = FileManager.default
        // 源码构建全程在无空格的临时根目录里进行：nginx / apache / redis 的 Makefile
        // 把构建目录与安装前缀原样写进规则，路径带空格会让 make 报
        // 「objs/Makefile: *** missing separator. Stop.」（默认数据目录
        // ~/Library/Application Support/DeepSleep 正好带空格）。编译安装完再把
        // 产物搬进 staging。
        let tempBase: URL = {
            let tmp = FileManager.default.temporaryDirectory
            if !tmp.path.contains(" ") { return tmp }
            return URL(fileURLWithPath: "/tmp", isDirectory: true)
        }()
        let buildRoot = tempBase.appendingPathComponent("deepsleep-devtools-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: buildRoot, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: buildRoot) }
        let installRoot = buildRoot.appendingPathComponent("install", isDirectory: true)
        try manager.createDirectory(at: installRoot, withIntermediateDirectories: true)
        let logFile = paths.logsDirectory.appendingPathComponent("build-\(kind.rawValue)-\(DevToolPathSanitizer.safeComponent(version)).log")
        try manager.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)

        // 1. 下载并解压主源码
        let sourcePart = option.parts[0]
        progress?(DevInstallProgress(stage: .downloading, detail: L10n.f("下载源码 {0}", sourcePart.fileName), fraction: 0.05))
        let archive = try await downloadPart(sourcePart,
                                             destination: paths.downloadsDirectory.appendingPathComponent(sourcePart.fileName),
                                             policy: policy, customProxyPrefix: customProxyPrefix,
                                             preferredRouteURL: preferredRouteURL) { p in
            progress?(DevInstallProgress(stage: .downloading, detail: L10n.f("下载源码 {0}", p.routeLabel),
                                         fraction: 0.05 + (p.fraction ?? 0) * 0.2))
        }
        try checkCancelled()
        progress?(DevInstallProgress(stage: .extracting, detail: L10n.f("解压 {0}", sourcePart.fileName), fraction: 0.26))
        let sourceDir = buildRoot.appendingPathComponent("src", isDirectory: true)
        try manager.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try await DevToolsArchiveExtractor.extract(archiveURL: archive, format: sourcePart.archive,
                                                   into: sourceDir, stripRoot: true, normalizeExecutables: false)
        try checkCancelled()

        let depsPrefix = buildRoot.appendingPathComponent("deps", isDirectory: true)
        try manager.createDirectory(at: depsPrefix, withIntermediateDirectories: true)

        let customArguments = DevToolsSourceBuilder.parseArguments(
            sourceArguments ?? "", expandExtensionNames: kind == .php)
        let plan = try DevToolsSourceBuilder.plan(kind: kind, depsPrefix: depsPrefix,
                                                  installDir: installRoot, sourceDir: sourceDir,
                                                  phpExtensions: phpExtensions,
                                                  customArguments: customArguments)

        // 2. 依赖
        let depsAreSourcesOnly = (kind == .nginx)
        var totalSteps = plan.commands.count + plan.installCommands.count
        if !depsAreSourcesOnly {
            for dep in plan.dependencies {
                totalSteps += DevToolsSourceBuilder.dependencyCommands(for: dep, prefix: depsPrefix.appendingPathComponent(dep.name)).count
            }
        }
        var stepIndex = 0
        func stepFraction() -> Double {
            stepIndex += 1
            let span = 0.64
            return 0.28 + (Double(stepIndex) / Double(max(1, totalSteps))) * span
        }

        for dep in plan.dependencies {
            try checkCancelled()
            let depURL = paths.downloadsDirectory.appendingPathComponent(dep.fileName)
            progress?(DevInstallProgress(stage: .downloading, detail: L10n.f("下载依赖 {0}", dep.name), fraction: 0.28))
            let depPart = DevInstallPart(fileName: dep.fileName, archive: dep.archive, sha256: dep.sha256, urls: dep.urls)
            let archiveURL = try await downloadPart(depPart, destination: depURL, policy: policy, customProxyPrefix: customProxyPrefix)
            try checkCancelled()
            let depSrc = depsPrefix.appendingPathComponent("\(dep.name)-src", isDirectory: true)
            try manager.createDirectory(at: depSrc, withIntermediateDirectories: true)
            try await DevToolsArchiveExtractor.extract(archiveURL: archiveURL, format: dep.archive,
                                                       into: depSrc, stripRoot: true, normalizeExecutables: false)
            try checkCancelled()
            if depsAreSourcesOnly { continue }
            let depPrefix = depsPrefix.appendingPathComponent(dep.name, isDirectory: true)
            let commands = DevToolsSourceBuilder.dependencyCommands(for: dep, prefix: depPrefix)
            for command in commands {
                progress?(DevInstallProgress(stage: .building,
                                             detail: L10n.f("编译依赖 {0}：{1}", dep.name, command.executable),
                                             fraction: stepFraction()))
                try await runBuildCommand(command, workingDirectory: depSrc, logFile: logFile, extraEnvironment: [:])
            }
        }

        // 3. 主程序 configure / make
        for command in plan.commands {
            try checkCancelled()
            progress?(DevInstallProgress(stage: .building,
                                         detail: L10n.f("编译 {0}：{1}", kind.displayName, command.executable),
                                         fraction: stepFraction()))
            try await runBuildCommand(command, workingDirectory: sourceDir, logFile: logFile, extraEnvironment: [:])
        }
        for command in plan.installCommands {
            try checkCancelled()
            progress?(DevInstallProgress(stage: .building,
                                         detail: L10n.f("安装 {0} 文件", kind.displayName),
                                         fraction: stepFraction()))
            try await runBuildCommand(command, workingDirectory: sourceDir, logFile: logFile, extraEnvironment: [:])
        }
        // 把临时安装前缀里的产物搬进 staging（staging 位于用户的 Application Support，
        // 允许带空格，但不再参与任何 make 规则）。
        try checkCancelled()
        try mergeDirectory(installRoot, into: staging)
    }

    private func runBuildCommand(_ command: DevBuildCommand,
                                 workingDirectory: URL,
                                 logFile: URL,
                                 extraEnvironment: [String: String]) async throws {
        var commandDirectory = workingDirectory
        if let relative = command.workingDirectory {
            if relative.hasPrefix("/") {
                commandDirectory = URL(fileURLWithPath: relative)
            } else {
                commandDirectory = workingDirectory.appendingPathComponent(relative)
            }
        }
        let executable: URL
        if command.executable.hasPrefix("/") {
            executable = URL(fileURLWithPath: command.executable)
        } else {
            executable = commandDirectory.appendingPathComponent(command.executable)
        }
        var env: [String: String] = [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory()
        ]
        for (k, v) in extraEnvironment { env[k] = v }
        for (k, v) in command.environment { env[k] = v }
        // command.environment 里给的 PATH 需要带上系统目录；如果只给了 pcre2/bin，补上系统路径。
        if let path = command.environment["PATH"] {
            env["PATH"] = path + ":/usr/bin:/bin:/usr/sbin:/sbin"
        }
        try checkCancelled()
        let result = await DevToolsProcessRunner.run(executable: executable,
                                                     arguments: command.arguments,
                                                     workingDirectory: commandDirectory,
                                                     environment: env,
                                                     timeout: 3600,
                                                     logFile: logFile,
                                                     appendLog: true)
        try checkCommand(result)
        if result.timedOut {
            throw DevToolsError.buildFailed(L10n.f("{0} 超时，请查看构建日志：{1}", command.executable, logFile.path))
        }
        if result.status != 0 {
            let tail = result.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(600)
            throw DevToolsError.buildFailed(L10n.f("{0} 退出码 {1}（构建日志：{2}）：{3}",
                                                   command.executable, result.status, logFile.path, String(tail)))
        }
    }

    // MARK: - Python 虚拟环境（MLX）

    private func installPythonVenv(kind: DevToolKind,
                                   version: String,
                                   staging: URL,
                                   pythonExecutable: URL?,
                                   progress: ProgressHandler?) async throws {
        try checkCancelled()
        guard let python = pythonExecutable else {
            throw DevToolsError.validation([L10n.t("请先安装 Python 运行时（MLX 依赖 Python）")])
        }
        let manager = FileManager.default
        let logFile = paths.logsDirectory.appendingPathComponent("build-\(kind.rawValue)-\(DevToolPathSanitizer.safeComponent(version)).log")
        try manager.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let venv = staging.appendingPathComponent("venv", isDirectory: true)

        progress?(DevInstallProgress(stage: .preparing, detail: L10n.t("创建 Python 虚拟环境"), fraction: 0.1))
        let create = await DevToolsProcessRunner.run(executable: python,
                                                     arguments: ["-m", "venv", venv.path],
                                                     timeout: 300,
                                                     logFile: logFile,
                                                     appendLog: true)
        try checkCommand(create)
        guard create.succeeded else {
            throw DevToolsError.buildFailed(L10n.f("创建虚拟环境失败（构建日志：{0}）：{1}",
                                                   logFile.path, String(create.output.suffix(400))))
        }
        try checkCancelled()
        let venvPython = venv.appendingPathComponent("bin/python")
        let pipEnv = [
            "PIP_INDEX_URL": "https://pypi.tuna.tsinghua.edu.cn/simple",
            "PIP_TRUSTED_HOST": "pypi.tuna.tsinghua.edu.cn",
            "PIP_DISABLE_PIP_VERSION_CHECK": "1",
            "PIP_NO_INPUT": "1"
        ]
        progress?(DevInstallProgress(stage: .downloading, detail: L10n.t("安装 mlx 与 mlx-lm（国内 PyPI 镜像）"), fraction: 0.35))
        let install = await DevToolsProcessRunner.run(executable: venvPython,
                                                      arguments: ["-m", "pip", "install", "--upgrade", "pip"],
                                                      environment: pipEnv,
                                                      timeout: 600,
                                                      logFile: logFile,
                                                      appendLog: true)
        try checkCommand(install)
        let result = await DevToolsProcessRunner.run(executable: venvPython,
                                                     arguments: ["-m", "pip", "install", "mlx", "mlx-lm"],
                                                     environment: pipEnv,
                                                     timeout: 1800,
                                                     logFile: logFile,
                                                     appendLog: true)
        try checkCommand(result)
        if !result.succeeded {
            // 国内镜像失败时退回官方 PyPI 再试一次。
            try checkCancelled()
            let fallbackEnv = ["PIP_DISABLE_PIP_VERSION_CHECK": "1", "PIP_NO_INPUT": "1"]
            let retry = await DevToolsProcessRunner.run(executable: venvPython,
                                                        arguments: ["-m", "pip", "install", "mlx", "mlx-lm"],
                                                        environment: fallbackEnv,
                                                        timeout: 1800,
                                                        logFile: logFile,
                                                        appendLog: true)
            try checkCommand(retry)
            guard retry.succeeded else {
                throw DevToolsError.buildFailed(L10n.f("pip 安装失败（构建日志：{0}）：{1}",
                                                       logFile.path, String(retry.output.suffix(500))))
            }
        }
        try checkCancelled()
        guard manager.isExecutableFile(atPath: venvPython.path) else {
            throw DevToolsError.missingExecutable("venv/bin/python")
        }
    }

    // MARK: - 目录大小

    private func directorySize(_ url: URL) -> Int64 {
        let manager = FileManager.default
        guard let enumerator = manager.enumerator(at: url,
                                                  includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
                                                  options: [.skipsHiddenFiles]) else { return 0 }
        var total: Int64 = 0
        while let item = enumerator.nextObject() as? URL {
            let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}
