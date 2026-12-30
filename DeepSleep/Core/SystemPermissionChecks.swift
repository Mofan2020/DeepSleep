//
//  SystemPermissionChecks.swift
//  Deep Sleep
//
//  TrustMe 的「系统权限检查」：读取 DeepSleep 各项系统授权的当前状态。
//  不涉及钥匙串（钥匙串在 TrustMeService 的条目列表里）。
//
//  三类状态：
//    - 无需弹窗即可读的：屏幕录制预检、辅助功能、输入监控、照片/麦克风/相机授权状态、
//      完全磁盘访问（尝试打开受 TCC 保护的 TCC.db，不弹窗）；
//    - 可能弹窗的：文件夹访问（桌面/文稿/下载）——打开页面时自动执行一次，
//      只对已有文件夹做读取探测；
//    - 只能靠运行时反推的：系统音频录制（没有 API 可读，AudioControlManager 把结果
//      存进 UserDefaults，键见 SystemPermissionDefaults.audioTapPermissionKey）。
//

import Foundation
import AppKit
import AVFoundation
import Photos
import ApplicationServices
import CoreGraphics

public enum SystemPermissionDefaults {
    /// AudioControlManager 探测到「系统音频录制」授权状态后写在这里。
    public static let audioTapPermissionKey = "com.skyc8266.deepsleep.audioTapPermission"
}

public enum PermissionID: String, CaseIterable, Identifiable, Sendable {
    case audioCapture
    case screenRecording
    case fullDiskAccess
    case photosAdd
    case microphone
    case camera
    case accessibility
    case inputMonitoring
    case desktopFolder
    case documentsFolder
    case downloadsFolder

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .audioCapture:      return L10n.t("系统音频录制")
        case .screenRecording:  return L10n.t("屏幕与系统音频录制")
        case .fullDiskAccess:   return L10n.t("完全磁盘访问权限")
        case .photosAdd:        return L10n.t("照片图库写入")
        case .microphone:       return L10n.t("麦克风")
        case .camera:           return L10n.t("相机")
        case .accessibility:    return L10n.t("辅助功能")
        case .inputMonitoring:  return L10n.t("输入监控")
        case .desktopFolder:    return L10n.t("桌面文件夹")
        case .documentsFolder:  return L10n.t("文稿文件夹")
        case .downloadsFolder:  return L10n.t("下载文件夹")
        }
    }

    /// 这项权限是做什么用的。
    public var purpose: String {
        switch self {
        case .audioCapture:
            return L10n.t("音频管理需要它来读取应用的音频数据；没有它时音量调节不会生效。")
        case .screenRecording:
            return L10n.t("屏幕与系统音频录制权限，用于需要抓取屏幕或系统声音的功能。")
        case .fullDiskAccess:
            return L10n.t("诊断、备份与开发者工具需要读取受保护的系统目录时用到。")
        case .photosAdd:
            return L10n.t("照片管理把新图片与视频静默导入系统「照片」时用到。")
        case .microphone:
            return L10n.t("需要录音的功能会用到麦克风；Deep Sleep 当前功能默认不使用。")
        case .camera:
            return L10n.t("需要拍照的功能会用到相机；Deep Sleep 当前功能默认不使用。")
        case .accessibility:
            return L10n.t("服务器模式的「事件监听」空闲检测需要它来判断有没有人操作。")
        case .inputMonitoring:
            return L10n.t("监听全局输入事件时用到。")
        case .desktopFolder:
            return L10n.t("访问「桌面」文件夹需要此权限。")
        case .documentsFolder:
            return L10n.t("访问「文稿」文件夹需要此权限。")
        case .downloadsFolder:
            return L10n.t("访问「下载」文件夹需要此权限。")
        }
    }

    public var isFolder: Bool {
        self == .desktopFolder || self == .documentsFolder || self == .downloadsFolder
    }

    /// 能否由 Deep Sleep 直接调用系统 API 发起授权请求。
    /// 完全磁盘访问、系统音频录制没有可调用的请求 API；
    /// 麦克风、相机当前功能不使用且未配置用途说明，不主动发起请求。
    public var canRequestFromApp: Bool {
        switch self {
        case .audioCapture, .fullDiskAccess, .microphone, .camera:
            return false
        case .screenRecording, .photosAdd,
             .accessibility, .inputMonitoring,
             .desktopFolder, .documentsFolder, .downloadsFolder:
            return true
        }
    }
}

