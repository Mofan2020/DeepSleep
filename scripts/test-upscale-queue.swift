//
//  test-upscale-queue.swift
//  Deep Sleep 回归测试
//
//  测的是真实源码 DeepSleep/Core/UpscaleQueue.swift。
//
//  为什么队列本身要单独测：批量超分出问题时，界面**看不出**哪里错了。
//  两张同名图互相覆盖 → 列表照样显示「已完成」，用户拿到的是被覆盖的那张；
//  并发数定高了 → 机器开始换页，界面只是慢，没有报错。
//  这两类问题只能靠断言盯。
//
//  运行： bash scripts/run-all-tests.sh
//

import Foundation

@main
struct UpscaleQueueTests {

    static var failures = 0

    static func check(_ name: String, _ condition: Bool, _ actual: String = "") {
        if condition {
            print("  [通过] \(name)")
        } else {
            print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
            failures += 1
        }
    }

    static func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
        if expected == actual {
            print("  [通过] \(name)")
        } else {
            print("  [失败] \(name)：期望 \(expected)，实际 \(actual)")
            failures += 1
        }
    }

    static func main() {
        let base = URL(fileURLWithPath: "/tmp/ds-upscale-queue")

        // MARK: - 并发数推荐

        print("\n== 并发数推荐 ==")

        // 神经网络超分固定 1：输出缓冲能到 256 MB，跑多个直接换页。
        checkEqual("神经网络超分固定 1 路（8 核机器）",
                   1, UpscaleQueuePolicy.recommendedConcurrency(method: .neural,
                                                                activeProcessorCount: 8))
        checkEqual("神经网络超分固定 1 路（2 核机器）",
                   1, UpscaleQueuePolicy.recommendedConcurrency(method: .neural,
                                                                activeProcessorCount: 2))

        // 插值按核数分，但封顶 4。
        checkEqual("插值：8 核 → 4 路",
                   4, UpscaleQueuePolicy.recommendedConcurrency(method: .lanczos,
                                                                activeProcessorCount: 8))
        checkEqual("插值：4 核 → 2 路",
                   2, UpscaleQueuePolicy.recommendedConcurrency(method: .bicubic,
                                                                activeProcessorCount: 4))
        checkEqual("插值：2 核 → 1 路",
                   1, UpscaleQueuePolicy.recommendedConcurrency(method: .nearest,
                                                                activeProcessorCount: 2))
        checkEqual("插值：1 核 → 仍是 1 路（不能是 0）",
                   1, UpscaleQueuePolicy.recommendedConcurrency(method: .lanczos,
                                                                activeProcessorCount: 1))
        checkEqual("插值：64 核也只给 4 路",
                   4, UpscaleQueuePolicy.recommendedConcurrency(method: .lanczos,
                                                                activeProcessorCount: 64))

        // MARK: - 输出文件名

        print("\n== 输出文件名 ==")

        let source = base.appendingPathComponent("photo.png")
        let plain = UpscaleQueuePolicy.outputURL(for: source, factor: 2,
                                                 outputDirectory: nil, claimed: [])
        checkEqual("默认放在原图旁边",
                   base.appendingPathComponent("photo@2x.png").path, plain.path)

        let inDir = UpscaleQueuePolicy.outputURL(
            for: source, factor: 4, outputDirectory: base, claimed: [])
        checkEqual("指定输出目录时用那个目录",
                   base.appendingPathComponent("photo@4x.png").path, inDir.path)

        // 同名图撞车 → 第二个自动加序号，不能覆盖第一个。
        let first = UpscaleQueuePolicy.outputURL(for: source, factor: 2,
                                                 outputDirectory: nil, claimed: [])
        let second = UpscaleQueuePolicy.outputURL(for: source, factor: 2,
                                                  outputDirectory: nil,
                                                  claimed: [first.path])
        check("撞名的第二个换了名字", first.path != second.path,
              "\(first.path) vs \(second.path)")
        check("撞名的第二个带序号",
              second.lastPathComponent == "photo@2x-2.png",
              second.lastPathComponent)

        let third = UpscaleQueuePolicy.outputURL(for: source, factor: 2,
                                                 outputDirectory: nil,
                                                 claimed: [first.path, second.path])
        check("第三个继续往后排",
              third.lastPathComponent == "photo@2x-3.png",
              third.lastPathComponent)

        // 不同目录的同名图**不该**撞车：路径本来就不同。
        let other = base.appendingPathComponent("sub").appendingPathComponent("photo.png")
        let otherOut = UpscaleQueuePolicy.outputURL(for: other, factor: 2,
                                                    outputDirectory: nil,
                                                    claimed: [first.path])
        check("不同目录的同名图不撞车",
              otherOut.path == base.appendingPathComponent("sub/photo@2x.png").path,
              otherOut.path)

        // MARK: - 调度

        print("\n== 调度 ==")

        func job(_ name: String, _ state: UpscaleJobState) -> UpscaleJob {
            UpscaleJob(id: UUID(),
                       sourceURL: base.appendingPathComponent("\(name).png"),
                       method: .lanczos, factor: 2, state: state,
                       outputURL: base.appendingPathComponent("\(name)@2x.png"))
        }

        let queued = [job("a", .queued), job("b", .queued), job("c", .queued)]
        checkEqual("空位够时全开",
                   3, UpscaleQueuePolicy.nextToStart(jobs: queued, runningCount: 0,
                                                     maxConcurrent: 3).count)
        checkEqual("空位不够时只开满",
                   2, UpscaleQueuePolicy.nextToStart(jobs: queued, runningCount: 0,
                                                     maxConcurrent: 2).count)
        checkEqual("已有任务在跑时不再多开",
                   1, UpscaleQueuePolicy.nextToStart(jobs: queued, runningCount: 1,
                                                     maxConcurrent: 2).count)
        checkEqual("上限为 1 时只开一个",
                   1, UpscaleQueuePolicy.nextToStart(jobs: queued, runningCount: 0,
                                                     maxConcurrent: 1).count)

        // 已经跑完 / 已取消的不再排队。
        let mixed = [job("a", .succeeded), job("b", .queued),
                     job("c", .cancelled), job("d", .failed("坏了"))]
        let starters = UpscaleQueuePolicy.nextToStart(jobs: mixed, runningCount: 0,
                                                      maxConcurrent: 4)
        checkEqual("只有排队中的会被挑上", 1, starters.count)
        checkEqual("挑中的是那个排队中的", "b.png", starters.first?.sourceURL.lastPathComponent)

        // 顺序：先进先出，不能跳过前面排队的。
        let ordered = UpscaleQueuePolicy.nextToStart(jobs: queued, runningCount: 0,
                                                     maxConcurrent: 1)
        checkEqual("先进先出，第一个先跑", "a.png", ordered.first?.sourceURL.lastPathComponent)

        // MARK: - 汇总

        print("\n== 汇总 ==")

        let summary = UpscaleQueuePolicy.summary(of: mixed)
        checkEqual("总数", 4, summary.total)
        checkEqual("排队中", 1, summary.queued)
        checkEqual("已完成", 1, summary.succeeded)
        checkEqual("失败", 1, summary.failed)
        checkEqual("已取消", 1, summary.cancelled)
        check("还有没做完的", summary.hasUnfinished)

        let done = UpscaleQueuePolicy.summary(of: [
            job("a", .succeeded), job("b", .succeeded)
        ])
        check("全做完了就没有未完成的", !done.hasUnfinished)

        // MARK: - 状态语义

        print("\n== 状态语义 ==")

        check("排队中不是终态", !UpscaleJobState.queued.isFinished)
        check("放大中不是终态", !UpscaleJobState.running.isFinished)
        check("已完成是终态", UpscaleJobState.succeeded.isFinished)
        check("失败是终态", UpscaleJobState.failed("坏了").isFinished)
        check("已取消是终态", UpscaleJobState.cancelled.isFinished)

        // 失败必须带原因 —— 界面上要直接显示它。
        check("失败带原因", {
            if case .failed(let reason) = UpscaleJobState.failed("读不出这张图") {
                return reason == "读不出这张图"
            }
            return false
        }())

        // MARK: - 汇总

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
