//
//  test-update-channel.swift
//  Deep Sleep 回归测试
//
//  更新渠道（正式 / 预发布 / 每日构建）与 nightly 判断的纯逻辑。
//  不联网、不写 UserDefaults。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ name: String, _ condition: Bool, _ detail: String = "") {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
    }
}

@main
struct UpdateChannelTests {
    static func main() {
        check("三个渠道", UpdateChannel.allCases.count == 3)
        check("stable 在前", UpdateChannel.allCases.first == .stable)
        for channel in UpdateChannel.allCases {
            check("\(channel.rawValue) 有标题", !channel.title.isEmpty)
            check("\(channel.rawValue) 有说明", !channel.detail.isEmpty)
        }
        check("旧开关 true 迁移为 stable", UpdateChannel.migrated(skipPrerelease: true) == .stable)
        check("旧开关 false 迁移为 prerelease", UpdateChannel.migrated(skipPrerelease: false) == .prerelease)
        check("stable 不是 nightly", UpdateChannel.stable != .nightly)

        check("没装过 nightly → 需要安装", UpdateNightly.isNewer(runNumber: 5, lastInstalled: nil))
        check("同一运行号不重复装", !UpdateNightly.isNewer(runNumber: 5, lastInstalled: 5))
        check("旧的运行号不装", !UpdateNightly.isNewer(runNumber: 4, lastInstalled: 5))
        check("新的运行号要装", UpdateNightly.isNewer(runNumber: 6, lastInstalled: 5))
        check("非法运行号 0 不装", !UpdateNightly.isNewer(runNumber: 0, lastInstalled: nil))
        check("负数运行号不装", !UpdateNightly.isNewer(runNumber: -3, lastInstalled: nil))

        check("显示版本带运行号", UpdateNightly.displayVersion(runNumber: 12) == "nightly #12")
        check("显示版本带短提交号",
              UpdateNightly.displayVersion(runNumber: 12, shortSHA: "abc1234") == "nightly #12 (abc1234)")

        let download = UpdateNightly.downloadURL()
        let downloadString = download.absoluteString
        check("下载地址走 nightly.link", download.host == "nightly.link", downloadString)
        check("下载地址用 workflow/branch 形式",
              downloadString.contains("/Mofan2020/DeepSleep/workflows/release.yml/main/"), downloadString)
        check("下载地址指向 nightly artifact",
              downloadString.hasSuffix("/DeepSleep-nightly.zip"), downloadString)

        let runsURL = UpdateNightly.runsURLString()
        check("runs 地址包含 workflow 路径", runsURL.contains("/actions/workflows/release.yml/runs"), runsURL)
        check("runs 地址限定 main 分支", runsURL.contains("branch=main"), runsURL)
        check("runs 地址只取成功运行", runsURL.contains("status=success"), runsURL)
        check("runs 地址只取 push 触发", runsURL.contains("event=push"), runsURL)
        check("artifact 名不是 release 名", UpdateNightly.artifactName == "DeepSleep-nightly")

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
