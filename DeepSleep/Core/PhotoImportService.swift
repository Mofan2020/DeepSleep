//
//  PhotoImportService.swift
//  Deep Sleep
//
//  照片管理：监听一个文件夹（含子文件夹），把新出现的图片 / 视频
//  静默导入系统「照片」图库；按用户设置把已导入成功的源文件移到废纸篓。
//
//  ## 流程
//
//  1. 用户选文件夹 → 立即检查读权限 / 写权限（`PhotoImportAccessCheck`）。
//  2. 开始监听时把当时文件夹里的媒体记进账本（existing），不导入。
//  3. FSEvents 监听目录树的一切变动 → 去抖后扫描整棵目录树。
//  4. 不在账本里（或指纹变化）的媒体进入待处理队列；连续两次扫描一致、
//     且稳定超过 `settleSeconds` 才交给导入器（避免导入拷贝到一半的文件）。
//  5. 导入成功 → 按 `moveToTrash` 决定是否把源文件移到废纸篓 → 记账本。
//     导入失败也记账本（reason = failed），不反复重试同一个坏文件。
//
//  ## 导入是「静默」的
//
//  导入成功后不弹窗、不弹通知。所有结果写进页面上的「最近记录」与运行日志，
//  用户想查随时能查到。
//

import Foundation
import Combine
import CoreServices
import Photos

// MARK: - 注入类型

/// 导入一个媒体文件。默认真实实现写进系统「照片」；测试里换成假实现。
public typealias PhotoImportHandler = @MainActor (URL, PhotoImportMediaKind) async -> PhotoImportImportOutcome

/// 读取当前照片图库权限（不弹窗）。
public typealias PhotoImportPhotosAuthorizationProvider = @MainActor () -> PhotoImportPhotosPermission

/// 请求照片图库权限（第一次会弹出系统授权框）。
public typealias PhotoImportPhotosAuthorizationRequester = @MainActor () async -> PhotoImportPhotosPermission

/// 把文件移到废纸篓。默认走 `FileManager.trashItem`；测试里换成移到临时目录。
public typealias PhotoImportTrashHandler = @MainActor (URL) throws -> Void

/// 一次导入的结果。
public enum PhotoImportImportOutcome: Equatable, Sendable {
    case succeeded
    case failed(String)
}

// MARK: - 照片图库适配

/// 系统「照片」图库入口。单独一层，服务本身可以注入假实现做无头测试。
public enum PhotoImportPhotoLibrary {

    public static func permission(from status: PHAuthorizationStatus) -> PhotoImportPhotosPermission {
        switch status {
        case .authorized:   return .authorized
        case .limited:      return .limited
        case .denied:       return .denied
        case .restricted:   return .restricted
        case .notDetermined: return .notDetermined
        @unknown default:   return .unknown
        }
    }

    /// 当前写入权限（只查 `.addOnly`，不要求读取整个图库）。
    public static func currentAuthorization() -> PhotoImportPhotosPermission {
        permission(from: PHPhotoLibrary.authorizationStatus(for: .addOnly))
    }

    /// 请求写入权限。已决定过的情况系统直接返回当前状态，不会再弹窗。
    public static func requestAuthorization() async -> PhotoImportPhotosPermission {
        await withCheckedContinuation { (continuation: CheckedContinuation<PhotoImportPhotosPermission, Never>) in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: permission(from: status))
            }
        }
    }

    /// 把文件导入「照片」图库的默认位置（不指定相簿，即「最近项目」/ 图库）。
    /// 用 `shouldMoveFile = false` 复制进图库，源文件由服务层决定是否移入废纸篓。
    public static func importMedia(url: URL, kind: PhotoImportMediaKind) async -> PhotoImportImportOutcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<PhotoImportImportOutcome, Never>) in
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                switch kind {
                case .photo:
                    request.addResource(with: .photo, fileURL: url, options: options)
                case .video:
                    request.addResource(with: .video, fileURL: url, options: options)
                }
            }, completionHandler: { success, error in
                if success {
                    continuation.resume(returning: .succeeded)
                } else {
                    let message = error?.localizedDescription ?? L10n.t("照片图库没有完成导入")
                    continuation.resume(returning: .failed(message))
                }
            })
        }
    }
}

// MARK: - 服务

@MainActor
public final class PhotoImportService: ObservableObject {

    public static let shared = PhotoImportService()

    // MARK: 对外状态

