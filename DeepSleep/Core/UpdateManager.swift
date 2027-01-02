//
//  UpdateManager.swift
//  Deep Sleep
//
//  应用自身的自动更新：从 GitHub Release 拉取 DeepSleep.zip，校验通过后
//  由一个临时目录里的更新器脚本替换本应用并重新启动。
//
//  更新器为什么必须独立出去：替换「正在运行的自己」要求先退出自己，
//  而进程一旦退出，就没有代码可以继续执行了。所以脚本写在临时目录 ——
//  不能写在 .app 里，因为 .app 正是要被替换掉的东西。
//
//  校验顺序（任何一步不过就放弃，绝不安装）：
//    1. Release 的 tag 能解析出**严格更新**的版本号；
//       解析失败一律当作「没有更新」，绝不当作「有更新」；
//    2. 下载下来的 zip 能解开；
//    3. 解出来的 .app 的 bundle id 正确；
//    4. 解出来的 .app 版本号与 Release 声称的一致；
//    5. 解出来的 .app 能通过 codesign 结构校验；
//    6. Release 若附带 DeepSleep.zip.sha256，则比对摘要。
//
//  链路上每一步都必须是用户看得见的（v1.11.1 修的就是这件事）：
//    检查 → 发现新版本（侧边栏红点）→ 用户点下载 → 校验 → （按开关）安装 → 重启
//  自动检查只负责发现新版本并在侧边栏「更新」旁显示红点；下载由用户在
//  更新页手动触发。这条链路由 UpdateFlow（纯逻辑，可离线回归）判定下一步
//  该做什么，UpdateManager 只负责执行。
//

import AppKit
import CryptoKit
import Foundation

@MainActor
final class UpdateManager: ObservableObject {

    static let shared = UpdateManager()

    // MARK: - 更新源

    /// 唯一的更新源。改仓库改这里。
    private static let owner = "Mofan2020"
    private static let repo = "DeepSleep"
    /// Release 资产文件名是固定的。
    private static let assetName = "DeepSleep.zip"
    private static let checksumAssetName = "DeepSleep.zip.sha256"
    private static let expectedBundleID = "com.skyc8266.deepsleep"

    private static let autoCheckKey = "com.skyc8266.deepsleep.autoCheckUpdates"
    private static let askKey = "com.skyc8266.deepsleep.askBeforeInstalling"
    private static let lastCheckKey = "com.skyc8266.deepsleep.lastUpdateCheckAt"
    /// 旧版「只装正式版」开关，只在升级到渠道设置前用于迁移。
    private static let skipPrereleaseKey = "com.skyc8266.deepsleep.skipPrereleaseUpdates"
    /// 更新渠道（stable / prerelease / nightly）。
    private static let channelKey = "com.skyc8266.deepsleep.updateChannel"
    /// 「上一轮真的动过手」的标记。应用下次启动时看到它，就去读结果文件。
    private static let pendingInstallKey = "com.skyc8266.deepsleep.pendingUpdateInstall"
    /// 上一次安装结果（结果文件的原文）。存一份是为了跨重启还在。
    private static let lastResultKey = "com.skyc8266.deepsleep.lastUpdateResult"
    /// 自动重试退避：网络 / 临时错误按指数退避（5s / 30s / 5min），非临时错误不再试。
    private static let retryDelays: [TimeInterval] = [5, 30, 5 * 60]
    private var retryCount = 0

    /// 自动检查的间隔：nightly 半小时一次（每天可能有多次提交），其它渠道一天一次。
    /// GitHub 对匿名 API 有 60 次/小时的限额，半小时一次远低于限额。
    private var checkInterval: TimeInterval {
        updateChannel == .nightly ? 30 * 60 : 24 * 60 * 60
    }

    // MARK: - 状态

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate(current: String)
        case available(version: String)
        case downloading(version: String, progress: Double)
        /// 下载完了，正在校验（摘要 / bundle id / 版本号 / 签名）。
        case verifying(version: String)
        /// 已下载并校验通过，等用户点「立即更新并重启」。
        case ready(version: String)
        /// 正在替换应用本体。
        case installing(version: String)
        /// 已经发起一次性管理员授权，正在等用户输密码。
        case awaitingAuthorization(version: String)
        /// 安装器已经接手，应用正在退出并重新打开。
        case relaunching(version: String)
        /// 替换失败（权限被拒、磁盘满、被取消…）。
        case installFailed(version: String, reason: String)
        /// 检查或准备阶段失败。
        case failed(String)

        var text: String {
            switch self {
            case .idle:                      return L10n.t("尚未检查")
            case .checking:                  return L10n.t("正在检查…")
            case .upToDate(let current):     return L10n.f("已是最新版本（{0}）", current)
            case .available(let version):    return L10n.f("发现新版本 {0}", version)
            case .downloading(let version, let progress):
                return L10n.f("正在下载 {0}（{1}%）", version, Int(progress * 100))
            case .verifying(let version):    return L10n.f("正在校验 {0}", version)
            case .ready(let version):        return L10n.f("{0} 已就绪，可立即安装", version)
            case .installing(let version):   return L10n.f("正在安装 {0}", version)
            case .awaitingAuthorization(let version):
                return L10n.f("等待管理员授权（安装 {0}）", version)
            case .relaunching(let version):
                return L10n.f("{0} 即将装好，正在退出并重新打开 Deep Sleep", version)
            case .installFailed(let version, let reason):
                return L10n.f("{0} 安装失败：{1}", version, reason)
            case .failed(let reason):        return L10n.f("失败：{0}", reason)
            }
        }

        var isBusy: Bool {
            switch self {
            case .checking, .downloading, .verifying, .installing,
                 .awaitingAuthorization, .relaunching:
                return true
            default:                      return false
            }
        }

