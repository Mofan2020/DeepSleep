//
//  test-upscale-runner.swift
//  Deep Sleep 回归测试
//
//  这是**端到端**测试：真的造几张 PNG，真的走 UpscaleQueueRunner 跑一遍，
//  真的检查输出文件在不在、尺寸对不对。
//
//  为什么光测 UpscaleQueuePolicy 不够：策略只回答「该开几个」，
//  回答不了「开了之后真的能跑完」。队列的执行层里一样会出问题 ——
//  同时跑两张时写文件互相覆盖、取消之后结果还被写盘、
//  跑完不把 running 清掉导致后续任务永远开不起来。
//  这些只有真跑一遍才看得见。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

@main
struct UpscaleRunnerTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool, _ actual: String = "") {
        if condition {
            print("  [通过] \(name)")
        } else {
            print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
            failures += 1
        }
    }

    /// 造一张纯色 PNG。
    static func makePNG(at url: URL, width: Int, height: Int) -> Bool {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.setFillColor(CGColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(
                  url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dest, image, nil)
        return CGImageDestinationFinalize(dest)
    }

    static func pixelSize(of url: URL) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let w = props[kCGImagePropertyPixelWidth as String] as? Int,
              let h = props[kCGImagePropertyPixelHeight as String] as? Int
        else { return nil }
        return (w, h)
    }

    static func main() {
        let work = URL(fileURLWithPath: "/tmp/ds-upscale-runner")
        try? FileManager.default.removeItem(at: work)
        try? FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

        // 造三张 60×40 的小图。用插值算法（不需要模型下载）。
        var sources: [URL] = []
        for index in 0..<3 {
            let url = work.appendingPathComponent("img\(index).png")
            guard makePNG(at: url, width: 60, height: 40) else {
                print("  [失败] 造测试图片失败：\(url.path)")
                print("\n测试结论: 1 项失败")
                exit(1)
            }
            sources.append(url)
        }
        check("造出 3 张测试图片", sources.count == 3)

        let runner = UpscaleQueueRunner()
        runner.outputDirectory = work.appendingPathComponent("out")
        try? FileManager.default.createDirectory(at: runner.outputDirectory!,
                                                 withIntermediateDirectories: true)

        // MARK: - 批量真的跑完

        runner.add(urls: sources, method: .lanczos, factor: 2)
        check("3 张都进了队列", runner.jobs.count == 3, "\(runner.jobs.count)")
        // 入队后立刻开始调度，所以状态可能是「排队中」或「放大中」，
        // 但绝不能已经完成 —— 那说明它没等调度就自己跑了。
        check("入队后还没完成",
              runner.jobs.allSatisfy { !$0.state.isFinished },
              "\(runner.jobs.map(\.state))")
        check("批处理在跑", runner.isBatchRunning)

        // 等它跑完（最多 30 秒）。
        let deadline = Date().addingTimeInterval(30)
        while runner.isBatchRunning && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        check("批次在超时前结束", !runner.isBatchRunning)
        let summary = runner.summary
        check("3 张全部成功", summary.succeeded == 3,
              "成功 \(summary.succeeded) / 失败 \(summary.failed) / 取消 \(summary.cancelled)")
        check("没有失败", summary.failed == 0)
        check("没有卡在跑的状态", summary.running == 0)

        // 输出文件必须真的在，而且尺寸翻倍。
        for job in runner.jobs {
            let exists = FileManager.default.fileExists(atPath: job.outputURL.path)
            check("输出文件存在：\(job.outputURL.lastPathComponent)", exists, job.outputURL.path)
            if let size = pixelSize(of: job.outputURL) {
                check("放大到 2 倍：\(job.outputURL.lastPathComponent)",
                      size.0 == 120 && size.1 == 80, "\(size.0)×\(size.1)")
            } else {
                check("能读出输出尺寸：\(job.outputURL.lastPathComponent)", false)
            }
            check("记录了耗时：\(job.outputURL.lastPathComponent)", job.elapsed != nil)
        }

        // MARK: - 同名图不互相覆盖

        let sub = work.appendingPathComponent("sub")
        try? FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let sameName = sub.appendingPathComponent("img0.png")
        _ = makePNG(at: sameName, width: 50, height: 50)

        let runner2 = UpscaleQueueRunner()
        runner2.add(urls: [sources[0], sameName], method: .nearest, factor: 2)
        check("同名不同目录的两张都被接受", runner2.jobs.count == 2)
        let outs = Set(runner2.jobs.map { $0.outputURL.standardizedFileURL.path })
        check("两张的输出路径不相同", outs.count == 2, "\(outs)")

        let deadline2 = Date().addingTimeInterval(30)
        while runner2.isBatchRunning && Date() < deadline2 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        check("同名批次两张都成功", runner2.summary.succeeded == 2,
              "\(runner2.summary.succeeded)")

        // MARK: - 取消排在后面、还没开始的任务

        // 手动把并发压到 1，再排三个 —— 后面两个一定还在排队，
        // 这时取消第三个是确定性的（不用跟计算速度赛跑）。
        let runner3 = UpscaleQueueRunner()
        runner3.isConcurrencyManual = true
        runner3.maxConcurrent = 1
        runner3.outputDirectory = work.appendingPathComponent("out3")
        try? FileManager.default.createDirectory(at: runner3.outputDirectory!,
                                                 withIntermediateDirectories: true)
        runner3.add(urls: sources, method: .nearest, factor: 3)

        let third = runner3.jobs[2]
        check("并发压到 1 时第三个还在排队", third.state == .queued, "\(third.state)")
        runner3.cancel(id: third.id)
        check("取消排在后面的任务立即变成已取消",
              runner3.jobs[2].state == .cancelled, "\(runner3.jobs[2].state)")

        let deadline3 = Date().addingTimeInterval(40)
        while runner3.isBatchRunning && Date() < deadline3 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        check("前面的两个照常跑完", runner3.summary.succeeded == 2,
              "成功 \(runner3.summary.succeeded) / 取消 \(runner3.summary.cancelled)")
        check("取消的那个被记成取消", runner3.summary.cancelled == 1,
              "\(runner3.summary.cancelled)")
        let cancelledExists = FileManager.default.fileExists(
            atPath: runner3.jobs[2].outputURL.path)
        check("取消的没有写输出文件", !cancelledExists, runner3.jobs[2].outputURL.path)

        // MARK: - 汇总

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