    /// 所有监听中的文件夹路径（可同时监听多个）。
    @Published public private(set) var folderPaths: [String] = []
    /// 兼容旧接口：第一个监听的文件夹。
    public var folderPath: String? { folderPaths.first }
    /// 每个文件夹最近一次权限检查结果。
    @Published public private(set) var folderAccesses: [String: PhotoImportFolderAccess] = [:]
    /// 是否正在监听。
    @Published public private(set) var isWatching = false
    /// 导入成功后是否把源文件移到废纸篓。
    @Published public private(set) var moveToTrash = true
    /// 最近的导入 / 失败记录（最新在前）。
    @Published public private(set) var records: [PhotoImportRecord] = []
    /// 累计成功导入的文件数。
    @Published public private(set) var totalImported = 0
    /// 已记住的账本条目数。
    @Published public private(set) var ledgerCount = 0
    /// 最近一次文件夹权限检查结果。
    @Published public private(set) var folderAccess: PhotoImportFolderAccess?
    /// 当前照片图库权限。
    @Published public private(set) var photosPermission: PhotoImportPhotosPermission = .notDetermined
    /// 是否正在扫描 / 处理文件。
    @Published public private(set) var isScanning = false
    /// 最近一次错误，界面上直接显示。
    @Published public private(set) var lastError: String?
    /// 状态文案（正在监听 / 已停止 / 提示）。
    @Published public private(set) var statusMessage: String = ""

    /// 运行日志出口，由 AppDelegate 接到 SleepController。测试里不设置。
    public var onLog: ((String, Bool) -> Void)?

    // MARK: 内部

    private let store: PhotoImportStoring
    private let importHandler: PhotoImportHandler
    private let authorizationProvider: PhotoImportPhotosAuthorizationProvider
    private let authorizationRequester: PhotoImportPhotosAuthorizationRequester
    private let trashHandler: PhotoImportTrashHandler
    private let now: () -> Date
    private let settleSeconds: TimeInterval
    private let fileWatchingEnabled: Bool

    private var archive = PhotoImportArchive()
    private var didLoad = false
    private var tracker = PhotoImportCandidateTracker()
    private var scanTask: Task<Void, Never>?
    private var rescanPending = false
    private var eventStream: FSEventStreamRef?
    private let eventQueue = DispatchQueue(label: "com.skyc8266.deepsleep.photoimport.events")

    // MARK: 初始化

    public init(
        store: PhotoImportStoring? = nil,
        importHandler: PhotoImportHandler? = nil,
        authorizationProvider: PhotoImportPhotosAuthorizationProvider? = nil,
        authorizationRequester: PhotoImportPhotosAuthorizationRequester? = nil,
        trashHandler: PhotoImportTrashHandler? = nil,
        now: @escaping () -> Date = { Date() },
        settleSeconds: TimeInterval = 1.0,
        fileWatchingEnabled: Bool = true
    ) {
        self.store = store ?? PhotoImportPersistence()
        self.importHandler = importHandler ?? PhotoImportPhotoLibrary.importMedia
        self.authorizationProvider = authorizationProvider ?? PhotoImportPhotoLibrary.currentAuthorization
        self.authorizationRequester = authorizationRequester ?? PhotoImportPhotoLibrary.requestAuthorization
        self.trashHandler = trashHandler ?? { url in
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
        self.now = now
        self.settleSeconds = settleSeconds
        self.fileWatchingEnabled = fileWatchingEnabled
    }

    // MARK: 读取存档

    public func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        if let loaded = store.load() {
            archive = loaded
        }
        applyArchive()
        photosPermission = authorizationProvider()
        var accesses: [String: PhotoImportFolderAccess] = [:]
        for path in archive.folderPaths {
            accesses[path] = PhotoImportAccessCheck.check(path: path)
        }
        folderAccesses = accesses
        folderAccess = archive.folderPaths.first.flatMap { accesses[$0] }
    }

    private func applyArchive() {
        folderPaths = archive.folderPaths
        moveToTrash = archive.moveToTrash
        records = archive.records
        totalImported = archive.totalImported
        ledgerCount = archive.ledger.count
        if archive.folderPaths.isEmpty {
            statusMessage = L10n.t("还没有选择监听文件夹")
        } else if !isWatching {
            statusMessage = L10n.t("未监听")
        }
    }

    @discardableResult
    private func persist() -> Bool {
        archive.version = PhotoImportArchive.currentVersion
        let ok = store.save(archive)
        if !ok {
            lastError = L10n.t("照片管理配置保存失败")
            onLog?("照片管理：配置保存失败", true)
        }
        ledgerCount = archive.ledger.count
        return ok
    }

    // MARK: 权限

