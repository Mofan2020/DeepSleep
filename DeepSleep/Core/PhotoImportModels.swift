//
//  PhotoImportModels.swift
//  Deep Sleep
//
//  照片管理的纯逻辑：媒体类型判断、文件指纹、待处理追踪、监听账本、
//  存档结构与访问权限检查。不碰照片图库，也不发文件系统事件流 ——
//  服务层（PhotoImportService）把这些拼起来。
//
//  为什么单独拆出来：这些判定全部可以离线测（scripts/test-photo-import-policy.swift），
//  失败的样子（漏导入、重复导入、把已有文件当新文件导入）不会报错，
//  只能靠断言把规则钉死。
//

import Foundation
import UniformTypeIdentifiers

// MARK: - 媒体类型

/// 导入到「照片」时的资源类型。
public enum PhotoImportMediaKind: String, Codable, Sendable {
    case photo
    case video
}

// MARK: - 指纹

/// 一个媒体文件的指纹。
///
/// 只记路径不够：同名文件被删掉后又放进来一份，或者文件被替换/覆盖，
/// 只看路径会把新文件当成「已经处理过」而漏掉。`size` + `modifiedAt` + `fileNumber`
/// 三个一起，等价于「还是不是同一个文件」。
///
/// `modifiedAt` 存的是 Unix 时间戳（`TimeInterval`），不是 `Date` ——
/// 账本落盘再读回来时，ISO8601 会丢掉亚秒精度，指纹随每次启动变化，
/// 用户的所有旧文件都会被当成新文件重新导入一遍。
public struct PhotoImportFingerprint: Codable, Equatable, Hashable, Sendable {

    public var path: String
    public var size: Int64
    /// `contentModificationDate` 的 `timeIntervalSince1970`。
    public var modifiedAt: TimeInterval
    /// 文件系统 inode 号（`FileAttributeKey.systemFileNumber`）。读不到时为 0。
    public var fileNumber: UInt64

    public init(path: String,
                size: Int64,
                modifiedAt: TimeInterval,
                fileNumber: UInt64 = 0) {
        self.path = path
        self.size = size
        self.modifiedAt = modifiedAt
        self.fileNumber = fileNumber
    }

    /// 两个指纹是否指向同一份未改动过的文件。
    /// 修改时间用 1 毫秒容差比较，防止经 JSON 浮点读写后的极微小误差。
    public func isSameFile(as other: PhotoImportFingerprint) -> Bool {
        path == other.path
            && size == other.size
            && fileNumber == other.fileNumber
            && abs(modifiedAt - other.modifiedAt) < 0.001
    }
}

// MARK: - 策略

public enum PhotoImportPolicy {

    /// 按文件扩展名判断是不是可导入的照片 / 视频。
    ///
    /// 用 `UniformTypeIdentifiers` 而不是自己列扩展名：HEIC、RAW、Live Photo 的
    /// 各种后缀、以及以后系统新增的格式都由系统类型树判定，不会漏。
    public static func mediaKind(for url: URL) -> PhotoImportMediaKind? {
        guard !url.hasDirectoryPath else { return nil }
        let ext = url.pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return nil }
        if type.conforms(to: .image) { return .photo }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        return nil
    }

    public static func isSupportedMedia(_ url: URL) -> Bool {
        mediaKind(for: url) != nil
    }
}

// MARK: - 权限

/// 文件夹访问检查结果。
public struct PhotoImportFolderAccess: Equatable, Sendable {

    public var path: String
    public var exists: Bool
    public var isDirectory: Bool
    public var readable: Bool
    public var writable: Bool
    /// 权限不足时给人看的原因；可用时为 nil。
    public var message: String?

    public var isUsable: Bool { exists && isDirectory && readable && writable }

    public init(path: String,
                exists: Bool,
                isDirectory: Bool,
                readable: Bool,
                writable: Bool,
                message: String?) {
        self.path = path
        self.exists = exists
        self.isDirectory = isDirectory
        self.readable = readable
        self.writable = writable
        self.message = message
    }
}

public enum PhotoImportAccessCheck {

