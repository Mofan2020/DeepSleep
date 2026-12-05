//
//  UpscaleQueue.swift
//  Deep Sleep
//
//  图片超分的**队列模型**。这里只有数据与规则，不碰图像、不碰任务调度。
//
//  为什么把它单独拆出来：
//
//  批量超分最容易出错的地方不是「放大算得对不对」（那是 ImageUpscaler 的事，
//  已有像素级测试），而是**队列自己**的那几件事：
//
//    - 一批图里有两张同名（来自不同目录）→ 输出文件名撞车，后一个把前一个覆盖；
//    - 同时跑几张合适？神经网络超分的输出缓冲能到 256 MB，
//      跑多了直接开始换页，反而比串行更慢；
//    - 取消一个任务时，它该停在哪个状态？取消一个还没开始的和取消一个
//      正在跑的，语义不一样 —— 混在一起会出现「取消了但结果显示已完成」。
//
//  这三件事在界面上都看不出来（列表照样显示、结果照样出），
//  所以判据写成纯函数，交给 scripts/test-upscale-queue.swift 直接断言。
//

import Foundation

// MARK: - 任务状态

/// 一个超分任务的状态。
///
/// `failed` 带一句人话原因：界面上要直接显示它，
/// 不然用户只看到「失败」两个字，不知道该换算法还是该换图。
enum UpscaleJobState: Equatable {
    /// 排队中，还没开始。
    case queued
    /// 正在放大。
    case running
    /// 放大完成，文件已写出。
    case succeeded
    /// 失败，附带原因。
    case failed(String)
    /// 已取消。
    case cancelled

    /// 是不是已经落到终态（不会再变）。
    var isFinished: Bool {
        switch self {
        case .queued, .running: return false
        case .succeeded, .failed, .cancelled: return true
        }
    }
}

// MARK: - 任务

/// 队列里的一个任务。
struct UpscaleJob: Identifiable, Equatable {

    let id: UUID
    /// 原图位置。
    let sourceURL: URL
    /// 用的算法与倍数。**每个任务各存一份**：批次跑到一半改设置，
    /// 已经在跑的那几张不能跟着变。
    var method: UpscaleMethod
    var factor: Int
    /// 当前状态。
    var state: UpscaleJobState
    /// 输出文件位置。**排队时就定下来**：名字要提前占住，
    /// 否则两张同名图（不同目录）会写到同一个文件上，后一个把前一个覆盖掉。
    let outputURL: URL
    /// 耗时（秒）。只在成功后有值。
    var elapsed: Double?

    /// 状态的中文短词，界面上直接用。
    var stateLabel: String {
        switch state {
        case .queued:    return L10n.t("排队中")
        case .running:   return L10n.t("放大中")
        case .succeeded: return L10n.t("已完成")
        case .failed:    return L10n.t("失败")
        case .cancelled: return L10n.t("已取消")
        }
    }
}

// MARK: - 队列规则

/// 队列的规则。纯函数，给定输入必然给出同样输出。
enum UpscaleQueuePolicy {

    /// 推荐的同时运行数量。
    ///
    /// 「自动分配同时运行的任务数量」这条需求落在这里 —— 但**不是**简单地
    /// 按核数来，因为两种算法的资源画像完全不同：
    ///
    /// - 神经网络超分：输出边长上限 8192，一张 256 MB 的输出缓冲加上源图与
    ///   VideoToolbox 的中间缓冲，一个任务就能吃掉几百 MB。本机只有 8 GB，
    ///   同时跑两个以上就开始换页，反而比串行更慢。所以固定 1。
    /// - 插值（三种）：纯 CPU 计算，按核数分，但一次最多 4 个 ——
    ///   再多也挤不出更多 CPU，只会让内存里的图片缓冲互相挤。
    static func recommendedConcurrency(method: UpscaleMethod,
                                       activeProcessorCount: Int) -> Int {
        let cores = max(1, activeProcessorCount)
        switch method {
        case .neural:
            return 1
        case .lanczos, .bicubic, .nearest:
            return max(1, min(4, cores / 2))
        }
    }

    /// 算输出文件的位置。
    ///
    /// - Parameters:
    ///   - source: 原图。
    ///   - factor: 放大倍数，体现在文件名里。
    ///   - outputDirectory: 输出目录。nil = 放在原图旁边。
    ///   - claimed: 本批次已经占用的**完整路径**。
    ///     两张同名图放在不同目录不会撞车（路径本来就不同），
    ///     所以比对的是完整路径而不是文件名。
    static func outputURL(for source: URL, factor: Int,
                           outputDirectory: URL?,
                           claimed: Set<String>) -> URL {
        let directory = outputDirectory ?? source.deletingLastPathComponent()
        let base = source.deletingPathExtension().lastPathComponent
        var name = "\(base)@\(factor)x.png"
        var index = 2
        while claimed.contains(directory.appendingPathComponent(name).path) {
            name = "\(base)@\(factor)x-\(index).png"
            index += 1
        }
        return directory.appendingPathComponent(name)
    }

    /// 下一个该开始跑的任务。
    ///
    /// - Parameters:
    ///   - jobs: 全部任务。
    ///   - runningCount: 已经在跑的数量。
    ///   - maxConcurrent: 同时运行的上限。
    ///
    /// 按队列顺序取排队中的任务补满空位。**不跳过前面排队的** ——
    /// 队列的意义就是先进先出，用户排的顺序就是他想要的顺序。
    static func nextToStart(jobs: [UpscaleJob],
                             runningCount: Int,
                             maxConcurrent: Int) -> [UpscaleJob] {
        let slots = max(0, maxConcurrent - runningCount)
        guard slots > 0 else { return [] }
        return Array(jobs.filter { $0.state == .queued }.prefix(slots))
    }

    /// 批次的汇总数字。界面上显示「共 N 张 · 完成 M · 失败 K」。
    static func summary(of jobs: [UpscaleJob]) -> UpscaleQueueSummary {
        var result = UpscaleQueueSummary()
        result.total = jobs.count
        for job in jobs {
            switch job.state {
            case .queued:    result.queued += 1
            case .running:   result.running += 1
            case .succeeded: result.succeeded += 1
            case .failed:    result.failed += 1
            case .cancelled: result.cancelled += 1
            }
        }
        return result
    }
}

/// 批次的汇总数字。
struct UpscaleQueueSummary: Equatable {
    var total = 0
    var queued = 0
    var running = 0
    var succeeded = 0
    var failed = 0
    var cancelled = 0

    /// 是不是还有任务没落到终态。
    var hasUnfinished: Bool { queued > 0 || running > 0 }
}
