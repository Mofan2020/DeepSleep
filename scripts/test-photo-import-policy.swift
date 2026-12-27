//
//  test-photo-import-policy.swift
//  Deep Sleep 回归测试
//
//  照片管理的纯逻辑：媒体类型判断、指纹比较、待处理稳定性、账本裁剪、
//  存档编解码、目录扫描与访问权限检查。不碰系统照片库。
//

import Foundation
import UniformTypeIdentifiers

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

private func makeTempDir(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("ds-photo-policy-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func write(_ url: URL, _ text: String) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                              withIntermediateDirectories: true)
    try? Data(text.utf8).write(to: url)
}

@main
struct PhotoImportPolicyTests {
    static func main() {
        mediaTypes()
        fingerprints()
        tracker()
        archive()
        scanner()
        accessCheck()
        recordSummary()
        print("通过 \(passed) 项，失败 \(failed) 项")
        if failed > 0 { exit(1) }
    }

    // MARK: - 媒体类型

    static func mediaTypes() {
        check("jpg 识别为照片", PhotoImportPolicy.mediaKind(for: URL(fileURLWithPath: "/tmp/a.jpg")) == .photo)
        check("HEIC 大写后缀识别为照片", PhotoImportPolicy.mediaKind(for: URL(fileURLWithPath: "/tmp/IMG.HEIC")) == .photo)
        check("png 识别为照片", PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/a.png")))
        check("gif 识别为照片", PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/a.gif")))
        check("mov 识别为视频", PhotoImportPolicy.mediaKind(for: URL(fileURLWithPath: "/tmp/a.mov")) == .video)
        check("mp4 识别为视频", PhotoImportPolicy.mediaKind(for: URL(fileURLWithPath: "/tmp/a.mp4")) == .video)

        check("txt 不算媒体", !PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/a.txt")))
        check("zip 不算媒体", !PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/a.zip")))
        check("没有扩展名不算媒体", !PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/photo")))
        check("下载中的 .part 不算媒体", !PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/a.jpg.part")))
        check("目录不算媒体", !PhotoImportPolicy.isSupportedMedia(URL(fileURLWithPath: "/tmp/folder.jpg/", isDirectory: true)))
    }

    // MARK: - 指纹

    static func fingerprints() {
        let a = PhotoImportFingerprint(path: "/tmp/a.jpg", size: 100, modifiedAt: 1000.5, fileNumber: 7)
        let same = PhotoImportFingerprint(path: "/tmp/a.jpg", size: 100, modifiedAt: 1000.5, fileNumber: 7)
        check("相同指纹是同一文件", a.isSameFile(as: same))

        var changed = same
        changed.size = 101
        check("大小变了不是同一文件", !a.isSameFile(as: changed))

        changed = same
        changed.modifiedAt = 1000.6
        check("修改时间变了不是同一文件", !a.isSameFile(as: changed))

        changed = same
        changed.fileNumber = 8
        check("inode 变了不是同一文件", !a.isSameFile(as: changed))

        changed = same
        changed.path = "/tmp/b.jpg"
        check("路径变了不是同一文件", !a.isSameFile(as: changed))

        changed = same
        changed.modifiedAt = 1000.5 + 0.0002
        check("浮点误差内仍算同一文件", a.isSameFile(as: changed))
    }

    // MARK: - 待处理稳定性

    static func tracker() {
        let t0 = Date(timeIntervalSince1970: 10_000)
        let fp = PhotoImportFingerprint(path: "/tmp/a.jpg", size: 10, modifiedAt: 9_000, fileNumber: 1)

        var tracker = PhotoImportCandidateTracker()
        check("第一次发现不立即导入",
              tracker.observe([fp], now: t0, settleSeconds: 1.0).isEmpty)
        check("稳定期内不导入",
              tracker.observe([fp], now: t0.addingTimeInterval(0.4), settleSeconds: 1.0).isEmpty)
        let stable = tracker.observe([fp], now: t0.addingTimeInterval(1.0), settleSeconds: 1.0)
        check("连续两次一致且过稳定期才可导入", stable == [fp])
        check("返回一次后从待处理中移除",
              tracker.observe([fp], now: t0.addingTimeInterval(1.2), settleSeconds: 1.0).isEmpty)

        // 拷贝中的文件大小变化：重新计时
        var growing = fp
        var tracker2 = PhotoImportCandidateTracker()
        _ = tracker2.observe([growing], now: t0, settleSeconds: 1.0)
        growing.size = 20
        check("大小变化时不导入",
              tracker2.observe([growing], now: t0.addingTimeInterval(0.6), settleSeconds: 1.0).isEmpty)
        check("变化后还没重新满稳定期",
              tracker2.observe([growing], now: t0.addingTimeInterval(1.2), settleSeconds: 1.0).isEmpty)
        check("重新满稳定期后可导入",
              tracker2.observe([growing], now: t0.addingTimeInterval(1.6), settleSeconds: 1.0) == [growing])

        // 文件消失后再出现：重新计时
        var tracker3 = PhotoImportCandidateTracker()
        _ = tracker3.observe([fp], now: t0, settleSeconds: 1.0)
        _ = tracker3.observe([], now: t0.addingTimeInterval(0.5), settleSeconds: 1.0)
        check("消失后再出现不立即导入",
              tracker3.observe([fp], now: t0.addingTimeInterval(0.7), settleSeconds: 1.0).isEmpty)
        check("消失后再出现要重新等稳定期",
              tracker3.observe([fp], now: t0.addingTimeInterval(1.7), settleSeconds: 1.0) == [fp])

        // settleSeconds = 0：仍要连续两次一致
        var tracker4 = PhotoImportCandidateTracker()
        check("零稳定期第一次仍不导入",
              tracker4.observe([fp], now: t0, settleSeconds: 0).isEmpty)
        check("零稳定期第二次导入",
              tracker4.observe([fp], now: t0, settleSeconds: 0) == [fp])
    }

    // MARK: - 存档

    static func archive() {
        let fp = PhotoImportFingerprint(path: "/tmp/a.jpg", size: 1234, modifiedAt: 1_700_000_000.123456, fileNumber: 42)
        var ledger: [String: PhotoImportLedgerEntry] = [:]
        ledger[fp.path] = PhotoImportLedgerEntry(fingerprint: fp, state: .existing, recordedAt: Date(timeIntervalSince1970: 100))

        let record = PhotoImportRecord(fileName: "a.jpg", path: fp.path, size: 1234,
                                       finishedAt: Date(timeIntervalSince1970: 200),
                                       imported: true, trashed: true, detail: nil)
        let archive = PhotoImportArchive(folderPath: "/tmp/watch",
                                         moveToTrash: false,
                                         watchingWasActive: true,
                                         totalImported: 5,
                                         ledger: ledger,
                                         records: [record])

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(archive),
              let decoded = try? decoder.decode(PhotoImportArchive.self, from: data) else {
            check("存档编解码", false, "编码或解码失败")
            return
        }
        check("存档往返字段一致", decoded == archive)
        check("指纹修改时间不丢精度",
              decoded.ledger[fp.path]?.modifiedAt == fp.modifiedAt)
        check("指纹仍能在读回后匹配",
              decoded.ledger[fp.path]?.matches(fp) == true)

        // 缺字段的旧文件 / 空对象按默认值补齐
        guard let emptyData = "{}".data(using: .utf8),
              let empty = try? decoder.decode(PhotoImportArchive.self, from: emptyData) else {
            check("空存档解码", false)
            return
        }
        check("缺省开启移入废纸篓", empty.moveToTrash)
        check("缺省未在监听", !empty.watchingWasActive)
        check("缺省账本为空", empty.ledger.isEmpty)
        check("缺省记录为空", empty.records.isEmpty)
        check("缺省文件夹为空", empty.folderPath == nil)

        // 多文件夹：新格式往返保留全部路径，旧格式只有 folderPath 时迁移成单元素列表。
        let multi = PhotoImportArchive(folderPaths: ["/tmp/a", "/tmp/b"], moveToTrash: false)
        guard let multiData = try? encoder.encode(multi),
              let multiDecoded = try? decoder.decode(PhotoImportArchive.self, from: multiData) else {
            check("多文件夹存档往返", false, "编码或解码失败")
            return
        }
        check("多文件夹路径完整往返", multiDecoded.folderPaths == ["/tmp/a", "/tmp/b"])
        check("多文件夹仍写出旧字段兼容旧版", multiDecoded.folderPath == "/tmp/a")
        check("旧版单文件夹存档迁移为列表",
              (try? decoder.decode(PhotoImportArchive.self,
                                   from: Data("{\"version\":1,\"folderPath\":\"/tmp/legacy\"}".utf8)))?.folderPaths
                == ["/tmp/legacy"])
        check("导入记录分页大小为 20", PhotoImportArchive.recordsPageSize == 20)

        // 记录条数上限：最早的被丢掉
        var many = PhotoImportArchive()
        for i in 0..<(PhotoImportArchive.maximumRecords + 7) {
            many.addRecord(PhotoImportRecord(fileName: "f\(i).jpg", path: "/tmp/f\(i).jpg", size: 1,
                                             finishedAt: Date(timeIntervalSince1970: Double(i)),
                                             imported: true, trashed: false))
        }
        check("记录条数受上限约束", many.records.count == PhotoImportArchive.maximumRecords)
        check("最新记录排在最前", many.records.first?.fileName == "f\(PhotoImportArchive.maximumRecords + 6).jpg")
        check("最旧记录已被裁掉", many.records.last?.fileName == "f7.jpg")

        // 账本裁剪：只裁已处理的，基线条目保留
        var pruneArchive = PhotoImportArchive()
        for i in 0..<5 {
            let base = PhotoImportFingerprint(path: "/tmp/existing\(i).jpg", size: 1, modifiedAt: 1, fileNumber: UInt64(i))
            pruneArchive.ledger[base.path] = PhotoImportLedgerEntry(fingerprint: base, state: .existing,
                                                                    recordedAt: Date(timeIntervalSince1970: 0))
        }
        for i in 0..<(PhotoImportArchive.maximumProcessedLedgerEntries + 12) {
            let fp = PhotoImportFingerprint(path: "/tmp/imported\(i).jpg", size: 2, modifiedAt: 2, fileNumber: UInt64(1000 + i))
            pruneArchive.ledger[fp.path] = PhotoImportLedgerEntry(fingerprint: fp, state: .imported,
                                                                  recordedAt: Date(timeIntervalSince1970: Double(i + 1)))
        }
        pruneArchive.pruneProcessedLedger()
        let existingLeft = pruneArchive.ledger.values.filter { $0.state == .existing }.count
        let processedLeft = pruneArchive.ledger.values.filter { $0.state != .existing }.count
        check("基线条目不被裁剪", existingLeft == 5)
        check("已处理条目裁到上限", processedLeft == PhotoImportArchive.maximumProcessedLedgerEntries)
        check("最旧的已处理条目被裁掉", pruneArchive.ledger["/tmp/imported0.jpg"] == nil)
        check("最新的已处理条目保留", pruneArchive.ledger["/tmp/imported\(PhotoImportArchive.maximumProcessedLedgerEntries + 11).jpg"] != nil)
    }

    // MARK: - 目录扫描

    static func scanner() {
        let fm = FileManager.default
        let root = makeTempDir("scan")
        defer { try? fm.removeItem(at: root) }

        write(root.appendingPathComponent("a.jpg"), "aaaa")
        write(root.appendingPathComponent("note.txt"), "hello")
        write(root.appendingPathComponent(".hidden.jpg"), "hidden")
        write(root.appendingPathComponent("sub/b.mov"), "bbbbb")
        write(root.appendingPathComponent("sub/c.txt"), "text")
        write(root.appendingPathComponent("sub/deep/d.png"), "ddd")
        write(root.appendingPathComponent(".secret/e.jpg"), "secret")
        write(root.appendingPathComponent("Package.app/f.jpg"), "packaged")

        // 符号链接目录与文件都不应被遍历
        let outside = makeTempDir("outside")
        defer { try? fm.removeItem(at: outside) }
        write(outside.appendingPathComponent("g.jpg"), "outside")
        try? fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
        try? fm.createSymbolicLink(at: root.appendingPathComponent("link.jpg"),
                                   withDestinationURL: root.appendingPathComponent("a.jpg"))

        let result = PhotoImportDirectoryScanner.scan(folder: root)
        let names = result.fingerprints.map { ($0.path as NSString).lastPathComponent }
        check("扫描无错误", result.errorMessage == nil, result.errorMessage ?? "")
        check("只收照片与视频且跳过隐藏项、包目录与符号链接",
              names == ["a.jpg", "b.mov", "d.png"], names.joined(separator: ","))
        let byName = Dictionary(uniqueKeysWithValues: result.fingerprints.map {
            (($0.path as NSString).lastPathComponent, $0)
        })
        check("指纹大小正确", byName["a.jpg"]?.size == 4)
        check("指纹 inode 非零", (byName["a.jpg"]?.fileNumber ?? 0) != 0)
        check("指纹修改时间非零", (byName["a.jpg"]?.modifiedAt ?? 0) > 0)
        check("结果按路径排序", result.fingerprints.map(\.path) == result.fingerprints.map(\.path).sorted())

        let missing = PhotoImportDirectoryScanner.scan(folder: root.appendingPathComponent("nope"))
        check("不存在的文件夹报错", missing.errorMessage != nil && missing.fingerprints.isEmpty)
    }

    // MARK: - 访问权限

    static func accessCheck() {
        let fm = FileManager.default
        let dir = makeTempDir("access")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
            try? fm.removeItem(at: dir)
        }

        let good = PhotoImportAccessCheck.check(path: dir.path)
        check("临时文件夹可读写", good.isUsable)
        check("可读写时没有错误文案", good.message == nil)

        let missing = PhotoImportAccessCheck.check(path: dir.appendingPathComponent("ghost").path)
        check("不存在的路径不可用", !missing.isUsable && !missing.exists)
        check("不存在路径给出原因", missing.message?.isEmpty == false)

        let file = dir.appendingPathComponent("f.jpg")
        write(file, "x")
        let fileCheck = PhotoImportAccessCheck.check(path: file.path)
        check("文件路径不是文件夹", fileCheck.exists && !fileCheck.isDirectory && !fileCheck.isUsable)

        try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        let readonly = PhotoImportAccessCheck.check(path: dir.path)
        check("只读文件夹可读但不可写", readonly.readable && !readonly.writable && !readonly.isUsable)
        check("只读文件夹给出原因", readonly.message?.isEmpty == false)
    }

    // MARK: - 记录文案

    static func recordSummary() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let trashed = PhotoImportRecord(fileName: "a.jpg", path: "/tmp/a.jpg", size: 1,
                                        finishedAt: now, imported: true, trashed: true)
        check("已导入并移入废纸篓的文案", trashed.summary == L10n.t("已导入，已移入废纸篓"))

        let kept = PhotoImportRecord(fileName: "b.jpg", path: "/tmp/b.jpg", size: 1,
                                     finishedAt: now, imported: true, trashed: false)
        check("已导入但保留源文件的文案", kept.summary == L10n.t("已导入，保留源文件"))

        let trashFailed = PhotoImportRecord(fileName: "c.jpg", path: "/tmp/c.jpg", size: 1,
                                            finishedAt: now, imported: true, trashed: false,
                                            detail: "trash failed")
        check("移入废纸篓失败显示原因", trashFailed.summary == "trash failed")

        let failure = PhotoImportRecord(fileName: "d.jpg", path: "/tmp/d.jpg", size: 1,
                                        finishedAt: now, imported: false, trashed: false,
                                        detail: "boom")
        check("导入失败带原因", failure.summary == L10n.f("导入失败：{0}", "boom"))

        check("文件大小格式化非空",
              !PhotoImportFormat.fileSize(1_500_000).isEmpty)
        check("负数大小不出错", PhotoImportFormat.fileSize(-5) == PhotoImportFormat.fileSize(0))
    }
}