public enum PermissionState: String, Equatable, Sendable {
    case granted
    case denied
    case notDetermined
    case unknown

    public var title: String {
        switch self {
        case .granted:       return L10n.t("已授权")
        case .denied:        return L10n.t("未授权")
        case .notDetermined: return L10n.t("尚未询问")
        case .unknown:       return L10n.t("未检查")
        }
    }
}

public struct SystemPermissionItem: Identifiable, Equatable, Sendable {
    public let id: PermissionID
    public let state: PermissionState
    public let detail: String

    public init(id: PermissionID, state: PermissionState, detail: String) {
        self.id = id
        self.state = state
        self.detail = detail
    }
}

public struct SystemPermissionSnapshot: Equatable, Sendable {
    public let items: [SystemPermissionItem]
    public let checkedAt: Date

    public init(items: [SystemPermissionItem], checkedAt: Date = Date()) {
        self.items = items
        self.checkedAt = checkedAt
    }
}

public enum SystemPermissionChecker {

    /// 系统设置里对应页面的 URL（打不开时调用方退回隐私总览）。
    public static func settingsURL(for id: PermissionID) -> URL? {
        let raw: String
        switch id {
        case .audioCapture:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AudioCapture"
        case .screenRecording:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture"
        case .fullDiskAccess:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
        case .photosAdd:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Photos"
        case .microphone:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Microphone"
        case .camera:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Camera"
        case .accessibility:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility"
        case .inputMonitoring:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent"
        case .desktopFolder, .documentsFolder, .downloadsFolder:
            raw = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders"
        }
        return URL(string: raw)
    }

    public static let privacyOverviewURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension")

    /// 不弹窗的那部分权限。文件夹权限传入上次结果（或 .unknown）。
    public static func evaluate(audioCapture: PermissionState = currentAudioCaptureState(),
                                folderStates: [PermissionID: PermissionState] = [:]) -> SystemPermissionSnapshot {
        var items: [SystemPermissionItem] = []

        items.append(SystemPermissionItem(
            id: .audioCapture, state: audioCapture,
            detail: audioCapture == .unknown
                ? L10n.t("没有 API 能直接读取此授权；开启音频管理并让目标应用发声后会自动探测。")
                : audioCaptureDetail(audioCapture)))

        let screen = CGPreflightScreenCaptureAccess() ? PermissionState.granted : .denied
        items.append(SystemPermissionItem(
            id: .screenRecording, state: screen,
            detail: screen == .granted ? L10n.t("已获得屏幕与系统音频录制权限。")
                                       : L10n.t("未获得授权；可在系统设置中勾选 Deep Sleep。")))

        let fda = fullDiskAccessState()
        items.append(SystemPermissionItem(
            id: .fullDiskAccess, state: fda,
            detail: fda == .granted ? L10n.t("可以读取受保护的系统目录。")
                                    : L10n.t("无法读取受 TCC 保护的目录，部分诊断与备份功能会受限。")))

        let photos = photosAddState()
        items.append(SystemPermissionItem(id: .photosAdd, state: photos, detail: stateDetail(photos)))

        let mic = microphoneState()
        items.append(SystemPermissionItem(id: .microphone, state: mic, detail: stateDetail(mic)))

        let camera = cameraState()
        items.append(SystemPermissionItem(id: .camera, state: camera, detail: stateDetail(camera)))

        let ax = AXIsProcessTrusted() ? PermissionState.granted : .denied
        items.append(SystemPermissionItem(
            id: .accessibility, state: ax,
            detail: ax == .granted ? L10n.t("已获得辅助功能授权。")
                                   : L10n.t("未获得授权；服务器模式的事件监听空闲检测不会生效。")))

        let input = CGPreflightListenEventAccess() ? PermissionState.granted : .denied
        items.append(SystemPermissionItem(
            id: .inputMonitoring, state: input,
            detail: input == .granted ? L10n.t("已获得输入监控授权。")
                                      : L10n.t("未获得授权；监听全局键盘与鼠标事件的功能不会生效。")))

        for id in [PermissionID.desktopFolder, .documentsFolder, .downloadsFolder] {
            let state = folderStates[id] ?? .unknown
            items.append(SystemPermissionItem(
                id: id, state: state,
                detail: state == .unknown
                    ? L10n.t("尚未检查；读取对应目录时会弹出系统授权框。")
                    : stateDetail(state)))
        }
        return SystemPermissionSnapshot(items: items)
    }

