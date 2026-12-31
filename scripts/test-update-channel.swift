//
//  test-update-channel.swift
//  Deep Sleep 回归测试
//
//  更新渠道（正式 / 预发布 / 每日构建）与 nightly 版本号的纯逻辑：
//  `vNYYYYMMDD_X` 的解析、排序、当天序号计算、与已安装版本的比较、下载地址。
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

        // MARK: 版本号解析

        let parsed = UpdateNightly.parse("N20261231_4")
        check("解析应用版本号 N20261231_4", parsed?.day == "20261231" && parsed?.sequence == 4)
        check("解析带 v 前缀的 vN20261231_4", UpdateNightly.parse("vN20261231_4") == parsed)
        check("raw 不带 v", parsed?.raw == "N20261231_4")
        check("display 带 v", parsed?.display == "vN20261231_4")
        check("isNightlyVersion 认 nightly 写法", UpdateNightly.isNightlyVersion("vN20261231_4"))
        check("isNightlyVersion 不认普通版本号", !UpdateNightly.isNightlyVersion("1.18.2"))
        check("不接受没有下划线的 N20261231", UpdateNightly.parse("N20261231") == nil)
        check("不接受序号为 0", UpdateNightly.parse("N20261231_0") == nil)
        check("不接受负序号", UpdateNightly.parse("N20261231_-1") == nil)
        check("不接受短日期", UpdateNightly.parse("N2026123_1") == nil)
        check("不接受不存在的月份", UpdateNightly.parse("N20261331_1") == nil)
        check("不接受不存在的日期", UpdateNightly.parse("N20261232_1") == nil)
        check("不接受多段下划线", UpdateNightly.parse("N20261231_4_1") == nil)
        check("不接受旧显示名", UpdateNightly.parse("nightly #12") == nil)
        check("不接受小写 n", UpdateNightly.parse("n20261231_4") == nil)
        check("解析带空白", UpdateNightly.parse(" N20261231_4 ") == parsed)

        // MARK: 排序与比较

        if let a = UpdateNightly.parse("N20261230_9"), let b = UpdateNightly.parse("N20261231_1"),
           let c = UpdateNightly.parse("N20261231_2"), let d = UpdateNightly.parse("N20261231_10") {
            check("日期更晚更大", a < b)
            check("同一天序号小的更小", c < d)
            check("序号按数字比（2 < 10）", c < d)
            check("相同版本互不小于", !(b < b) && !(b > b))
        } else {
            check("构造比较用版本", false)
        }

        check("没装过 nightly → 需要安装", UpdateNightly.isNewer(version: "N20261231_4", installed: nil))
        check("装的是普通版本 → 需要安装", UpdateNightly.isNewer(version: "N20261231_4", installed: "1.18.2"))
        check("同一 nightly 不重复装", !UpdateNightly.isNewer(version: "N20261231_4", installed: "N20261231_4"))
        check("带 v 的已安装版本同样认", !UpdateNightly.isNewer(version: "N20261231_4", installed: "vN20261231_4"))
        check("更旧的 nightly 不装", !UpdateNightly.isNewer(version: "N20261231_4", installed: "N20261231_5"))
        check("更新的 nightly 要装", UpdateNightly.isNewer(version: "N20261231_4", installed: "N20261230_9"))
        check("非法最新版本号不装", !UpdateNightly.isNewer(version: "banana", installed: nil))

        // MARK: 当天序号

        check("当天第 2 个（id 不大于自己的有 2 个）",
              UpdateNightly.sequence(runID: 101, sameDayRunIDs: [100, 101, 102]) == 2)
        check("当天第 1 个不受后面运行影响",
              UpdateNightly.sequence(runID: 100, sameDayRunIDs: [100, 101, 102]) == 1)
        check("只有一个运行 → 序号 1",
              UpdateNightly.sequence(runID: 500, sameDayRunIDs: [500]) == 1)

        check("组合出版本号 N20261231_2",
              UpdateNightly.version(runID: 101, utcDayKey: "20261231",
                                    sameDayRunIDs: [100, 101, 102]) == "N20261231_2")
        check("列表里没有本次运行 → 不给版本号",
              UpdateNightly.version(runID: 101, utcDayKey: "20261231",
                                    sameDayRunIDs: [100, 102]) == nil)
        check("非法日期分量 → 不给版本号",
              UpdateNightly.version(runID: 101, utcDayKey: "2026-12-31",
                                    sameDayRunIDs: [101]) == nil)

        // MARK: 运行创建时间的 UTC 日期

        let day = UpdateNightly.utcDate(fromCreatedAt: "2026-12-31T11:22:22Z")
        check("created_at 取 UTC 日期", day?.iso == "2026-12-31" && day?.compact == "20261231")
        let late = UpdateNightly.utcDate(fromCreatedAt: "2026-12-31T23:59:59Z")
        check("UTC 当天最后一分钟仍算当天", late?.compact == "20261231")
        check("created_at 形状不对 → nil", UpdateNightly.utcDate(fromCreatedAt: "2026/12/31") == nil)
        check("空字符串 → nil", UpdateNightly.utcDate(fromCreatedAt: "") == nil)

        // MARK: 显示

        check("显示版本带 v", UpdateNightly.displayVersion("N20261231_4") == "vN20261231_4")
        check("显示版本接受已带 v 的串", UpdateNightly.displayVersion("vN20261231_4") == "vN20261231_4")
        check("显示版本带短提交号",
              UpdateNightly.displayVersion("N20261231_4", shortSHA: "abc1234") == "vN20261231_4 (abc1234)")

        // MARK: 地址

        let download = UpdateNightly.downloadURL(runID: 52955607189)
        let downloadString = download.absoluteString
        check("下载地址走 nightly.link", download.host == "nightly.link", downloadString)
        check("下载地址按运行 id 取那一次构建",
              downloadString.contains("/Mofan2020/DeepSleep/actions/runs/52955607189/DeepSleep-nightly.zip"),
              downloadString)
        let fallback = UpdateNightly.fallbackDownloadURL()
        check("备用地址用 workflow/branch 形式",
              fallback.absoluteString.contains("/Mofan2020/DeepSleep/workflows/release.yml/main/DeepSleep-nightly.zip"),
              fallback.absoluteString)

        let runsURL = UpdateNightly.runsURLString()
        check("runs 地址包含 workflow 路径", runsURL.contains("/actions/workflows/release.yml/runs"), runsURL)
        check("runs 地址限定 main 分支", runsURL.contains("branch=main"), runsURL)
        check("runs 地址只取成功运行", runsURL.contains("status=success"), runsURL)
        check("runs 地址只取 push 触发", runsURL.contains("event=push"), runsURL)

        let dayURL = UpdateNightly.runsForDayURLString(utcDate: "2026-12-31")
        check("当天列表按 UTC 日期筛选", dayURL.contains("created=2026-12-31"), dayURL)
        check("当天列表同样限定 push 与 main",
              dayURL.contains("event=push") && dayURL.contains("branch=main"), dayURL)
        check("artifact 名不是 release 名", UpdateNightly.artifactName == "DeepSleep-nightly")

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