    /// 检查文件夹的读取与写入权限。
    ///
    /// 可读性用真实的目录列举判断 —— macOS 的 TCC 对「受保护位置」
    /// 是列目录时才报 EPERM，`fileExists` 只查元数据仍会成功，
    /// 只看 `fileExists` 会把没权限的文件夹显示成「可用」。
    public static func check(path: String) -> PhotoImportFolderAccess {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: path, isDirectory: &isDir)
        guard exists else {
            return PhotoImportFolderAccess(path: path, exists: false, isDirectory: false,
                                           readable: false, writable: false,
                                           message: L10n.t("所选文件夹不存在"))
        }
        guard isDir.boolValue else {
            return PhotoImportFolderAccess(path: path, exists: true, isDirectory: false,
                                           readable: false, writable: false,
                                           message: L10n.t("所选路径不是文件夹"))
        }

        let readable = (try? fm.contentsOfDirectory(atPath: path)) != nil
        let writable = fm.isWritableFile(atPath: path)

        var message: String?
        if !readable && !writable {
            message = L10n.t("没有这个文件夹的读取与写入权限，请在系统设置 → 隐私与安全性 → 文件与文件夹中允许 Deep Sleep 访问。")
        } else if !readable {
            message = L10n.t("没有读取这个文件夹的权限，请在系统设置 → 隐私与安全性 → 文件与文件夹中允许 Deep Sleep 访问。")
        } else if !writable {
            message = L10n.t("没有写入这个文件夹的权限，导入后无法把已导入的文件移到废纸篓。")
        }
        return PhotoImportFolderAccess(path: path, exists: true, isDirectory: true,
                                       readable: readable, writable: writable, message: message)
    }
}

/// 「照片」图库权限（只要写入权限，不需要读整个图库）。
public enum PhotoImportPhotosPermission: String, Equatable, Sendable {
    case notDetermined
    case denied
    case restricted
    case authorized
    case limited
    case unknown

    /// 能否往「照片」图库里新建资源。
    public var canImport: Bool { self == .authorized || self == .limited }

    public var label: String {
        switch self {
        case .authorized:    return L10n.t("已授权写入照片图库")
        case .limited:       return L10n.t("已授权（有限访问）")
        case .denied:        return L10n.t("已拒绝，需要在系统设置中允许")
        case .restricted:    return L10n.t("受系统限制，无法授权")
        case .notDetermined: return L10n.t("尚未授权")
        case .unknown:       return L10n.t("权限状态未知")
        }
    }
}

// MARK: - 扫描结果

public struct PhotoImportScanResult: Equatable, Sendable {
    public var fingerprints: [PhotoImportFingerprint]
    /// 遍历中遇到的第一个错误（权限不足、文件夹消失等）。
    public var errorMessage: String?

    public init(fingerprints: [PhotoImportFingerprint] = [], errorMessage: String? = nil) {
        self.fingerprints = fingerprints
        self.errorMessage = errorMessage
    }
}

// MARK: - 目录扫描

public enum PhotoImportDirectoryScanner {

    /// 递归遍历文件夹，返回所有照片 / 视频文件的指纹。
    ///
    /// 跳过隐藏文件与隐藏目录（.DS_Store、.Trash 之类），跳过包目录
    /// 内部（.photoslibrary、.app 等不进去），跳过符号链接（防止目录环）。
    public static func scan(folder: URL) -> PhotoImportScanResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            return PhotoImportScanResult(errorMessage: L10n.t("文件夹不存在或已被移走"))
        }

        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey]
        var firstError: String?
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in
                if firstError == nil { firstError = error.localizedDescription }
                return true
            }
        ) else {
            return PhotoImportScanResult(errorMessage: L10n.t("无法读取文件夹内容"))
        }

        var out: [PhotoImportFingerprint] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true else { continue }
            guard PhotoImportPolicy.isSupportedMedia(url) else { continue }

            let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let modifiedAt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let fileNumber = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            out.append(PhotoImportFingerprint(path: url.path,
                                              size: size,
                                              modifiedAt: modifiedAt,
                                              fileNumber: fileNumber))
        }
        out.sort { $0.path < $1.path }
        return PhotoImportScanResult(fingerprints: out, errorMessage: firstError)
    }
}

// MARK: - 待处理追踪

/// 记录刚发现但还没稳定的文件：拷贝中的文件大小还会变，不能一出现就导入。
///
/// 规则：同一个指纹连续两次扫描一致，且距第一次看到已经过了 `settleSeconds`，
/// 才算「可导入」。中途大小 / 修改时间变了就重新计时。
public struct PhotoImportCandidateTracker: Sendable {

