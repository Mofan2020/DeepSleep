//
//  test-dashboard-card-layout.swift
//  Deep Sleep 回归测试
//
//  总览卡片布局（DashboardLayout）的纯逻辑：
//  默认顺序、隐藏 / 显示、拖动排序、上下移动、旧存档补齐、恢复默认与持久化。
//
//  运行：
//  swiftc Shared/L10n.swift DeepSleep/Views/DashboardLayout.swift \
//         scripts/test-dashboard-card-layout.swift -o /tmp/dc-test && /tmp/dc-test
//
//  测的是真实源码 DashboardLayout.swift；测试用的 UserDefaults 是独立 suite，
//  不碰用户真实的 com.skyc8266.deepsleep.dashboardLayout.v1。
//

import Foundation

@main
struct DashboardCardLayoutTests {

    static func main() {
        var failures = 0

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
                failures += 1
            }
        }

        func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
            check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
        }

        // ---------------------------------------------------------- 默认布局
        print("== 默认布局 ==")
        let canonical = DashboardCardKind.allCases.map(\.rawValue)
        let allCount = DashboardCardKind.allCases.count
        checkEqual("默认布局按 canonical 顺序",
                   canonical, DashboardLayout.default.visible)
        checkEqual("默认布局没有隐藏卡片", 0, DashboardLayout.default.hidden.count)
        check("默认布局 isDefault", DashboardLayout.default.isDefault)
        checkEqual("默认可见卡片数等于全部卡片数",
                   allCount, DashboardLayout.default.visibleCards.count)
        checkEqual("显示与隐藏卡片互不重叠",
                   allCount,
                   DashboardLayout.default.visibleCards.count + DashboardLayout.default.hiddenCards.count)
        check("默认包含新卡片：定时与唤醒", DashboardLayout.default.isVisible(.schedule))
        check("默认包含新卡片：服务器模式", DashboardLayout.default.isVisible(.serverMode))
        check("默认包含新卡片：自动化", DashboardLayout.default.isVisible(.automation))
        check("默认包含新卡片：温度与风扇", DashboardLayout.default.isVisible(.thermal))
        check("默认包含新卡片：开发者服务", DashboardLayout.default.isVisible(.devServices))
        check("默认包含新卡片：Mini Uptime", DashboardLayout.default.isVisible(.miniUptime))

        // -------------------------------------------------------------- 显隐
        print("\n== 隐藏与重新显示 ==")
        let hidden = DashboardLayout.default.hiding(.assertions)
        check("隐藏后不在显示列表", !hidden.isVisible(.assertions))
        check("隐藏后进入隐藏列表", hidden.hidden.contains("assertions"))
        checkEqual("隐藏后可见数量少一", allCount - 1, hidden.visibleCards.count)
        check("隐藏后不再是默认布局", !hidden.isDefault)
        let reshown = hidden.showing(.assertions)
        check("重新显示后回到显示列表", reshown.isVisible(.assertions))
        check("重新显示后从隐藏列表移除", !reshown.hidden.contains("assertions"))
        checkEqual("重新显示接到显示列表末尾", "assertions", reshown.visible.last)
        check("接到末尾后顺序变了，不算默认布局", !reshown.isDefault)
        checkEqual("把隐藏卡片再隐藏一次不变", hidden.visible, hidden.hiding(.assertions).visible)
        checkEqual("把可见卡片再显示一次不变", hidden.visible, hidden.showing(.system).visible)

        // ---------------------------------------------------------- 上下移动
        print("\n== 上移 / 下移 ==")
        let swapped = DashboardLayout.default.movingVisible(.assertions, by: -1)
        checkEqual("上移后与上一张交换",
                   ["assertions", "quickAccess"],
                   Array(swapped.visible.prefix(2)))
        check("移动后不再是默认布局", !swapped.isDefault)
        checkEqual("第一张继续上移原样返回",
                   DashboardLayout.default.visible,
                   DashboardLayout.default.movingVisible(.quickAccess, by: -1).visible)
        checkEqual("最后一张继续下移原样返回",
                   DashboardLayout.default.visible,
                   DashboardLayout.default.movingVisible(.recentEvents, by: 1).visible)
        let hiddenCardMove = hidden.movingVisible(.assertions, by: -1)
        checkEqual("隐藏的卡片移动不改变可见顺序", hidden.visible, hiddenCardMove.visible)

        // ------------------------------------------------------------ 拖动排序
        print("\n== 拖动排序（onMove 语义） ==")
        let count = DashboardLayout.default.visible.count
        let firstToEnd = DashboardLayout.default.movingVisible(
            fromOffsets: IndexSet(integer: 0), toOffset: count)
        checkEqual("第一张拖到末尾", Array(DashboardLayout.default.visible.dropFirst()),
                   Array(firstToEnd.visible.dropLast()))
        checkEqual("拖到末尾的最后一张是第一张", "quickAccess", firstToEnd.visible.last)
        check("拖动后不再是默认布局", !firstToEnd.isDefault)

        let lastToFront = DashboardLayout.default.movingVisible(
            fromOffsets: IndexSet(integer: count - 1), toOffset: 0)
        checkEqual("最后一张拖到最前", "recentEvents", lastToFront.visible.first)
        checkEqual("拖到最前后其余顺序保持", Array(DashboardLayout.default.visible.dropLast()),
                   Array(lastToFront.visible.dropFirst()))

        let middleDown = DashboardLayout.default.movingVisible(
            fromOffsets: IndexSet(integer: 1), toOffset: 3)
        checkEqual("索引 1 移到索引 3 的位置（插到原索引 2 之后）",
                   ["quickAccess", "system", "assertions"],
                   Array(middleDown.visible.prefix(3)))

        let visibleCount = middleDown.visibleCards.count
        let dragHidden = middleDown.movingVisible(
            fromOffsets: IndexSet(integer: 0), toOffset: visibleCount)
        checkEqual("拖动保留隐藏列表", middleDown.hidden, dragHidden.hidden)

        // ---------------------------------------------------------- 归一化兼容
        print("\n== 归一化 / 旧存档补齐 ==")
        let cleaned = DashboardLayout(visible: ["bogus", "assertions", "assertions"],
                                      hidden: ["recentEvents", "noSuchCard", "recentEvents"])
        check("未知可见 ID 被丢弃", !cleaned.visible.contains("bogus"))
        checkEqual("重复可见 ID 只留一个", 1, cleaned.visible.filter { $0 == "assertions" }.count)
        checkEqual("隐藏列表去掉未知与重复", ["recentEvents"], cleaned.hidden)
        let missing = Set(canonical).subtracting(cleaned.visible).subtracting(cleaned.hidden)
        checkEqual("缺失的新卡片全部补进显示列表",
                   canonical.filter { missing.contains($0) },
                   Array(cleaned.visible.suffix(missing.count)))

        // 同 ID 同时出现在显示与隐藏里时，以显示为准，隐藏里丢掉重复。
        let duplicateBoth = DashboardLayout(visible: ["system"], hidden: ["system"])
        check("显示列表优先于隐藏列表", duplicateBoth.isVisible(.system))
        check("隐藏列表不保留已在显示的卡片", !duplicateBoth.hidden.contains("system"))

        // ---------------------------------------------------------- 持久化
        print("\n== 持久化（独立 suite） ==")
        let suiteName = "com.skyc8266.deepsleep.tests.dashboardLayout.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            print("  [失败] 无法创建独立 UserDefaults suite")
            exit(1)
        }
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        checkEqual("没有存档时读回默认布局", DashboardLayout.default,
                   DashboardLayoutStore.load(defaults: defaults))
        let custom = DashboardLayout.default
            .hiding(.environment)
            .movingVisible(.assertions, by: 1)
        DashboardLayoutStore.save(custom, defaults: defaults)
        checkEqual("保存后能原样读回", custom, DashboardLayoutStore.load(defaults: defaults))
        let firstBytes = defaults.data(forKey: DashboardLayoutStore.storageKey)
        DashboardLayoutStore.save(custom, defaults: defaults)
        let secondBytes = defaults.data(forKey: DashboardLayoutStore.storageKey)
        checkEqual("同样内容重复保存得到相同字节（sortedKeys）", firstBytes, secondBytes)
        check("恢复默认布局后 isDefault", DashboardLayout.default.isDefault)
        DashboardLayoutStore.save(.default, defaults: defaults)
        checkEqual("保存默认布局后读回默认布局", DashboardLayout.default,
                   DashboardLayoutStore.load(defaults: defaults))

        defaults.set(Data("not json".utf8), forKey: DashboardLayoutStore.storageKey)
        checkEqual("损坏的存档退回默认布局", DashboardLayout.default,
                   DashboardLayoutStore.load(defaults: defaults))

        print("")
        if failures == 0 {
            print("OK: 总览卡片布局逻辑全部通过")
            exit(0)
        } else {
            print("FAIL: \(failures) 项失败")
            exit(1)
        }
    }
}
