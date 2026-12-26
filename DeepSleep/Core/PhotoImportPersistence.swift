//
//  PhotoImportPersistence.swift
//  Deep Sleep
//
//  照片管理的落盘层：监听文件夹、移入废纸篓设置、已处理账本与最近记录，
//  一个 JSON 文件（Application Support/DeepSleep/photo-import.json）。
//
//  与 MiniUptimePersistence 同一套约定：
//   - 原子写入（.atomic），避免进程被杀留下半个文件；
//   - 读不出来时先复制一份 *.broken-<原因>-<时间戳> 再返回 nil；
//   - 测试用内存实现或临时目录，不碰用户的真实配置。
//

import Foundation

// MARK: - 存储协议

public protocol PhotoImportStoring: AnyObject {
    func load() -> PhotoImportArchive?
    @discardableResult
    func save(_ archive: PhotoImportArchive) -> Bool
}

/// 内存实现。测试用，不写盘。
public final class PhotoImportMemoryStore: PhotoImportStoring {

    public private(set) var archive: PhotoImportArchive?
    public private(set) var saveCount = 0
    public var failNextSave = false

    public init(archive: PhotoImportArchive? = nil) {
        self.archive = archive
    }

    public func load() -> PhotoImportArchive? { archive }

    @discardableResult
    public func save(_ archive: PhotoImportArchive) -> Bool {
        if failNextSave {
            failNextSave = false
            return false
        }
        self.archive = archive
        saveCount += 1
        return true
    }
}

// MARK: - 文件存储

public final class PhotoImportPersistence: PhotoImportStoring {

    /// 把默认目录整体挪走的环境变量。测试与调试用。
    public static let directoryEnvironmentKey = "DEEPSLEEP_PHOTOIMPORT_DIR"

    public static var defaultDirectory: URL {
        if let override = ProcessInfo.processInfo.environment[directoryEnvironmentKey],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("DeepSleep", isDirectory: true)
    }

    public let directory: URL
    public let fileName: String

    /// 最近一次读写的错误描述。界面可据此说明保存失败。
    public private(set) var lastError: String?

    public init(directory: URL = PhotoImportPersistence.defaultDirectory,
                fileName: String = "photo-import.json") {
        self.directory = directory
        self.fileName = fileName
    }

    public var fileURL: URL {
        directory.appendingPathComponent(fileName)
    }

    /// 正常大小只有几十 KB；超过 8 MB 只可能是坏文件。
    private static let maximumFileSize = 8 * 1024 * 1024

    public func load() -> PhotoImportArchive? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return nil }

        if let attributes = try? fm.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue > Self.maximumFileSize {
            lastError = L10n.t("照片管理存档异常大，已跳过读取")
            quarantine(reason: "oversized")
            return nil
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .secondsSince1970
            let archive = try decoder.decode(PhotoImportArchive.self, from: data)
            return archive
        } catch {
            lastError = L10n.f("照片管理存档读取失败：{0}", error.localizedDescription)
            quarantine(reason: "decode")
            return nil
        }
    }

    @discardableResult
    public func save(_ archive: PhotoImportArchive) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .secondsSince1970
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(archive)
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
            return true
        } catch {
            lastError = L10n.f("照片管理存档写入失败：{0}", error.localizedDescription)
            return false
        }
    }

    private func quarantine(reason: String) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = directory.appendingPathComponent("\(fileName).broken-\(reason)-\(stamp)")
        try? fm.copyItem(at: fileURL, to: backup)
    }
}