    public struct Pending: Equatable, Sendable {
        public var fingerprint: PhotoImportFingerprint
        public var firstSeenAt: Date

        public init(fingerprint: PhotoImportFingerprint, firstSeenAt: Date) {
            self.fingerprint = fingerprint
            self.firstSeenAt = firstSeenAt
        }
    }

    public private(set) var pending: [String: Pending] = [:]

    public init() {}

    /// 传入本次扫描里「账本中没有的新文件」，返回本次可以交给导入器的文件。
    public mutating func observe(_ fingerprints: [PhotoImportFingerprint],
                                 now: Date,
                                 settleSeconds: TimeInterval) -> [PhotoImportFingerprint] {
        let currentPaths = Set(fingerprints.map(\.path))
        pending = pending.filter { currentPaths.contains($0.key) }

        var stable: [PhotoImportFingerprint] = []
        for fp in fingerprints.sorted(by: { $0.path < $1.path }) {
            if let prev = pending[fp.path], prev.fingerprint.isSameFile(as: fp) {
                if settleSeconds <= 0 || now.timeIntervalSince(prev.firstSeenAt) >= settleSeconds {
                    stable.append(fp)
                    pending.removeValue(forKey: fp.path)
                }
            } else {
                pending[fp.path] = Pending(fingerprint: fp, firstSeenAt: now)
            }
        }
        return stable
    }

    public mutating func reset() {
        pending.removeAll()
    }
}

// MARK: - 账本

public enum PhotoImportLedgerState: String, Codable, Sendable {
    /// 开始监听前就已经在文件夹里，按约定不导入。
    case existing
    /// 已导入并已移入废纸篓（或移入失败但已导入）。
    case imported
    /// 已导入，源文件按设置保留在文件夹里。
    case kept
    /// 尝试导入失败。
    case failed
}

public struct PhotoImportLedgerEntry: Codable, Equatable, Sendable {

    public var path: String
    public var size: Int64
    public var modifiedAt: TimeInterval
    public var fileNumber: UInt64
    public var state: PhotoImportLedgerState
    public var recordedAt: Date

    public init(fingerprint: PhotoImportFingerprint,
                state: PhotoImportLedgerState,
                recordedAt: Date) {
        self.path = fingerprint.path
        self.size = fingerprint.size
        self.modifiedAt = fingerprint.modifiedAt
        self.fileNumber = fingerprint.fileNumber
        self.state = state
        self.recordedAt = recordedAt
    }

    public func matches(_ fingerprint: PhotoImportFingerprint) -> Bool {
        fingerprint.isSameFile(as: PhotoImportFingerprint(path: path,
                                                          size: size,
                                                          modifiedAt: modifiedAt,
                                                          fileNumber: fileNumber))
    }

    public var fingerprint: PhotoImportFingerprint {
        PhotoImportFingerprint(path: path, size: size, modifiedAt: modifiedAt, fileNumber: fileNumber)
    }
}

// MARK: - 最近记录

public struct PhotoImportRecord: Codable, Identifiable, Equatable, Sendable {

    public var id: UUID
    public var fileName: String
    public var path: String
    public var size: Int64
    public var finishedAt: Date
    public var imported: Bool
    public var trashed: Bool
    /// 移入废纸篓失败或导入失败时的原因。
    public var detail: String?

    public init(id: UUID = UUID(),
                fileName: String,
                path: String,
                size: Int64,
                finishedAt: Date,
                imported: Bool,
                trashed: Bool,
                detail: String? = nil) {
        self.id = id
        self.fileName = fileName
        self.path = path
        self.size = size
        self.finishedAt = finishedAt
        self.imported = imported
        self.trashed = trashed
        self.detail = detail
    }

    /// 界面上一行说明。
    public var summary: String {
        if imported {
            if let detail, !detail.isEmpty { return detail }
            return trashed ? L10n.t("已导入，已移入废纸篓") : L10n.t("已导入，保留源文件")
        }
        if let detail, !detail.isEmpty {
            return L10n.f("导入失败：{0}", detail)
        }
        return L10n.t("导入失败")
    }
}

// MARK: - 存档