        /// 已下载并校验通过、可以装的版本号（没有就 nil）。
        var readyVersion: String? {
            switch self {
            case .ready(let version):        return version
            case .installFailed(let version, _): return version
            default:                         return nil
            }
        }
    }

    @Published private(set) var phase: Phase = .idle

    /// 是否自动检查更新。
    @Published var automaticallyChecks: Bool {
        didSet {
            UserDefaults.standard.set(automaticallyChecks, forKey: Self.autoCheckKey)
        }
    }

    /// 下载校验完成后是否先问过用户再安装。
    /// 关掉它意味着「准备好就自己重启装掉」，适合不想被打断的场景。
    @Published var asksBeforeInstalling: Bool {
        didSet {
            UserDefaults.standard.set(asksBeforeInstalling, forKey: Self.askKey)
        }
    }

    /// 更新渠道。默认正式版（stable）。
    @Published var updateChannel: UpdateChannel {
        didSet {
            UserDefaults.standard.set(updateChannel.rawValue, forKey: Self.channelKey)
            if oldValue != updateChannel {
                // 换渠道后不要被上一个渠道的 24 小时检查间隔挡住，下一次自动检查立即生效。
                UserDefaults.standard.removeObject(forKey: Self.lastCheckKey)
            }
        }
    }

    /// 旧版「跳过预发布」开关的兼容视图：stable ⇔ true。
    var skipPrereleaseUpdates: Bool {
        get { updateChannel == .stable }
        set { updateChannel = newValue ? .stable : .prerelease }
    }

    /// 已下载并校验通过、等待安装的新版本。
    private var prepared: (version: String, appPath: String, workDirectory: String)?

    /// 检查发现、还没下载的新版本信息。只有用户点「下载更新」才会下载。
    private var pendingRelease: ReleaseInfo?

    /// 侧边栏「更新」旁的红点：有已发现但还没装上的新版本。
    var hasAvailableUpdate: Bool {
        if pendingRelease != nil { return true }
        switch phase {
        case .available, .downloading, .verifying, .ready, .installing,
             .awaitingAuthorization, .relaunching, .installFailed:
            return true
        default:
            return false
        }
    }

    /// 有没有等待用户点击下载的版本（含下载失败后可重试）。
    var canDownloadAvailableUpdate: Bool {
        guard pendingRelease != nil else { return false }
        if case .available = phase { return true }
        if case .failed = phase { return true }
        return false
    }

    /// 上一次更新的结果。启动时读一次 —— 用户只有重启之后才知道更新成没成。
    @Published private(set) var lastUpdateOutcome: UpdateFlow.LastOutcome = .never

    /// 当前应用版本。取自 bundle，保证与「关于」里显示的一致。
    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    /// 界面显示用的当前版本：nightly 版本带 v 前缀（`vN20261231_4`），其余原样。
    var currentVersionDisplay: String {
        UpdateNightly.parse(currentVersion)?.display ?? currentVersion
    }

    /// 正在运行 nightly 时用来比较 Release 的基准版本：构建时写进 Info.plist 的
    /// `DSNightlyBaseVersion`（构建时的 MARKETING_VERSION）。没有就退回当前版本。
    private var nightlyBaseVersion: String {
        let base = Bundle.main.object(forInfoDictionaryKey: "DSNightlyBaseVersion") as? String ?? ""
        return base.isEmpty ? currentVersion : base
    }

    /// 替换应用本体时需不需要管理员权限。
    ///
    /// 判据是「目标目录当前用户能不能写」：~/Applications 与开发期 build 目录
    /// 能写（直接换），/Applications 一般不能（要一次管理员授权）。
    var installNeedsAdministrator: Bool {
        UpdateFlow.installMethod(
            targetDirectoryWritable: FileManager.default.isWritableFile(atPath: targetDirectory)
        ) == .elevated
    }

    /// 应用本体所在目录（替换时的目标）。
    private var targetDirectory: String {
        Bundle.main.bundleURL.deletingLastPathComponent().path
    }

    private init() {
        automaticallyChecks = UserDefaults.standard.object(forKey: Self.autoCheckKey) as? Bool ?? true
        asksBeforeInstalling = UserDefaults.standard.object(forKey: Self.askKey) as? Bool ?? true
        if let raw = UserDefaults.standard.string(forKey: Self.channelKey),
           let stored = UpdateChannel(rawValue: raw) {
            updateChannel = stored
        } else {
            let legacySkip = UserDefaults.standard.object(forKey: Self.skipPrereleaseKey) as? Bool ?? true
            updateChannel = UpdateChannel.migrated(skipPrerelease: legacySkip)
        }
        lastUpdateOutcome = Self.loadLastOutcome()
    }

    // MARK: - 检查

    /// 启动后的自动检查入口。超过间隔才真的发请求。
    func autoCheckIfDue() async {
        guard automaticallyChecks else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > checkInterval else { return }
        // 标记这是「自动触发」的一次调用。
        await checkForUpdates(automaticallyInstall: true)
    }

    /// 检查是否有新版本可用。发现新版本只设置 `.available`（侧边栏红点），
    /// 不自动下载；用户点「下载更新」后才调用 `downloadAvailableUpdate()`。
    ///
    /// - Parameters:
    ///   - automaticallyInstall: 这一次调用是不是**自动触发**的
    ///     （自动检查 = true，界面上手点「立即检查」= false）。
    ///     它只影响日志措辞与重试行为，**不决定要不要直接装** ——
    ///     装不装由「安装前先询问」这个开关决定：用户的显式选择优先于调用方。
    ///   - isRetry: 是不是退避重试的递归调用。只有全新一轮检查才重置退避计数；
    ///     重试沿用上一轮累计的次数，才能真正走到 5s / 30s / 5min 的后两级。
    func checkForUpdates(automaticallyInstall: Bool = false, isRetry: Bool = false) async {
        guard !phase.isBusy else { return }
        phase = .checking
        if !isRetry { retryCount = 0 }

        if updateChannel == .nightly {
            await checkNightly(automaticallyInstall: automaticallyInstall)
            return
        }

        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

        let release: ReleaseInfo
        do {
            release = try await fetchLatestRelease(
                includePrerelease: updateChannel == .prerelease
            )
        } catch let error as UpdateError {
            await handleFailure(error, prefix: "检查更新失败",
                               automaticallyInstall: automaticallyInstall)
            return
        } catch {
            phase = .failed(error.localizedDescription)
            updateLog("检查更新失败：\(error.localizedDescription)")
            return
        }

        // 正在跑 nightly 时，bundle 里的版本号是 N20261231_4 这种 nightly 写法，
        // 不能和 1.18.2 直接比。拿构建时的基准版本（DSNightlyBaseVersion）去比：
        // 正式版高于基准照常升级，等于基准也允许（从当天的 nightly 回到同版本正式版），
        // 低于基准不降级。
        let action: UpdateFlow.Action
        if UpdateNightly.parse(currentVersion) != nil {
            action = UpdateFlow.action(afterNightlyCheck: nightlyBaseVersion,
                                       releaseVersion: release.version)
        } else {
            // 版本判断全压在 isUpgrade 上：它只在「严格更新」时返回 true，
            // 版本号解析不了时返回 false。这样即使 GitHub 那边 tag 写错了，
            // 也只会「不更新」，不会陷入反复安装。
            action = UpdateFlow.action(afterCheck: currentVersion,
                                       releaseVersion: release.version)
        }

        switch action {
        case .none:
            pendingRelease = nil
            let note = SemanticVersion.parse(release.version) == nil
                ? "最新 Release 的版本号「\(release.version)」无法解析，已忽略"
                : "已是最新版本（\(currentVersionDisplay)）"
            phase = .upToDate(current: currentVersionDisplay)
            updateLog(note)
            retryCount = 0  // 「无更新」也是成功路径，重置退避计数
            return
        case .available(let version):
            pendingRelease = release
            phase = .available(version: version)
            retryCount = 0
            updateLog("\(automaticallyInstall ? "自动检查" : "手动检查")："
                    + "发现新版本 \(version)（当前 \(currentVersionDisplay)），"
                    + "在左侧「更新」显示红点，等待手动下载")
            return
        case .awaitConfirmation, .install:
            return  // 走不到：这两个分支只在校验之后才出现
        }
    }

    /// 用户点「下载更新」之后才真正下载并校验新版本。
    func downloadAvailableUpdate() async {
        guard !phase.isBusy, let release = pendingRelease else { return }
        do {
            try await downloadAndPrepare(release)
        } catch let error as UpdateError {
            phase = .failed(error.errorDescription ?? "未知错误")
            updateLog("下载更新失败：\(error.errorDescription ?? "未知错误")")
        } catch {
            phase = .failed(error.localizedDescription)
            updateLog("下载更新失败：\(error.localizedDescription)")
        }
    }

    /// nightly 渠道：取 main 分支最近一次成功的 release.yml 构建，
    /// 按 `NYYYYMMDD_序号` 版本号判断是否要装。
    /// 已安装的版本直接读 bundle 的 CFBundleShortVersionString（nightly 构建注入的
    /// 就是分配好的 nightly 版本号）；不是 nightly 写法时视为需要装最新一次。
    private func checkNightly(automaticallyInstall: Bool) async {
        let run: NightlyRunInfo
        do {
            run = try await fetchLatestNightlyRun()
        } catch let error as UpdateError {
            await handleFailure(error, prefix: "检查 nightly 失败",
                               automaticallyInstall: automaticallyInstall)
            return
        } catch {
            phase = .failed(error.localizedDescription)
            updateLog("检查 nightly 失败：\(error.localizedDescription)")
            return
        }

        let latest: String
        do {
            latest = try await fetchNightlyVersion(for: run)
        } catch let error as UpdateError {
            await handleFailure(error, prefix: "检查 nightly 失败",
                               automaticallyInstall: automaticallyInstall)
            return
        } catch {
            phase = .failed(error.localizedDescription)
            updateLog("检查 nightly 失败：\(error.localizedDescription)")
            return
        }

        UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)

        let display = UpdateNightly.displayVersion(latest, shortSHA: String(run.headSHA.prefix(7)))
        guard UpdateNightly.isNewer(version: latest, installed: currentVersion) else {
            pendingRelease = nil
            phase = .upToDate(current: UpdateNightly.displayVersion(latest))
            updateLog("nightly 已是最新（\(display)）")
            retryCount = 0
            return
        }

        let release = ReleaseInfo(version: display,
                                  downloadURL: UpdateNightly.downloadURL(runID: run.id),
                                  fallbackDownloadURL: UpdateNightly.fallbackDownloadURL(),
                                  checksumURL: nil,
                                  isNightly: true,
                                  nightlyVersion: latest)
        pendingRelease = release
        phase = .available(version: display)
        retryCount = 0
        updateLog("\(automaticallyInstall ? "自动检查" : "手动检查")："
                + "发现 \(display)，在左侧「更新」显示红点，等待手动下载")
    }

    /// 失败处理：可重试的按指数退避重试，不可重试的就如实说。
    private func handleFailure(_ error: UpdateError, prefix: String,
                               automaticallyInstall: Bool) async {
        if error.isRetryable, retryCount < Self.retryDelays.count {
            let delay = Self.retryDelays[retryCount]
            retryCount += 1
            let detail = error.errorDescription ?? "未知"
            phase = .failed("\(detail)（\(Int(delay))s 后重试）")
            updateLog("\(prefix)：\(detail)。\(Int(delay))s 后自动重试。")
            Task {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                await checkForUpdates(automaticallyInstall: automaticallyInstall, isRetry: true)
            }
        } else {
            phase = .failed(error.errorDescription ?? "未知错误")
            updateLog("\(prefix)：\(error.errorDescription ?? "未知错误")")
        }
    }

    // MARK: - 下载与校验

    /// 拉取最新发布信息 + zip + sha256（顺序执行；sha256 用来校验）。
    ///
    /// 校验顺序一步都不放宽：摘要对不上、bundle id 不对、版本号对不上、
    /// 签名不过 —— 任何一条不满足都直接抛错，**绝不安装**。
    /// 失败会抛给调用方，由调用方决定是退避重试还是如实报给用户。
    private func downloadAndPrepare(_ release: ReleaseInfo) async throws {
        phase = .downloading(version: release.version, progress: 0)

        // 每次更新都用全新的临时目录，避免上一次的残留被误当成新包。
        let work = NSTemporaryDirectory() + "DeepSleepUpdate-\(UUID().uuidString)"
        do {
            try FileManager.default.createDirectory(
                atPath: work, withIntermediateDirectories: true)

            // 1) 下载 zip（带进度）；nightly 主地址失败时换备用地址再试一次
            let progressHandler: (Double) -> Void = { [weak self] progress in
                guard let self else { return }
                Task { @MainActor in
                    self.applyDownloadProgress(progress, version: release.version)
                }
            }
            let zipData: Data
            do {
                zipData = try await fetch(release.downloadURL, onProgress: progressHandler)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw error
            } catch {
                guard let fallback = release.fallbackDownloadURL else { throw error }
                let reason = (error as? UpdateError)?.errorDescription ?? error.localizedDescription
                updateLog("nightly 主下载地址失败（\(reason)），改用备用地址")
                zipData = try await fetch(fallback, onProgress: progressHandler)
            }
            guard zipData.count > 0 else { throw UpdateError.emptyDownload }
            let zipPath = work + "/\(release.isNightly ? "artifact.zip" : Self.assetName)"
            try zipData.write(to: URL(fileURLWithPath: zipPath))

            // 下载完了，接下来是校验。单独一个阶段，用户能看出卡在哪一步。
            phase = .verifying(version: release.version)

            // 2) 若 Release 提供 sha256，先比对摘要（nightly 的摘要在内层 zip 旁边）
            var appArchivePath = zipPath
            if release.isNightly {
                // nightly.link 下载到的是 GitHub Actions 的 artifact 压缩包，
                // 里面才是 DeepSleep.zip 与 DeepSleep.zip.sha256。
                let outer = work + "/nightly-outer"
                try run("/usr/bin/ditto", ["-x", "-k", zipPath, outer])
                guard let innerZip = findFile(named: Self.assetName, in: outer) else {
                    throw UpdateError.noAppInArchive
                }
                appArchivePath = innerZip
                if let checksumFile = findFile(named: Self.checksumAssetName, in: outer) {
                    let checksumText = (try? String(contentsOfFile: checksumFile, encoding: .utf8)) ?? ""
                    let expected = checksumText
                        .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                        .first.map(String.init)?.lowercased() ?? ""
                    guard expected.count == 64 else { throw UpdateError.badChecksumFile }
                    guard let zipBytes = FileManager.default.contents(atPath: innerZip) else {
                        throw UpdateError.emptyDownload
                    }
                    let actual = SHA256.hash(data: zipBytes)
                        .map { String(format: "%02x", $0) }.joined()
                    guard actual == expected else { throw UpdateError.checksumMismatch }
                    updateLog("nightly 下载包 SHA-256 校验通过")
                }
            } else if let checksumURL = release.checksumURL {
                let checksumText = String(
                    data: try await fetch(checksumURL), encoding: .utf8) ?? ""
                let expected = checksumText
                    .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                    .first.map(String.init)?.lowercased() ?? ""
                guard expected.count == 64 else { throw UpdateError.badChecksumFile }
                guard let zipBytes = FileManager.default.contents(atPath: zipPath) else {
                    throw UpdateError.emptyDownload
                }
                let actual = SHA256.hash(data: zipBytes)
                    .map { String(format: "%02x", $0) }.joined()
                guard actual == expected else { throw UpdateError.checksumMismatch }
                updateLog("下载包 SHA-256 校验通过")
            }

            // 3) 解压（ditto 会保留签名与权限，unzip 有时会破坏它们）
            let extractDirectory = work + "/extracted"
            try run("/usr/bin/ditto", ["-x", "-k", appArchivePath, extractDirectory])

            guard let appPath = findApp(in: extractDirectory) else {
                throw UpdateError.noAppInArchive
            }

            // 4) bundle id 必须对
            guard let bundle = Bundle(path: appPath),
                  bundle.bundleIdentifier == Self.expectedBundleID else {
                throw UpdateError.wrongBundleIdentifier
            }

            // 5) 版本号必须与预期的版本一致 —— 防止下到的包与声称的不是一回事。
            //    stable/prerelease 比 Release tag；nightly 比分配好的 nightly 版本号
            //    （`NYYYYMMDD_序号`，两边都按解析后的日期 + 序号比）。
            let archiveVersion = bundle.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
            if release.isNightly {
                let expected = release.nightlyVersion ?? release.version
                guard let got = UpdateNightly.parse(archiveVersion),
                      let want = UpdateNightly.parse(expected), got == want else {
                    throw UpdateError.versionMismatch(archive: archiveVersion, release: expected)
                }
            } else {
                guard SemanticVersion.compare(archiveVersion, release.version) == 0 else {
                    throw UpdateError.versionMismatch(archive: archiveVersion, release: release.version)
                }
            }

            // 6) 签名结构校验（ad-hoc 签名也能过，主要用于发现损坏的包）
            try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", appPath])

            // 7) 清掉互联网下载标记，否则每次重启都会弹「来自互联网」提示
            try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", appPath])

            prepared = (version: release.version, appPath: appPath, workDirectory: work)
            pendingRelease = nil
            phase = .ready(version: release.version)
            updateLog("\(release.version) 已下载并校验通过")

            // 装不装由「安装前先询问」决定：
            //   开着 → 停在 .ready，等用户点「立即更新并重启」；
            //   关着 → 校验通过就直接装，并重启。
            switch UpdateFlow.action(afterVerification: release.version,
                                     asksBeforeInstalling: asksBeforeInstalling) {
            case .install:
                updateLog("「安装前先询问」已关闭，直接安装 \(release.version)")
                await installAndRelaunch()
            case .awaitConfirmation:
                updateLog("等你确认后安装 \(release.version)")
            case .none, .available:
                break
            }
        } catch {
            try? FileManager.default.removeItem(atPath: work)
            prepared = nil
            throw error
        }
    }

    /// 实际写回下载进度：只在 phase 仍是同一版本的 downloading 时生效。
    private func applyDownloadProgress(_ progress: Double, version: String) {
        var isDownloading = false
        var downloadingVersion: String?
        if case .downloading(let current, _) = phase {
            isDownloading = true
            downloadingVersion = current
        }
        guard let accepted = UpdateFlow.acceptedDownloadProgress(
            isDownloading: isDownloading,
            downloadingVersion: downloadingVersion,
            incomingVersion: version,
            progress: progress
        ) else { return }
        phase = .downloading(version: version, progress: accepted)
    }

    func discardPreparedUpdate() {
        if let prepared {
            try? FileManager.default.removeItem(atPath: prepared.workDirectory)
        }
        prepared = nil
        phase = .idle
    }

    // MARK: - 安装

    /// 替换应用本体，然后退出自己。
    ///
    /// 更新器等本进程真的退出后才动手 —— 直接用 `mv` 覆盖正在运行的
    /// .app 会让进程读到已释放的 inode，行为不可预期。
    ///
    /// 两条路：
    ///   · 目标目录当前用户可写（~/Applications、开发期 build 目录）→ 直接跑脚本；
    ///   · 目标目录不可写（典型是 /Applications）→ 用 osascript 请求**一次性**
    ///     管理员授权，让脚本以 root 身份跑。
    ///
    /// 为什么不走特权助手：助手那条命令要改 `DeepSleepHelper/main.swift`，
    /// 而助手不一定装了（用户可能没启用「完全控制」）。osascript 这条路
    /// 不依赖任何前置条件，装不装助手都能用。
    func installAndRelaunch() async {
        guard let prepared else { return }

        let targetPath = Bundle.main.bundleURL.path
        let writable = FileManager.default.isWritableFile(atPath: targetDirectory)
        let method = UpdateFlow.installMethod(targetDirectoryWritable: writable)

        let resultPath = Self.resultFilePath()
        // 上一轮的结果不能被当成本轮的结果：先清掉。
        // 目录是用户自己的，所以即使用 root 写的文件也删得掉。
        try? FileManager.default.removeItem(atPath: resultPath)

        let script = Self.updaterScript(
            target: targetPath,
            source: prepared.appPath,
            workDirectory: prepared.workDirectory,
            pid: getpid(),
            resultPath: resultPath,
            version: prepared.version)
        let scriptPath = prepared.workDirectory + "/updater.sh"

        do {
            try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: scriptPath)
        } catch {
            phase = .installFailed(version: prepared.version,
                                   reason: "无法写入更新器：\(error.localizedDescription)")
            return
        }

        // 重开由用户身份的看门狗负责（原因见 UpdateFlow.relaunchWatcherScript）。
        // 必须在更新器之前派生好：更新器等本进程退出，退出之后再派生怕来不及。
        // 派生失败不拦安装 —— 装还是要装，只是要如实告诉用户这次得手动打开。
        if !Self.startRelaunchWatcher(target: targetPath, resultPath: resultPath) {
            updateLog("没能安排自动重新打开：这次装完后请手动打开 Deep Sleep")
        }

        switch method {
        case .direct:
            phase = .installing(version: prepared.version)
            updateLog("正在安装 \(prepared.version)（目标目录可写，不需要管理员权限）")
            guard launchInstaller(scriptPath) else {
                phase = .installFailed(version: prepared.version,
                                       reason: "无法启动更新器")
                return
            }
            markInstallPending()
            announceRelaunch(prepared.version)
            terminateSoon()

        case .elevated:
            // 目标目录不可写 —— 明说需要管理员权限，再去要这个授权。
            phase = .awaitingAuthorization(version: prepared.version)
            updateLog("目标目录 \(targetDirectory) 当前用户不可写，"
                    + "安装 \(prepared.version) 需要管理员权限")
            do {
                try await Self.runInstallerWithAdministratorPrivileges(scriptPath: scriptPath)
            } catch {
                // 授权被拒或失败：应用不动，继续跑，告诉用户为什么。
                let reason = error.localizedDescription
                phase = .installFailed(version: prepared.version, reason: reason)
                updateLog("安装没有开始：\(reason)")
                return
            }
            markInstallPending()
            announceRelaunch(prepared.version)
            terminateSoon()
        }
    }

    /// 告诉用户「马上会退出并自己回来」。
    ///
    /// 以前这一步是**无声的**：点完「立即更新并重启」，界面停在「正在安装」，
    /// 然后应用就没了。用户看到的是「应用自己关掉了」，不知道是更新装完了，
    /// 还是崩了，还是要去手动打开 —— 只能自己再点一次图标。
    ///
    /// 现在明确说清三件事：正在装哪一版、马上要退出、退出后会自动回来。
    /// 横幅放在最上面（关掉所有窗口后仍然能看到），状态词也一并更新。
    private func announceRelaunch(_ version: String) {
        phase = .relaunching(version: version)
        updateLog("\(version) 即将装好，Deep Sleep 会退出并自动重新打开")
        SleepController.shared.banner = Banner(
            level: .info,
            text: L10n.f("{0} 即将装好，Deep Sleep 会退出并自动重新打开", version))
    }

    /// 启动更新器脚本，并让它活过我们自己的退出。
    ///
    /// 用 `nohup … &` 把它甩到后台：脚本要等本进程退出才动手，
    /// 如果它是我们的子进程，我们退出时它得还在。
    private func launchInstaller(_ scriptPath: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c",
            "/usr/bin/nohup /bin/sh \(UpdateFlow.shellQuoted(scriptPath)) >/dev/null 2>&1 &"]
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }

    /// 用 osascript 请求一次性管理员授权，把更新器脚本以 root 身份跑起来。
    ///
    /// 脚本必须**后台**跑：osascript 会等命令结束，而脚本要等本进程退出才
    /// 动手 —— 前台跑就是互相等，死锁。
    private static func runInstallerWithAdministratorPrivileges(scriptPath: String) async throws {
        let command = "/usr/bin/nohup /bin/sh \(UpdateFlow.shellQuoted(scriptPath))"
            + " >/dev/null 2>&1 &"

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                // AppleScript 字符串内的反斜杠与双引号需要转义。
                let escaped = command
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let appleScript = "do shell script \"\(escaped)\" with administrator privileges"

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", appleScript]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: UpdateError.commandFailed(
                        "无法请求管理员授权：\(error.localizedDescription)"))
                    return
                }

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if process.terminationStatus == 0 {
                    continuation.resume()
                } else if output.contains("-128")
                            || output.localizedCaseInsensitiveContains("User canceled") {
                    continuation.resume(throwing: UpdateError.commandFailed(
                        "已取消管理员授权，没有改动任何文件"))
                } else {
                    continuation.resume(throwing: UpdateError.commandFailed(
                        "管理员授权失败："
                        + (output.isEmpty ? "退出码 \(process.terminationStatus)" : output)))
                }
            }
        }
    }

    /// 记下「这一轮真的动过手」。
    ///
    /// 应用退出前读不到结果没关系 —— 下次启动时看到这个标记，就去读结果文件，
    /// 那一行才是「上一次更新到底成没成」的答案。
    private func markInstallPending() {
        UserDefaults.standard.set(true, forKey: Self.pendingInstallKey)
    }

    /// 给日志与 banner 一点落盘时间，然后退出。更新器会负责重启。
    private func terminateSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            NSApp.terminate(nil)
        }
    }

    // MARK: - 上一次安装结果

    /// 结果文件的位置。
    ///
    /// 放在用户自己的 Application Support 下，而不是临时目录 —— 临时目录会被
    /// 更新器脚本清掉，而且结果要活过一次重启。
    /// 目录由应用（普通用户身份）先建好，这样 root 写出来的文件也在
    /// 用户自己的目录里，用户读得到、也删得掉。
    static func resultFilePath() -> String {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DeepSleep",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: base,
                                                 withIntermediateDirectories: true)
        return base.appendingPathComponent("update-result.txt").path
    }

    /// 读上一次安装的结果。
    ///
    /// 顺序很重要：先看有没有「正在安装」的标记 ——
    ///   · 有标记：说明上一轮我们真的动过手，结果文件才是那一轮的权威答案；
    ///     读不到就如实说「不知道」，不猜。
    ///   · 没标记：说明没有正在进行的安装，读缓存（跨重启保留）即可。
    private static func loadLastOutcome() -> UpdateFlow.LastOutcome {
        let pending = UserDefaults.standard.bool(forKey: pendingInstallKey)
        let cached = UserDefaults.standard.string(forKey: lastResultKey) ?? ""

        if pending {
            // 上一轮我们真的动过手 —— 顺手把「没能自动重开」的原因读出来，
            // 只提示一次。没有这一步，重开失败的表现就只有「应用没回来」。
            consumeRelaunchError()
            let text = (try? String(contentsOfFile: resultFilePath(),
                                    encoding: .utf8)) ?? ""
            UserDefaults.standard.set(false, forKey: pendingInstallKey)
            if let result = UpdateFlow.InstallResult.parse(text) {
                UserDefaults.standard.set(text, forKey: lastResultKey)
                return UpdateFlow.LastOutcome(result)
            }
            // 没拿到结果：如实说「没成」，但别编一个原因出来。
            return .failure(version: nil, message: L10n.t("安装没有完成，也没有留下结果"))
        }

        if let result = UpdateFlow.InstallResult.parse(cached) {
            return UpdateFlow.LastOutcome(result)
        }
        return .never
    }

    /// 生成更新器脚本。
    ///
    /// 做成静态方法是为了让 `--update-script` 能在不执行任何东西的前提下把它
    /// 打印出来：替换正在运行的应用是本项目第二危险的动作，执行前应该能一眼看完。
    /// 脚本本体放在 `UpdateFlow` 里 —— 那里不依赖 AppKit，可以被测试直接断言。
    static func updaterScript(target: String, source: String,
                              workDirectory: String, pid: Int32,
                              resultPath: String = "",
                              version: String = "") -> String {
        UpdateFlow.updaterScript(target: target, source: source,
                                 workDirectory: workDirectory, pid: pid,
                                 resultPath: resultPath, version: version)
    }

    /// 派生重开看门狗：等本进程退出、等替换完成，再以**当前用户身份**打开应用。
    ///
    /// 为什么不交给更新器脚本自己做：那个脚本在 /Applications 场景下是
    /// osascript 提权跑的 root 进程，`open` 落不到用户会话里 —— 套
    /// `launchctl asuser` 也不行，实测系统日志里只有一句
    /// 「Asking CSUI to launch 0 items」。这里的流程是普通用户的进程，
    /// `open` 直接生效。
    ///
    /// 脚本放临时目录而不是更新器的工作目录：更新器成功后会把工作目录
    /// `rm -rf` 掉，没必要让看门狗踩这个。
    static func startRelaunchWatcher(target: String, resultPath: String) -> Bool {
        let watcherPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepsleep-relaunch-\(getpid()).sh").path
        let script = UpdateFlow.relaunchWatcherScript(
            pid: getpid(),
            resultPath: resultPath,
            relaunchLogPath: relaunchLogPath(),
            target: target)
        do {
            try script.write(toFile: watcherPath, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700],
                                                  ofItemAtPath: watcherPath)
        } catch {
            return false
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c",
            "/usr/bin/nohup /bin/sh \(UpdateFlow.shellQuoted(watcherPath)) >/dev/null 2>&1 &"]
        do {
            try process.run()
            // sh -c 把看门狗丢到后台后立刻返回；等它退出再继续，
            // 是为了确保我们这边 terminate 的时候看门狗已经脱离父子关系。
            process.waitUntilExit()
            return true
        } catch {
            return false
        }
    }

    /// 看门狗打不开应用时写原因的地方。
    ///
    /// 放在用户自己的 Application Support 下：那个目录由应用（普通用户）
    /// 建好，看门狗也是普通用户身份，写得进去。
    static func relaunchLogPath() -> String {
        let base = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/DeepSleep",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: base,
                                                 withIntermediateDirectories: true)
        return base.appendingPathComponent("relaunch-error.txt").path
    }

    /// 上一次更新「没能自动重开」的原因。读一次就删，只提示一次。
    static func consumeRelaunchError() {
        let path = relaunchLogPath()
        guard let text = try? String(contentsOfFile: path, encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        try? FileManager.default.removeItem(atPath: path)
        SleepController.shared.appendLog(
            text.trimmingCharacters(in: .whitespacesAndNewlines), isError: true)
    }

    // MARK: - 网络

    private struct ReleaseInfo {
        let version: String
        let downloadURL: URL
        var fallbackDownloadURL: URL? = nil
        let checksumURL: URL?
        var isNightly: Bool = false
        /// nightly 的规范版本号（`NYYYYMMDD_序号`），用于校验下载包与比较。
        var nightlyVersion: String? = nil
    }

    /// main 分支上某一次 release.yml 工作流运行（只取 nightly 判断需要的字段）。
    private struct NightlyRunInfo {
        let id: Int
        let runNumber: Int
        let headSHA: String
        let createdAt: String
    }

    private struct GitHubWorkflowRuns: Decodable {
        struct Run: Decodable {
            let id: Int
            let runNumber: Int
            let headSHA: String
            let createdAt: String
            enum CodingKeys: String, CodingKey {
                case id
                case runNumber = "run_number"
                case headSHA = "head_sha"
                case createdAt = "created_at"
            }
        }
        let workflowRuns: [Run]
        enum CodingKeys: String, CodingKey {
            case workflowRuns = "workflow_runs"
        }
    }

    /// GitHub 上的一条 release。
    /// 注意它没有 `latest` 的含义 —— 我们是把列表拉回来自己挑的。
    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }
        let tagName: String
        let assets: [Asset]
        /// 草稿状态的 release 只有仓库维护者能看到，绝不该装给用户。
        let draft: Bool
        /// 预发布版本。**保留它** —— 本仓库的发布习惯就是标 Pre-release。
        let prerelease: Bool

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case assets
            case draft
            case prerelease
        }
    }

    /// 拉取可用 Release 里版本最高的那一个。
    ///
    /// **不用 `/releases/latest`**：那个接口不返回预发布版本。本仓库的发布习惯
    /// 就是标 Pre-release，用它的结果是明明有 Release 却永远 404 —— 曾经就
    /// 因为这个接口少考虑了一层，把「有 Release 但都是预发布」误判成了「没有 Release」。
    ///
    /// 改为列出最近若干条，丢掉草稿（未发布的东西不该自动装给用户），
    /// 保留预发布（默认行为），再用版本号比较取最高的那条。
    /// `skipPrerelease=true` 时进一步丢掉预发布，只装正式版。
    private func fetchLatestRelease(includePrerelease: Bool) async throws -> ReleaseInfo {
        let url = URL(string:
            "https://api.github.com/repos/\(Self.owner)/\(Self.repo)/releases?per_page=30")!
        let data = try await fetch(url)

        let releases: [GitHubRelease]
        do {
            releases = try JSONDecoder().decode([GitHubRelease].self, from: data)
        } catch {
            throw UpdateError.malformedRelease
        }

        // 版本号解析不出来的条目直接跳过：判断不了就不让它参与比较，
        // 而不是硬塞一个「版本 0」或「版本无限大」进去。
        let candidates = releases
            .filter { !$0.draft }
            .filter { includePrerelease || !$0.prerelease }
            .filter { SemanticVersion.parse($0.tagName) != nil }

        guard let release = candidates.max(by: { lhs, rhs in
            (SemanticVersion.compare(lhs.tagName, rhs.tagName) ?? 0) < 0
        }) else {
            throw UpdateError.noUsableRelease
        }

        guard let asset = release.assets.first(where: { $0.name == Self.assetName }),
              let downloadURL = URL(string: asset.browserDownloadURL) else {
            throw UpdateError.missingAsset(Self.assetName)
        }
        let checksumURL = release.assets
            .first { $0.name == Self.checksumAssetName }
            .flatMap { URL(string: $0.browserDownloadURL) }

        return ReleaseInfo(version: release.tagName,
                           downloadURL: downloadURL,
                           checksumURL: checksumURL)
    }

    /// 最新一次 main 分支上成功的 release.yml 运行。
    private func fetchLatestNightlyRun() async throws -> NightlyRunInfo {
        guard let url = URL(string: UpdateNightly.runsURLString()) else {
            throw UpdateError.network("nightly 地址无效")
        }
        let data = try await fetch(url)
        let decoded: GitHubWorkflowRuns
        do {
            decoded = try JSONDecoder().decode(GitHubWorkflowRuns.self, from: data)
        } catch {
            throw UpdateError.malformedRelease
        }
        guard let run = decoded.workflowRuns.first(where: { $0.runNumber > 0 }) else {
            throw UpdateError.noUsableRelease
        }
        return NightlyRunInfo(id: run.id, runNumber: run.runNumber,
                              headSHA: run.headSHA, createdAt: run.createdAt)
    }

    /// 给一次运行算 nightly 版本号：运行创建时间（UTC）的日期 + 当天 main push 运行的序号。
    private func fetchNightlyVersion(for run: NightlyRunInfo) async throws -> String {
        guard let day = UpdateNightly.utcDate(fromCreatedAt: run.createdAt) else {
            throw UpdateError.malformedRelease
        }
        guard let url = URL(string: UpdateNightly.runsForDayURLString(utcDate: day.iso)) else {
            throw UpdateError.network("nightly 地址无效")
        }
        let data = try await fetch(url)
        let decoded: GitHubWorkflowRuns
        do {
            decoded = try JSONDecoder().decode(GitHubWorkflowRuns.self, from: data)
        } catch {
            throw UpdateError.malformedRelease
        }
        let ids = decoded.workflowRuns.map(\.id)
        guard let version = UpdateNightly.version(runID: run.id, utcDayKey: day.compact,
                                                 sameDayRunIDs: ids) else {
            throw UpdateError.malformedRelease
        }
        return version
    }

    /// 在目录树里按文件名找第一个匹配的文件（nightly artifact 解包后找内层 zip / sha）。
    private func findFile(named name: String, in directory: String) -> String? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: directory) else { return nil }
        for case let relative as String in enumerator {
            if (relative as NSString).lastPathComponent == name {
                return directory + "/" + relative
            }
        }
        return nil
    }

    private func fetch(_ url: URL) async throws -> Data {
        try await fetch(url, onProgress: { _ in })
    }

    /// 带进度的下载：经典 URLSessionDownloadTask + delegate，而不是 AsyncBytes。
    ///
    /// 之前用 AsyncBytes 逐字节循环，10 MB 的 nightly 包要跑几分钟；
    /// macOS 27 的 async `download(for:delegate:)` 又不回调进度代理方法，
    /// 所以这里自己用 delegate 桥接成 async，进度和临时文件都靠系统下载任务。
    private func fetch(_ url: URL, onProgress: @escaping (Double) -> Void) async throws -> Data {
        var request = URLRequest(url: url)
        // GitHub API / 资产下载都要求带 User-Agent。
        request.setValue("DeepSleep", forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        if url.path.hasPrefix("/repos/") {
            // API 请求保持短超时；资产下载用更长超时。
            request.timeoutInterval = 60
        } else {
            request.timeoutInterval = 5 * 60
        }

        let download = UpdateDownloadTask(request: request, onProgress: onProgress)
        let data = try await download.start()
        onProgress(1.0)
        return data
    }

    // MARK: - 辅助

    private func findApp(in directory: String) -> String? {
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
            return nil
        }
        // 优先取名字正确的那一个，其余 .app 兜底。
        if entries.contains("Deep Sleep.app") { return directory + "/Deep Sleep.app" }
        return entries.first { $0.hasSuffix(".app") }.map { directory + "/" + $0 }
    }

    private func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let text = String(data: output, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw UpdateError.commandFailed(
                "\((executable as NSString).lastPathComponent)：\(text.isEmpty ? "退出码 \(process.terminationStatus)" : text)")
        }
    }

    private func updateLog(_ text: String) {
        SleepController.shared.appendLog(text)
    }

    enum UpdateError: LocalizedError {
        case malformedRelease
        /// 列出了 Release，但没有一条能用于自动更新（全是草稿，或版本号解析不了）。
        case noUsableRelease
        case missingAsset(String)
        case emptyDownload
        case badChecksumFile
        case checksumMismatch
        case noAppInArchive
        case wrongBundleIdentifier
        case versionMismatch(archive: String, release: String)
        case commandFailed(String)
        case network(String)

        var errorDescription: String? {
            switch self {
            case .malformedRelease:
                return L10n.t("Release 信息无法解析")
            case .noUsableRelease:
                return L10n.t("没有可用于自动更新的 Release（都是草稿，或版本号无法解析）")
            case .missingAsset(let name):
                return L10n.f("该 Release 里没有 {0}", name)
            case .emptyDownload:
                return L10n.t("下载到的文件是空的")
            case .badChecksumFile:
                return L10n.t("校验和文件格式不对")
            case .checksumMismatch:
                return L10n.t("SHA-256 校验不通过，已放弃安装")
            case .noAppInArchive:
                return L10n.t("压缩包里没有找到 .app")
            case .wrongBundleIdentifier:
                return L10n.t("压缩包里的应用不是 Deep Sleep")
            case .versionMismatch(let archive, let release):
                return L10n.f("压缩包版本（{0}）与 Release 声称的（{1}）不一致", archive, release)
            case .commandFailed(let detail):
                return detail
            case .network(let detail):
                return L10n.f("网络错误：{0}", detail)
            }
        }

        /// 「临时性」错误：网络抖动、5xx 等。按 retryDelays 退避重试。
        /// 「永久性」错误（checksum mismatch / wrongBundleID）不重试。
        var isRetryable: Bool {
            switch self {
            case .network: return true
            case .emptyDownload: return true
            case .malformedRelease: return true   // GitHub 临时返回脏数据也算
            default: return false
            }
        }
    }
}

