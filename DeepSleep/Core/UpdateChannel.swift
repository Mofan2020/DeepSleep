//
//  UpdateChannel.swift
//  Deep Sleep
//
//  更新渠道：正式版 / 预发布 / 每日构建（nightly）。
//  纯逻辑（不依赖 AppKit / 网络），供 UpdateManager 与回归测试共同使用。
//
//  三种渠道的来源：
//    · stable      —— GitHub Release 列表里版本号最高、非草稿、非 Pre-release 的那条；
//    · prerelease  —— 同上但包括 Pre-release；
//    · nightly     —— main 分支最近一次成功的 release.yml 工作流构建产物，
//                     经 nightly.link 下载（GitHub artifact 需要登录，nightly.link 不用）。
//
//  nightly 版本号规则（UTC）：`vNYYYYMMDD_X`，例如 `vN20261231_4` 是 2026-12-31
//  当天第 4 个 nightly 构建。稳定版与预发布版用 `vX.Y.Z`。
//

import Foundation

public enum UpdateChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case stable
    case prerelease
    case nightly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .stable:     return L10n.t("正式版")
        case .prerelease: return L10n.t("预发布")
        case .nightly:    return L10n.t("每日构建")
        }
    }

    public var detail: String {
        switch self {
        case .stable:
            return L10n.t("只安装正式 Release，跳过 Pre-release。")
        case .prerelease:
            return L10n.t("包括 Pre-release，取不是草稿且版本号最高的那条 Release。")
        case .nightly:
            return L10n.t("取 main 分支最近一次构建成功的 GitHub Actions 产物，可能领先于最新 Release，也可能包含尚未完成的功能。")
        }
    }

    /// 旧版「只装正式版（跳过预发布）」布尔开关迁移到渠道。
    public static func migrated(skipPrerelease: Bool) -> UpdateChannel {
        skipPrerelease ? .stable : .prerelease
    }
}

/// nightly 渠道的取数、版本号解析与比较。全部是纯函数，方便离线回归。
public enum UpdateNightly {

    public static let owner = "Mofan2020"
    public static let repo = "DeepSleep"
    public static let workflowFile = "release.yml"
    public static let branch = "main"
    /// main 分支构建上传的 artifact 名（见 .github/workflows/release.yml）。
    public static let artifactName = "DeepSleep-nightly"
    public static let versionPrefix = "N"

    /// 解析出来的 nightly 版本号。
    ///
    /// 形如 `N20261231_4`（应用包里的 CFBundleShortVersionString）或 `vN20261231_4`
    /// （标签写法）。按日期再按序号比较大小。
    public struct NightlyVersion: Equatable, Comparable, Sendable, CustomStringConvertible {
        /// UTC 日期 `YYYYMMDD`。
        public let day: String
        /// 当天第几个 nightly 构建（从 1 开始）。
        public let sequence: Int

        /// 应用版本号写法：`N20261231_4`。
        public var raw: String { "N\(day)_\(sequence)" }
        /// 对外显示与标签写法：`vN20261231_4`。
        public var display: String { "v\(raw)" }
        public var description: String { raw }

        public static func < (lhs: NightlyVersion, rhs: NightlyVersion) -> Bool {
            if lhs.day != rhs.day { return lhs.day < rhs.day }
            return lhs.sequence < rhs.sequence
        }
    }

