//
//  test-donation-qr.swift
//  Deep Sleep 回归测试
//
//  更新页赞助二维码：生成图不为空、编码的内容确实能扫回赞助地址。
//  只依赖 CoreImage / AppKit，不碰界面状态，不联网。
//

import AppKit
import CoreImage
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

@main
struct DonationQRCodeTests {
    static func main() {
        check("赞助地址是 https://ifdian.net/a/skyc8266",
              DonationQRCode.urlString == "https://ifdian.net/a/skyc8266")

        guard let image = DonationQRCode.image else {
            check("二维码图片生成成功", false)
            print("通过 \(passed)，失败 \(failed)")
            exit(1)
        }
        check("二维码图片生成成功", true)
        check("图片点尺寸是 128×128",
              image.size.width == 128 && image.size.height == 128,
              "\(image.size)")

        var rect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            check("能取到像素图", false)
            print("通过 \(passed)，失败 \(failed)")
            exit(1)
        }
        check("像素图按 8 倍放大（31×8 = 248）",
              cgImage.width == 248 && cgImage.height == 248,
              "\(cgImage.width)×\(cgImage.height)")
        check("放大后仍是纯黑白（最近邻，没有灰边）",
              isPureBlackAndWhite(cgImage))

        let detector = CIDetector(ofType: CIDetectorTypeQRCode,
                                  context: nil,
                                  options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        let features = detector?.features(in: CIImage(cgImage: cgImage)) ?? []
        let messages = features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        check("扫码能还原赞助地址",
              messages.contains(DonationQRCode.urlString),
              messages.joined(separator: " | "))

        let custom = DonationQRCode.makeImage(message: "deepsleep-test")
        check("自定义内容也能生成图片", custom != nil)

        print("通过 \(passed)，失败 \(failed)")
        exit(failed == 0 ? 0 : 1)
    }

    /// 检查像素只有黑和白两档（CIQRCodeGenerator 原本只有黑白，放大后不该出现中间灰）。
    private static func isPureBlackAndWhite(_ image: CGImage) -> Bool {
        guard let data = image.dataProvider?.data,
              let bytes = CFDataGetBytePtr(data) else { return false }
        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        var grayValues = Set<UInt8>()
        for y in stride(from: 0, to: height, by: max(1, height / 64)) {
            for x in stride(from: 0, to: width, by: max(1, width / 64)) {
                let offset = y * bytesPerRow + x * (image.bitsPerPixel / 8)
                grayValues.insert(bytes[offset])
            }
        }
        return grayValues.isSubset(of: [0, 255])
    }
}