/// 一次下载任务：用经典 URLSessionDownloadTask 加 delegate 接收进度，
/// 再用 continuation 桥接成 async/await。
/// 不直接用 async `download(for:delegate:)`：该 API 不回调进度代理方法，
/// 下载期间界面收不到任何百分比。
private final class UpdateDownloadTask: NSObject,
                                       URLSessionDownloadDelegate,
                                       @unchecked Sendable {
    private let onProgress: (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var finished = false

    init(request: URLRequest, onProgress: @escaping (Double) -> Void) {
        self.onProgress = onProgress
        super.init()
        let configuration = URLSessionConfiguration.default
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration,
                                 delegate: self,
                                 delegateQueue: nil)
        self.session = session
        self.task = session.downloadTask(with: request)
    }

    func start() async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if finished {
                    lock.unlock()
                    continuation.resume(throwing: URLError(.cancelled))
                    return
                }
                self.continuation = continuation
                let task = self.task
                lock.unlock()
                task?.resume()
            }
        } onCancel: { [weak self] in
            self?.task?.cancel()
        }
    }

    private func finish(_ result: Result<Data, Error>) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        let session = self.session
        self.session = nil
        lock.unlock()
        session?.finishTasksAndInvalidate()
        continuation?.resume(with: result)
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(_ session: URLSession,
                    downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard let http = downloadTask.response as? HTTPURLResponse else {
            finish(.failure(UpdateManager.UpdateError.network("没有收到 HTTP 响应")))
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            finish(.failure(UpdateManager.UpdateError.network("HTTP \(http.statusCode)")))
            return
        }
        do {
            let data = try Data(contentsOf: location)
            finish(.success(data))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession,
                    task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if let error {
            finish(.failure(error))
        } else {
            // 正常完成时 didFinishDownloadingTo 已经交出数据；走到这里说明响应没有产出文件。
            finish(.failure(UpdateManager.UpdateError.emptyDownload))
        }
    }
}