    /// 解析 nightly 版本号，接受可选前导 `v`。日期必须是合法的 YYYYMMDD，序号 ≥ 1，
    /// 其余形状（`1.18.2`、`nightly #7`、`N20261399_1`）一律返回 nil。
    public static func parse(_ text: String) -> NightlyVersion? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("v") || body.hasPrefix("V") {
            body.removeFirst()
        }
        guard body.hasPrefix(versionPrefix) else { return nil }
        body.removeFirst()
        let parts = body.split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let day = String(parts[0])
        let seqText = String(parts[1])
        guard day.count == 8, day.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard !seqText.isEmpty, seqText.allSatisfy({ $0.isASCII && $0.isNumber }),
              let sequence = Int(seqText), sequence >= 1 else { return nil }
        let year = Int(day.prefix(4)) ?? 0
        let month = Int(day.dropFirst(4).prefix(2)) ?? 0
        let dayOfMonth = Int(day.suffix(2)) ?? 0
        guard year >= 2020, (1...12).contains(month), (1...31).contains(dayOfMonth) else { return nil }
        return NightlyVersion(day: day, sequence: sequence)
    }

    public static func isNightlyVersion(_ text: String) -> Bool {
        parse(text) != nil
    }

    /// 当天第几个构建：同一 UTC 日里 main push 运行按运行 id 排序，本次运行的位次（从 1 开始）。
    ///
    /// 只看 id 不大于自己的运行，所以结果不依赖查询时刻，并行触发的两次构建也不会撞号。
    public static func sequence(runID: Int, sameDayRunIDs: [Int]) -> Int {
        sameDayRunIDs.filter { $0 <= runID }.count
    }

    /// 组合出某次运行的版本号（raw，不带前导 v）。拿不到有效位次时返回 nil。
    public static func version(runID: Int, utcDayKey: String, sameDayRunIDs: [Int]) -> String? {
        guard utcDayKey.count == 8, utcDayKey.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        guard sameDayRunIDs.contains(runID) else { return nil }
        let seq = sequence(runID: runID, sameDayRunIDs: sameDayRunIDs)
        guard seq >= 1 else { return nil }
        return "\(versionPrefix)\(utcDayKey)_\(seq)"
    }

    /// 从运行的 `created_at`（ISO 8601，UTC，如 `2026-12-31T11:22:22Z`）取出日期分量
    /// `YYYY-MM-DD`，用于 `created=` 查询与版本号里的 `YYYYMMDD`。
    public static func utcDate(fromCreatedAt text: String) -> (iso: String, compact: String)? {
        let iso = String(text.prefix(10))
        guard iso.count == 10, iso.dropFirst(4).first == "-", iso.dropFirst(7).first == "-" else { return nil }
        let compact = iso.replacingOccurrences(of: "-", with: "")
        guard compact.count == 8, compact.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return (iso, compact)
    }

    /// 界面显示用的版本标签，nightly 带 v 前缀，可附短提交号。
    public static func displayVersion(_ version: String, shortSHA: String? = nil) -> String {
        let base = parse(version)?.display ?? version
        if let shortSHA, !shortSHA.isEmpty {
            return "\(base) (\(shortSHA))"
        }
        return base
    }

    /// 最新 nightly 是否比已安装的版本更新。
    ///
    /// 已安装的版本不是 nightly 写法（没装过、或者装的是 1.18.2 这种普通版本）时
    /// 视为需要安装；双方都是 nightly 时按日期、再按序号严格更大才算更新。
    public static func isNewer(version: String, installed: String?) -> Bool {
        guard let latest = parse(version) else { return false }
        guard let current = installed.flatMap({ parse($0) }) else { return true }
        return latest > current
    }

    /// 某个工作流里最近几次成功的运行（GitHub REST，公开仓库匿名可读）。
    public static func runsURLString(owner: String = owner, repo: String = repo) -> String {
        "https://api.github.com/repos/\(owner)/\(repo)/actions/workflows/\(workflowFile)/runs?branch=\(branch)&status=success&event=push&per_page=10"
    }

    /// 某个 UTC 日期（`YYYY-MM-DD`）当天所有 main 分支 push 运行，用来算当天序号。
    public static func runsForDayURLString(utcDate: String, owner: String = owner, repo: String = repo) -> String {
        "https://api.github.com/repos/\(owner)/\(repo)/actions/workflows/\(workflowFile)/runs?branch=\(branch)&event=push&created=\(utcDate)&per_page=100"
    }

    /// 按运行 id 下载那一次的 nightly artifact：与上面算出的版本号严格对应，
    /// 不会因为查询和下载之间又冒出新构建而拿到别的版本。
    public static func downloadURL(runID: Int, owner: String = owner, repo: String = repo) -> URL {
        URL(string: "https://nightly.link/\(owner)/\(repo)/actions/runs/\(runID)/\(artifactName).zip")!
    }

    /// 备用下载地址：main 分支最近一次成功 push 构建的 artifact。
    public static func fallbackDownloadURL(owner: String = owner, repo: String = repo) -> URL {
        URL(string: "https://nightly.link/\(owner)/\(repo)/workflows/\(workflowFile)/\(branch)/\(artifactName).zip")!
    }
}