public struct PhotoImportArchive: Codable, Equatable, Sendable {

    public static let currentVersion = 2
    public static let maximumRecords = 200
    public static let maximumProcessedLedgerEntries = 500
    /// 导入记录每页条数（界面分页用）。
    public static let recordsPageSize = 20

    public var version: Int
    /// 监听的文件夹列表（可多个）。
    public var folderPaths: [String]
    /// 兼容旧接口 / 旧存档：第一监听文件夹。
    public var folderPath: String? {
        get { folderPaths.first }
        set {
            if let newValue {
                if !folderPaths.contains(newValue) { folderPaths.insert(newValue, at: 0) }
            } else {
                folderPaths = []
            }
        }
    }
    public var moveToTrash: Bool
    /// 退出前是否在监听；应用启动时据此恢复监听。
    public var watchingWasActive: Bool
    public var totalImported: Int
    public var ledger: [String: PhotoImportLedgerEntry]
    public var records: [PhotoImportRecord]

    public init(version: Int = PhotoImportArchive.currentVersion,
                folderPath: String? = nil,
                folderPaths: [String]? = nil,
                moveToTrash: Bool = true,
                watchingWasActive: Bool = false,
                totalImported: Int = 0,
                ledger: [String: PhotoImportLedgerEntry] = [:],
                records: [PhotoImportRecord] = []) {
        self.version = version
        if let folderPaths {
            self.folderPaths = folderPaths
        } else if let folderPath {
            self.folderPaths = [folderPath]
        } else {
            self.folderPaths = []
        }
        self.moveToTrash = moveToTrash
        self.watchingWasActive = watchingWasActive
        self.totalImported = totalImported
        self.ledger = ledger
        self.records = records
    }

    private enum CodingKeys: String, CodingKey {
        case version, folderPath, folderPaths, moveToTrash, watchingWasActive, totalImported, ledger, records
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        let paths = try container.decodeIfPresent([String].self, forKey: .folderPaths)
        let legacy = try container.decodeIfPresent(String.self, forKey: .folderPath)
        folderPaths = paths ?? legacy.map { [$0] } ?? []
        moveToTrash = try container.decodeIfPresent(Bool.self, forKey: .moveToTrash) ?? true
        watchingWasActive = try container.decodeIfPresent(Bool.self, forKey: .watchingWasActive) ?? false
        totalImported = try container.decodeIfPresent(Int.self, forKey: .totalImported) ?? 0
        ledger = try container.decodeIfPresent([String: PhotoImportLedgerEntry].self, forKey: .ledger) ?? [:]
        records = try container.decodeIfPresent([PhotoImportRecord].self, forKey: .records) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encode(folderPaths, forKey: .folderPaths)
        // 旧版只认 folderPath：把第一个写进去，回退到旧版本时仍能继续监听一个文件夹。
        try container.encode(folderPaths.first, forKey: .folderPath)
        try container.encode(moveToTrash, forKey: .moveToTrash)
        try container.encode(watchingWasActive, forKey: .watchingWasActive)
        try container.encode(totalImported, forKey: .totalImported)
        try container.encode(ledger, forKey: .ledger)
        try container.encode(records, forKey: .records)
    }

    /// 追加一条记录（最新的在最前面），并限制总条数。
    public mutating func addRecord(_ record: PhotoImportRecord) {
        records.insert(record, at: 0)
        if records.count > Self.maximumRecords {
            records.removeLast(records.count - Self.maximumRecords)
        }
    }

    /// 已处理（非 `existing`）的账本条目过多时，丢掉最旧的。
    /// 基线条目（existing）不裁：它们代表开始监听前的旧文件，
    /// 裁掉就会被当成新文件重新导入。
    public mutating func pruneProcessedLedger() {
        let processed = ledger.filter { $0.value.state != .existing }
        guard processed.count > Self.maximumProcessedLedgerEntries else { return }
        let overflow = processed.count - Self.maximumProcessedLedgerEntries
        let oldest = processed.sorted { $0.value.recordedAt < $1.value.recordedAt }.prefix(overflow)
        for (path, _) in oldest {
            ledger.removeValue(forKey: path)
        }
    }
}

// MARK: - 格式辅助

public enum PhotoImportFormat {

    /// 人类可读的文件大小。
    public static func fileSize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
    }
}