    /// 检查指定文件夹的访问权限并更新界面状态（不发事件、不改配置）。
    @discardableResult
    public func checkFolder(path: String) -> PhotoImportFolderAccess {
        loadIfNeeded()
        let standardized = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        let access = PhotoImportAccessCheck.check(path: standardized)
        folderAccesses[standardized] = access
        folderAccess = access
        return access
    }

    /// 重新读取当前照片图库权限（不弹窗）。
    public func refreshPhotosPermission() {
        loadIfNeeded()
        photosPermission = authorizationProvider()
    }

    /// 请求照片图库写入权限（第一次会弹系统授权框）。
    @discardableResult
    public func requestPhotosAuthorization() async -> PhotoImportPhotosPermission {
        loadIfNeeded()
        photosPermission = await authorizationRequester()
        if photosPermission.canImport {
            lastError = nil
            scheduleScan(delay: 0.1)
        }
        onLog?("照片管理：照片图库权限 → \(photosPermission.rawValue)", !photosPermission.canImport)
        return photosPermission
    }

    // MARK: 开始 / 停止监听

    /// 启动时恢复上次的监听（不重新做基线，应用关闭期间新增的文件也会被导入）。
    public func restoreAfterLaunch() {
        loadIfNeeded()
        guard archive.watchingWasActive, !archive.folderPaths.isEmpty else { return }
        var usable: [String] = []
        var firstMessage: String?
        for path in archive.folderPaths {
            let access = PhotoImportAccessCheck.check(path: path)
            folderAccesses[path] = access
            if access.isUsable {
                usable.append(path)
            } else if firstMessage == nil {
                firstMessage = access.message ?? L10n.f("文件夹不可用：{0}", path)
            }
        }
        guard !usable.isEmpty else {
            archive.watchingWasActive = false
            _ = persist()
            statusMessage = firstMessage ?? L10n.t("上次监听的文件夹不可用")
            return
        }
        lastError = firstMessage
        beginWatching(paths: usable)
        // 应用关闭期间放进去的文件：扫描一遍。
        scheduleScan(delay: 0.2)
    }

    /// 添加一个监听文件夹：检查权限 → 对新文件夹做基线 → 开始监听所有文件夹。
    /// 已经监听其他文件夹时不会清空它们的账本与记录。
    @discardableResult
    public func startWatching(folderPath: String) async -> Bool {
        loadIfNeeded()
        let standardized = URL(fileURLWithPath: folderPath).resolvingSymlinksInPath().standardizedFileURL.path
        let access = PhotoImportAccessCheck.check(path: standardized)
        folderAccesses[standardized] = access
        folderAccess = access
        guard access.isUsable else {
            lastError = access.message ?? L10n.t("无法访问所选文件夹")
            statusMessage = lastError ?? ""
            onLog?("照片管理：无法监听 \(standardized)：\(access.message ?? "权限不足")", true)
            return false
        }

        stopEventStream()
        let isNewFolder = !archive.folderPaths.contains(standardized)
        if isNewFolder {
            archive.folderPaths.append(standardized)
            // 基线：新加入监听时已经在文件夹里的媒体只记账、不导入。
            let scan = await Task.detached(priority: .utility) {
                PhotoImportDirectoryScanner.scan(folder: URL(fileURLWithPath: standardized))
            }.value
            let stamp = now()
            for fp in scan.fingerprints {
                if archive.ledger[fp.path]?.matches(fp) != true {
                    archive.ledger[fp.path] = PhotoImportLedgerEntry(fingerprint: fp, state: .existing, recordedAt: stamp)
                }
            }
            if let error = scan.errorMessage {
                lastError = L10n.f("扫描文件夹失败：{0}", error)
            } else {
                lastError = nil
            }
        }
        archive.moveToTrash = moveToTrash
        isWatching = true
        archive.watchingWasActive = true
        applyArchive()
        _ = persist()

        photosPermission = authorizationProvider()
        if photosPermission == .notDetermined {
            photosPermission = await authorizationRequester()
        }
        if !photosPermission.canImport {
            lastError = L10n.t("需要照片图库的写入权限才能导入，请在系统设置 → 隐私与安全性 → 照片中允许 Deep Sleep，然后点「请求照片图库权限」。")
        }

        startEventStream(paths: accessibleFolderPaths())
        statusMessage = L10n.f("正在监听 {0} 个文件夹，新放入的图片与视频会自动导入", archive.folderPaths.count)
        onLog?("照片管理：开始监听 \(standardized)（共 \(archive.folderPaths.count) 个文件夹）", false)
        return true
    }