    public static func checkFolders() -> [PermissionID: PermissionState] {
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        var result: [PermissionID: PermissionState] = [:]
        result[.desktopFolder] = folderState(home.appendingPathComponent("Desktop", isDirectory: true))
        result[.documentsFolder] = folderState(home.appendingPathComponent("Documents", isDirectory: true))
        result[.downloadsFolder] = folderState(home.appendingPathComponent("Downloads", isDirectory: true))
        return result
    }

    public static func folderState(_ url: URL) -> PermissionState {
        guard FileManager.default.fileExists(atPath: url.path) else { return .unknown }
        do {
            _ = try FileManager.default.contentsOfDirectory(at: url,
                                                            includingPropertiesForKeys: nil,
                                                            options: [])
            return .granted
        } catch let error as NSError {
            switch error.code {
            case NSFileReadNoPermissionError, Int(EACCES):
                return .denied
            default:
                return .denied
            }
        }
    }

    /// 系统音频录制授权状态（AudioControlManager 探测后存进 UserDefaults）。
    public static func currentAudioCaptureState() -> PermissionState {
        guard let raw = UserDefaults.standard.string(forKey: SystemPermissionDefaults.audioTapPermissionKey)
        else { return .unknown }
        switch raw {
        case "granted": return .granted
        case "denied":  return .denied
        default:        return .unknown
        }
    }

    public static func fullDiskAccessState() -> PermissionState {
        let candidates = [
            NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
        for path in candidates {
            if let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) {
                try? handle.close()
                return .granted
            }
        }
        return .denied
    }

    public static func photosAddState() -> PermissionState {
        mapPhotos(PHPhotoLibrary.authorizationStatus(for: .addOnly))
    }

    public static func microphoneState() -> PermissionState {
        mapCapture(AVCaptureDevice.authorizationStatus(for: .audio))
    }

    public static func cameraState() -> PermissionState {
        mapCapture(AVCaptureDevice.authorizationStatus(for: .video))
    }

    /// 请求照片图库追加权限（第一次会弹系统授权框）。
    public static func requestPhotosAdd() async -> PermissionState {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: mapPhotos(status))
            }
        }
    }

    /// 请求屏幕录制权限（系统会弹出提示并可跳转系统设置；返回当前预检结果）。
    @discardableResult
    public static func requestScreenRecording() -> PermissionState {
        CGRequestScreenCaptureAccess() ? .granted : .denied
    }

    @discardableResult
    public static func requestInputMonitoring() -> PermissionState {
        CGRequestListenEventAccess() ? .granted : .denied
    }

    /// 请求辅助功能授权（会弹出系统提示）。
    @discardableResult
    public static func requestAccessibility() -> PermissionState {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options) ? .granted : .denied
    }

    private static func mapPhotos(_ status: PHAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized, .limited: return .granted
        case .denied, .restricted:   return .denied
        case .notDetermined:         return .notDetermined
        @unknown default:            return .unknown
        }
    }

    private static func mapCapture(_ status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized:    return .granted
        case .denied:        return .denied
        case .restricted:    return .denied
        case .notDetermined: return .notDetermined
        @unknown default:    return .unknown
        }
    }

    private static func stateDetail(_ state: PermissionState) -> String {
        switch state {
        case .granted:       return L10n.t("已授权。")
        case .denied:        return L10n.t("未授权；可在系统设置中勾选 Deep Sleep。")
        case .notDetermined: return L10n.t("尚未询问，首次使用时会弹出系统授权框。")
        case .unknown:       return L10n.t("尚未检查。")
        }
    }

    private static func audioCaptureDetail(_ state: PermissionState) -> String {
        switch state {
        case .granted: return L10n.t("最近一次探测确认音频数据有峰值，授权有效。")
        case .denied:  return L10n.t("最近一次探测全为零，说明没有授权；请到系统设置里勾选 Deep Sleep。")
        default:       return L10n.t("尚未探测。")
        }
    }
}
