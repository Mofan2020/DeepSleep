//
//  DonationQRCode.swift
//  Deep Sleep
//
//  更新页底部的支持卡片用二维码。地址只在这里写一份，
//  界面上的文字链接与二维码共用同一个常量，避免两处漂移。
//
//  只依赖 CoreImage 与 AppKit，不碰界面状态，测试可以直接调 makeImage。
//

import AppKit
import CoreImage

enum DonationQRCode {

    /// 爱发电赞助页。
    static let urlString = "https://ifdian.net/a/skyc8266"

    /// 给界面用的缓存图。生成失败时为 nil，界面自行隐藏二维码。
    static let image: NSImage? = makeImage(message: urlString)

    /// 生成二维码图片。
    ///
    /// CIQRCodeGenerator 输出的是每个模块 1 像素的灰度图（这里 31×31）。
    /// 直接让 SwiftUI 缩放会把黑白边界插值成灰边，所以先在这里按整数倍
    /// 最近邻放大，再按点尺寸交给界面。
    static func makeImage(message: String, scale: Int = 8, pointSize: CGFloat = 128) -> NSImage? {
        guard let data = message.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }

        let context = CIContext(options: nil)
        guard let modules = context.createCGImage(output, from: output.extent) else { return nil }

        let width = modules.width * scale
        let height = modules.height * scale
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .none
        // CGImage 可能带透明底，先铺白再画模块，深浅色模式都保持黑码白底。
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(modules, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let scaled = ctx.makeImage() else { return nil }
        return NSImage(cgImage: scaled, size: NSSize(width: pointSize, height: pointSize))
    }
}
