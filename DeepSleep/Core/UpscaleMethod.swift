//
//  UpscaleMethod.swift
//  Deep Sleep
//
//  超分算法枚举。
//
//  为什么单独一个文件：它原本在 ImageUpscaler.swift 里，而那个文件要 import
//  CoreGraphics / CoreImage / VideoToolbox。队列逻辑（UpscaleQueue.swift）
//  只关心「用哪种算法、放大几倍」，不碰图像 —— 但因为算法枚举住在那个文件里，
//  测队列就得把整套图像框架一起拖进编译，还要求 macOS SDK 与目标三元组。
//
//  拆出来之后，队列的判据能单独编译单独测（scripts/test-upscale-queue.swift），
//  跑得快，也不依赖图像框架。
//

import Foundation

/// 超分算法。
enum UpscaleMethod: String, CaseIterable, Identifiable {
    case neural
    case lanczos
    case bicubic
    case nearest

    var id: String { rawValue }

    var title: String {
        switch self {
        case .neural:  return L10n.t("神经网络超分")
        case .lanczos: return "Lanczos"
        case .bicubic: return L10n.t("双三次")
        case .nearest: return L10n.t("最近邻")
        }
    }

    /// 一句话说明，给界面上的副标题用。
    var detail: String {
        switch self {
        case .neural:  return L10n.t("系统自带神经网络模型，放大后保留更多细节。只支持 4 倍，输入边长不超过 1920 像素。")
        case .lanczos: return L10n.t("经典高质量插值，边缘锐利，倍数任意。")
        case .bicubic: return L10n.t("双三次插值，比 Lanczos 平滑，倍数任意。")
        case .nearest: return L10n.t("最近邻，不做任何插值，只复制像素。适合看像素放大后的原始结构。")
        }
    }

    /// 这个算法支持哪些放大倍数。
    var supportedFactors: [Int] {
        switch self {
        case .neural: return [4]
        case .lanczos, .bicubic, .nearest: return [2, 3, 4]
        }
    }

    /// 是否需要下载模型才能用（只有神经网络超分需要）。
    var needsModelDownload: Bool { self == .neural }
}
