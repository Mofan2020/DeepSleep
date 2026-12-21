//
//  test-app-log-store.swift
//  DeepSleep 回归测试
//
//  运行日志的磁盘存储：追加、读回、按条数与天数裁剪、坏行容错、重写与清空。
//  全部在临时目录里跑，不碰真实的应用日志。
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

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

@main
struct AppLogStoreTests {

    static func main() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory
            .appendingPathComponent("DeepSleep AppLog Test \(UUID().uuidString.prefix(6))", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: base, withIntermediateDirectories: true)

        let url = base.appendingPathComponent("logs/app.log")
        let store = AppLogStore(fileURL: url)

        // 空文件读回空数组
        checkEqual("空日志读回空数组", 0, store.load(retentionCount: 100, retentionDays: 7).count)

        // 追加与读回往返
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        store.append(AppLogStoredEntry(date: t0, text: "第一条", isError: false))
        store.append(AppLogStoredEntry(date: t0.addingTimeInterval(1), text: "出错了", isError: true))
        store.append(AppLogStoredEntry(date: t0.addingTimeInterval(2), text: "第三条", isError: false))
        let loaded = store.load(retentionCount: 100, retentionDays: 7, now: t0.addingTimeInterval(60))
        checkEqual("读回三条", 3, loaded.count)
        checkEqual("文本顺序保持", "第一条", loaded.first?.m ?? "")
        checkEqual("错误标记保留", true, loaded.last(where: { $0.m == "出错了" })?.e)
        check("日期往返误差小于 1 秒",
              abs((loaded.first?.date.timeIntervalSince1970 ?? 0) - t0.timeIntervalSince1970) < 1)

        // 文件权限 0600
        let perms = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
        check("日志文件权限为 0600", perms == 0o600, "实际 \(String(perms ?? 0, radix: 8))")

        // 按条数裁剪
        let trimmedByCount = store.load(retentionCount: 2, retentionDays: 0, now: t0.addingTimeInterval(60))
        checkEqual("按条数保留最新 2 条", 2, trimmedByCount.count)
        checkEqual("裁剪后第一条是第二条", "出错了", trimmedByCount.first?.m ?? "")

        // 按天数裁剪
        let old = AppLogStore(fileURL: base.appendingPathComponent("old.log"))
        old.append(AppLogStoredEntry(date: t0.addingTimeInterval(-10 * 86_400), text: "十天前", isError: false))
        old.append(AppLogStoredEntry(date: t0, text: "今天", isError: false))
        let kept = old.load(retentionCount: 100, retentionDays: 7, now: t0.addingTimeInterval(60))
        checkEqual("超过保留天数的旧记录被过滤", 1, kept.count)
        checkEqual("留下的是新记录", "今天", kept.first?.m ?? "")

        // 坏行容错：混进一条半截 JSON 与一条空行
        let broken = base.appendingPathComponent("broken.log")
        try fm.createDirectory(at: broken.deletingLastPathComponent(), withIntermediateDirectories: true)
        var raw = Data()
        raw.append(try JSONEncoder().encode(AppLogStoredEntry(date: t0, text: "好的一行", isError: false)))
        raw.append(0x0A)
        raw.append(Data("{\"t\":123,\"m\":\"半截".utf8))
        raw.append(0x0A)
        raw.append(Data("\n".utf8))
        raw.append(try JSONEncoder().encode(AppLogStoredEntry(date: t0.addingTimeInterval(1), text: "另一条好的", isError: false)))
        raw.append(0x0A)
        try raw.write(to: broken)
        let brokenStore = AppLogStore(fileURL: broken)
        let brokenLoaded = brokenStore.load(retentionCount: 100, retentionDays: 7, now: t0.addingTimeInterval(60))
        checkEqual("坏行被跳过、好行保留", 2, brokenLoaded.count)

        // 重写覆盖旧内容
        store.rewrite([AppLogStoredEntry(date: t0, text: "只剩一条", isError: false)])
        let afterRewrite = store.load(retentionCount: 100, retentionDays: 0, now: t0.addingTimeInterval(60))
        checkEqual("重写后只剩一条", 1, afterRewrite.count)
        checkEqual("重写内容正确", "只剩一条", afterRewrite.first?.m ?? "")

        // 清空
        store.removeAll()
        checkEqual("清空后读回为空", 0, store.load(retentionCount: 100, retentionDays: 0).count)
        check("清空后文件不存在", !store.exists)

        print("\n=== 结果 ===")
        if failed == 0 {
            print("  全部通过（\(passed) 项）")
        } else {
            print("  失败 \(failed) 项")
        }
        exit(failed == 0 ? 0 : 1)
    }
}
