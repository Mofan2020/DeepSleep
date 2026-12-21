//
//  AppLogStore.swift
//  Deep Sleep
//
//  运行日志的磁盘存储。界面上那份日志以前只在内存里，退出应用就没了；
//  这里把同一条日志按 JSON Lines 追加到 `~/Library/Application Support/DeepSleep/logs/app.log`，
//  下次启动读回来，排查「昨天晚上的失败」不必重来一遍。
//
//  为什么不直接往 SleepController 里写文件：那份文件只被应用本体使用，
//  但读写规则（截断上限、坏行容错、原子重写）需要能单独测试。
//

import Foundation

/// 一条落盘的日志记录。字段名短，是为了 JSON Lines 每行小一点。
public struct AppLogStoredEntry: Codable, Equatable, Sendable {
    public var t: Double
    public var m: String
    public var e: Bool

    public var date: Date { Date(timeIntervalSince1970: t) }

    public init(t: Double, m: String, e: Bool) {
        self.t = t
        self.m = m
        self.e = e
    }

    public init(date: Date, text: String, isError: Bool) {
        self.t = date.timeIntervalSince1970
        self.m = text
        self.e = isError
    }
}

/// 追加式 JSON Lines 日志文件。
///
/// - 写：每条一行，追加到文件尾；追加失败不抛错（日志本身不能把主流程拖垮）。
/// - 读：逐行解码，坏行直接跳过 —— 上次写到一半断电不应该让整个日志读不出来。
/// - 裁剪：调用方按条数与天数裁剪后，用 `rewrite` 把留下的写回去。
public final class AppLogStore {

    /// 文件超过这个大小，`append` 返回 `false` 提示调用方做一次重写。
    /// 单行最长按几 KB 估，4 MB 能放几万条，平常不会碰到。
    public static let compactThreshold: UInt64 = 4 * 1024 * 1024

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// 应用默认位置。
    public static func defaultStore() -> AppLogStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        let dir = base.appendingPathComponent("DeepSleep/logs", isDirectory: true)
        return AppLogStore(fileURL: dir.appendingPathComponent("app.log"))
    }

    public var exists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path)
    }

    private var fileSize: UInt64 {
        let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
        return UInt64(values?.fileSize ?? 0)
    }

    /// 读回文件里的记录，并按条数与天数裁一遍（参数与界面上的保留策略一致）。
    /// 裁剪是「读的时候」做的：上次退出时没来得及重写也不会多出一堆旧记录。
    public func load(retentionCount: Int, retentionDays: Int, now: Date = Date()) -> [AppLogStoredEntry] {
        guard let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return [] }
        // 文件异常大时只读尾部：正常的裁剪逻辑不应该让它长到几 MB 以上，
        // 真到了这一步说明文件被别的东西改过或者裁剪一直失败，先保住最新的。
        var payload = data
        if data.count > Int(Self.compactThreshold) {
            payload = data.suffix(Int(Self.compactThreshold) / 2)
        }
        var entries: [AppLogStoredEntry] = []
        for line in payload.split(separator: 0x0A) {
            guard let decoded = try? JSONDecoder().decode(AppLogStoredEntry.self, from: Data(line)) else { continue }
            guard !decoded.m.isEmpty else { continue }
            entries.append(decoded)
        }
        // 如果读了尾部，第一行可能被截成半行，上面已按坏行跳过。
        entries.sort { $0.t < $1.t }

        var kept = entries
        if retentionDays > 0,
           let cutoff = Calendar.current.date(byAdding: .day, value: -retentionDays, to: now) {
            let cut = cutoff.timeIntervalSince1970
            kept = kept.filter { $0.t >= cut }
        }
        if retentionCount > 0, kept.count > retentionCount {
            kept = Array(kept.suffix(retentionCount))
        }
        return kept
    }

    /// 追加一条。返回 false 表示文件现在偏大，建议调用方用完整列表重写一次。
    @discardableResult
    public func append(_ entry: AppLogStoredEntry) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !fm.fileExists(atPath: fileURL.path) {
                guard fm.createFile(atPath: fileURL.path, contents: nil) else { return true }
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            }
            let encoder = JSONEncoder()
            var data = try encoder.encode(entry)
            data.append(0x0A)
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            // 日志落盘失败不影响应用运行；内存里的那份还在。
            return true
        }
        return fileSize <= Self.compactThreshold
    }

    /// 用给定记录整体重写（原子替换），用于裁剪和清空后的收尾。
    public func rewrite(_ entries: [AppLogStoredEntry]) {
        let fm = FileManager.default
        do {
            let dir = fileURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            var data = Data()
            for entry in entries {
                data.append(try encoder.encode(entry))
                data.append(0x0A)
            }
            try data.write(to: fileURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        } catch {
            // 同上：写不进去不能把应用拖垮。
        }
    }

    public func removeAll() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}