    /// 移除一个监听文件夹（不删除已导入记录与账单里的对应条目）。
    public func removeFolder(path: String) {
        loadIfNeeded()
        let standardized = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
        archive.folderPaths.removeAll { $0 == standardized }
        folderAccesses.removeValue(forKey: standardized)
        folderAccess = archive.folderPaths.first.flatMap { folderAccesses[$0] }
        if archive.folderPaths.isEmpty {
            stopEventStream()
            scanTask?.cancel()
            scanTask = nil
            isWatching = false
            archive.watchingWasActive = false
            statusMessage = L10n.t("已停止监听")
        } else if isWatching {
            startEventStream(paths: accessibleFolderPaths())
            statusMessage = L10n.f("正在监听 {0} 个文件夹，新放入的图片与视频会自动导入", archive.folderPaths.count)
        }
        applyArchive()
        _ = persist()
        onLog?("照片管理：移除监听文件夹 \(standardized)", false)
    }

    /// 停止监听（保留文件夹列表，下次可一键重新开始）。
    public func stopWatching() {
        loadIfNeeded()
        stopEventStream()
        scanTask?.cancel()
        scanTask = nil
        isWatching = false
        archive.watchingWasActive = false
        _ = persist()
        statusMessage = L10n.t("已停止监听")
        if !archive.folderPaths.isEmpty {
            onLog?("照片管理：停止监听 \(archive.folderPaths.joined(separator: "、"))", false)
        }
    }

    /// 停止监听后重新开始监听已有文件夹（不重做基线，沿用已记录的账本）。
    /// 停止期间放进文件夹的文件也会被扫描导入。界面上的「开始监听」按钮走这里。
    @discardableResult
    public func resumeWatching() -> Bool {
        loadIfNeeded()
        guard !archive.folderPaths.isEmpty else { return false }
        var usable: [String] = []
        var firstMessage: String?
        for path in archive.folderPaths {
            let access = PhotoImportAccessCheck.check(path: path)
            folderAccesses[path] = access
            if access.isUsable {
                usable.append(path)
            } else if firstMessage == nil {
                firstMessage = access.message ?? L10n.f("文件夹不可用：{0}", path)
            }
        }
        guard !usable.isEmpty else {
            lastError = firstMessage ?? L10n.t("没有可用的监听文件夹")
            statusMessage = lastError ?? ""
            return false
        }
        lastError = firstMessage
        photosPermission = authorizationProvider()
        beginWatching(paths: usable)
        if firstMessage == nil && !photosPermission.canImport {
            lastError = L10n.t("需要照片图库的写入权限才能导入，请在系统设置 → 隐私与安全性 → 照片中允许 Deep Sleep，然后点「请求照片图库权限」。")
        }
        // 停止监听期间放入的文件：扫描一遍。
        scheduleScan(delay: 0.2)
        return true
    }

    /// 恢复监听（只开事件流，不重做基线；存档里已有账本）。
    private func beginWatching(paths: [String]) {
        archive.watchingWasActive = true
        archive.moveToTrash = moveToTrash
        isWatching = true
        applyArchive()
        _ = persist()
        startEventStream(paths: paths)
        statusMessage = L10n.f("正在监听 {0} 个文件夹，新放入的图片与视频会自动导入", paths.count)
        onLog?("照片管理：恢复监听 \(paths.joined(separator: "、"))", false)
    }

    // MARK: 设置

    public func setMoveToTrash(_ on: Bool) {
        loadIfNeeded()
        guard moveToTrash != on else { return }
        moveToTrash = on
        archive.moveToTrash = on
        _ = persist()
        onLog?("照片管理：导入成功后\(on ? "移入废纸篓" : "保留源文件")", false)
    }

    public func clearRecords() {
        loadIfNeeded()
        archive.records = []
        records = []
        _ = persist()
    }

    // MARK: 事件流

    private func accessibleFolderPaths() -> [String] {
        var usable: [String] = []
        for path in archive.folderPaths {
            let access = PhotoImportAccessCheck.check(path: path)
            folderAccesses[path] = access
            if access.isUsable { usable.append(path) }
        }
        return usable
    }

