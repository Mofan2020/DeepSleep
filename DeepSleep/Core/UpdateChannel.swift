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

/// nightly 渠道的取数与判断。全部是纯函数，方便离线回归。
public enum UpdateNightly {

    public static let owner = "Mofan2020"
    public static let repo = "DeepSleep"
    public static let workflowFile = "release.yml"
    public static let branch = "main"
    /// main 分支构建上传的 artifact 名（见 .github/workflows/release.yml）。
    public static let artifactName = "DeepSleep-nightly"

    /// 某个工作流里最近几次成功的运行（GitHub REST，公开仓库匿名可读）。
    public static func runsURLString(owner: String = owner, repo: String = repo) -> String {
        "https://api.github.com/repos/\(owner)/\(repo)/actions/workflows/\(workflowFile)/runs?branch=\(branch)&status=success&event=push&per_page=10"
    }

    /// nightly.link 提供的匿名下载地址：取 main 分支最近一次成功 push 构建的 artifact。
    ///
    /// 用 workflow/branch 形式而不是按运行 id：与上面的 runs 查询（event=push）指向同一次运行，
    /// 也避开了 nightly.link 只索引 push 触发的成功运行这一限制。
    public static func downloadURL(owner: String = owner, repo: String = repo) -> URL {
        URL(string: "https://nightly.link/\(owner)/\(repo)/workflows/\(workflowFile)/\(branch)/\(artifactName).zip")!
    }

    /// 运行号是否比已经装过的 nightly 更新。
    ///
    /// 没有装过（nil）视为需要安装；运行号严格更大才算新 ——
    /// 同一次运行不重复下、不重复装。
    public static func isNewer(runNumber: Int, lastInstalled: Int?) -> Bool {
        guard runNumber > 0 else { return false }
        guard let lastInstalled else { return true }
        return runNumber > lastInstalled
    }

    /// 界面显示用的 nightly 版本标签。
    public static func displayVersion(runNumber: Int, shortSHA: String? = nil) -> String {
        if let shortSHA, !shortSHA.isEmpty {
            return "nightly #\(runNumber) (\(shortSHA))"
        }
        return "nightly #\(runNumber)"
    }
}
