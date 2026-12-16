//
//  CertificatePersistence.swift
//  Deep Sleep
//
//  证书工具的公开配置存档（certificates.json）：CA 与已签发证书的元数据、
//  公开 PEM 证书。私钥在钥匙串（CertificateKeychain.swift），不在这里。
//  原子写 + 解码失败先复制损坏备份，不覆盖原文件。
//

import Foundation

public protocol CertificateStoring: AnyObject {
    func load() -> CertificateArchive?
    @discardableResult
    func save(_ archive: CertificateArchive) -> Bool
}

public final class CertificateMemoryStore: CertificateStoring {

    public private(set) var archive: CertificateArchive?
    public private(set) var saveCount = 0
    public var failNextSave = false

    public init(archive: CertificateArchive? = nil) {
        self.archive = archive
    }

    public func load() -> CertificateArchive? { archive }

    @discardableResult
    public func save(_ archive: CertificateArchive) -> Bool {
        if failNextSave {
            failNextSave = false
            return false
        }
        self.archive = archive
        saveCount += 1
        return true
    }
}

public final class CertificatePersistence: CertificateStoring {

    public static let directoryEnvironmentKey = "DEEPSLEEP_CERTIFICATE_DIR"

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
    public private(set) var lastError: String?

    public init(directory: URL = CertificatePersistence.defaultDirectory,
                fileName: String = "certificates.json") {
        self.directory = directory
        self.fileName = fileName
    }

    public var fileURL: URL {
        directory.appendingPathComponent(fileName)
    }

    private static let maximumFileSize = 8 * 1024 * 1024

    public func load() -> CertificateArchive? {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return nil }
        if let attributes = try? manager.attributesOfItem(atPath: fileURL.path),
           let size = attributes[.size] as? NSNumber,
           size.intValue > Self.maximumFileSize {
            lastError = L10n.t("证书存档异常大，已跳过读取")
            quarantine(reason: "oversized")
            return nil
        }
        do {
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(CertificateArchive.self, from: data)
        } catch {
            lastError = L10n.f("证书存档读取失败：{0}", error.localizedDescription)
            quarantine(reason: "decode")
            return nil
        }
    }

    private func quarantine(reason: String) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: fileURL.path) else { return }
        let stamp = Int(Date().timeIntervalSince1970)
        let backup = directory.appendingPathComponent("\(fileName).broken-\(reason)-\(stamp)")
        try? manager.copyItem(at: fileURL, to: backup)
    }

    @discardableResult
    public func save(_ archive: CertificateArchive) -> Bool {
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(archive)
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
            return true
        } catch {
            lastError = L10n.f("证书存档写入失败：{0}", error.localizedDescription)
            return false
        }
    }
}