    private func startEventStream(paths: [String]) {
        stopEventStream()
        guard fileWatchingEnabled, !paths.isEmpty else { return }
        var context = FSEventStreamContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            let service = Unmanaged<PhotoImportService>.fromOpaque(info).takeUnretainedValue()
            Task { @MainActor in
                service.handleFileSystemEvent()
            }
        }
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagWatchRoot
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            paths as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.35,
            flags
        ) else {
            lastError = L10n.t("无法启动文件夹监听（FSEvents 创建失败）")
            onLog?("照片管理：FSEvents 创建失败 \(paths.joined(separator: "、"))", true)
            return
        }
        FSEventStreamSetDispatchQueue(stream, eventQueue)
        FSEventStreamStart(stream)
        eventStream = stream
    }

    private func stopEventStream() {
        guard let stream = eventStream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        eventStream = nil
    }

    private func handleFileSystemEvent() {
        guard isWatching else { return }
        scheduleScan()
    }

    private func scheduleScan(delay: TimeInterval = 0.35) {
        scanTask?.cancel()
        scanTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled else { return }
            await self?.scanAndProcess()
        }
    }

    // MARK: 扫描与导入

    /// 扫描整个被监听文件夹并处理稳定下来的新文件。
    /// 事件流回调与测试都走这里；也可以由界面上的「立即扫描」触发。
    public func scanAndProcess() async {
        loadIfNeeded()
        guard isWatching, !folderPaths.isEmpty else { return }
        if isScanning {
            rescanPending = true
            return
        }
        isScanning = true
        defer {
            isScanning = false
            if rescanPending {
                rescanPending = false
                scheduleScan(delay: 0.1)
            }
        }

        var fresh: [PhotoImportFingerprint] = []
        for folder in folderPaths {
            let url = URL(fileURLWithPath: folder)
            let scan = await Task.detached(priority: .utility) {
                PhotoImportDirectoryScanner.scan(folder: url)
            }.value
            let access = PhotoImportAccessCheck.check(path: folder)
            folderAccesses[folder] = access
            if let error = scan.errorMessage {
                lastError = L10n.f("扫描文件夹失败：{0}", error)
                continue
            }
            for fp in scan.fingerprints {
                if let entry = archive.ledger[fp.path], entry.matches(fp) { continue }
                fresh.append(fp)
            }
        }
        folderAccess = folderPaths.first.flatMap { folderAccesses[$0] }

        photosPermission = authorizationProvider()
        guard photosPermission.canImport else {
            lastError = L10n.t("需要照片图库的写入权限才能导入，请在系统设置 → 隐私与安全性 → 照片中允许 Deep Sleep，然后点「请求照片图库权限」。")
            return
        }

        let stable = tracker.observe(fresh, now: now(), settleSeconds: settleSeconds)
        guard !stable.isEmpty else { return }

        if lastError != nil { lastError = nil }
        for fp in stable {
            guard isWatching else { break }
            await process(fp)
        }
    }

    private func process(_ fp: PhotoImportFingerprint) async {
        let url = URL(fileURLWithPath: fp.path)
        guard let kind = PhotoImportPolicy.mediaKind(for: url) else { return }

        let outcome = await importHandler(url, kind)
        let finishedAt = now()
        var record: PhotoImportRecord

        switch outcome {
        case .succeeded:
            var trashed = false
            var detail: String?
            if moveToTrash {
                do {
                    try trashHandler(url)
                    trashed = true
                } catch {
                    detail = L10n.f("已导入，但移到废纸篓失败：{0}", error.localizedDescription)
                    lastError = detail
                }
            }
            let state: PhotoImportLedgerState = trashed ? .imported : .kept
            archive.ledger[fp.path] = PhotoImportLedgerEntry(fingerprint: fp,
                                                            state: state,
                                                            recordedAt: finishedAt)
            archive.totalImported += 1
            record = PhotoImportRecord(fileName: url.lastPathComponent,
                                       path: fp.path,
                                       size: fp.size,
                                       finishedAt: finishedAt,
                                       imported: true,
                                       trashed: trashed,
                                       detail: detail)
            let tail = trashed ? "已移入废纸篓" : (detail ?? "保留源文件")
            onLog?("照片管理：已导入 \(url.lastPathComponent)，\(tail)", detail != nil)

        case .failed(let message):
            archive.ledger[fp.path] = PhotoImportLedgerEntry(fingerprint: fp,
                                                            state: .failed,
                                                            recordedAt: finishedAt)
            record = PhotoImportRecord(fileName: url.lastPathComponent,
                                       path: fp.path,
                                       size: fp.size,
                                       finishedAt: finishedAt,
                                       imported: false,
                                       trashed: false,
                                       detail: message)
            lastError = L10n.f("「{0}」导入失败：{1}", url.lastPathComponent, message)
            onLog?("照片管理：\(url.lastPathComponent) 导入失败：\(message)", true)
        }

        archive.addRecord(record)
        archive.pruneProcessedLedger()
        applyArchive()
        _ = persist()
    }
}
