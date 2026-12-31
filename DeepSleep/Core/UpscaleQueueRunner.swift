//
//  UpscaleQueueRunner.swift
//  Deep Sleep
//
//  批量超分的**执行器**。管的是「什么时候开始下一个、什么时候收工」，
//  放大本身仍然由 ImageUpscaler 做。
//
//  为什么是 @MainActor 而不是 actor：
//
//  界面要实时看到每个任务的状态（排队中 / 放大中 / 已完成），
//  而任务的增删改查都是界面发起的。状态放在主 actor 上，
//  就不必每次改状态都跨 actor 回主线程 —— 也省掉了「谁在改 jobs 数组」
//  这类竞态。放大计算本身是 CPU 密集的，会用 Task.detached 挪出主线程，
//  免得一张大图卡住整个界面。
//

import Foundation
import AppKit

/// 批量超分执行器。
@MainActor
final class UpscaleQueueRunner: ObservableObject {

    /// 应用里共用的队列。界面切走再回来任务还在，控制接口看到的也是同一份。
    static let shared = UpscaleQueueRunner()

    /// 任务列表。界面直接读它渲染。
    @Published private(set) var jobs: [UpscaleJob] = []

    /// 同时运行的上限。
    ///
    /// 默认为 0，表示「按算法自动定」。用户在界面上手动改过之后就不再自动跟随，
    /// 但可以随时点「自动」把它交还给算法决定。
    @Published var maxConcurrent: Int = 0 {
        didSet {
            if maxConcurrent != oldValue { pump() }
        }
    }

    /// 用户是否手动改过并发数。
    ///
    /// 可写：界面上点「手动」/「自动」时由视图直接改。
    ///
    /// 改它会立刻影响 `effectiveConcurrency`，所以要重跑一次调度 ——
    /// 从「自动」切到「手动」时上限可能变小，正在跑的任务不打断，
    /// 但空出来的位置要按新上限补。
    @Published var isConcurrencyManual = false {
        didSet { pump() }
    }

    /// 正在跑的任务句柄。取消时用得到。
    private var running: [UUID: Task<Void, Never>] = [:]

    /// 批次进行中（还有任务没落到终态）。
    @Published private(set) var isBatchRunning = false

    /// 当前算法。并发数自动时要跟着它变。
    private var method: UpscaleMethod = .lanczos

    /// 输出目录。nil = 放在原图旁边。
    @Published var outputDirectory: URL?

    /// 实际生效的并发数。
    var effectiveConcurrency: Int {
        if isConcurrencyManual { return max(1, maxConcurrent) }
        return UpscaleQueuePolicy.recommendedConcurrency(
            method: method, activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount)
    }

    /// 汇总数字。
    var summary: UpscaleQueueSummary { UpscaleQueuePolicy.summary(of: jobs) }

    /// 换成自动并发数。
    func useAutomaticConcurrency() {
        isConcurrencyManual = false
        maxConcurrent = 0
        pump()
    }

    /// 换算法。自动模式下并发数跟着算法走。
    func setMethod(_ newMethod: UpscaleMethod) {
        method = newMethod
        if !isConcurrencyManual {
            maxConcurrent = 0
        }
        pump()
    }

    // MARK: - 加任务

    /// 把一批图片加进队列。
    ///
    /// 已经存在的文件（同一个路径）不重复加 —— 用户连点两次「添加图片」
    /// 不该得到两份一样的活。
    func add(urls: [URL], method: UpscaleMethod, factor: Int) {
        var claimed = Set(jobs.map { $0.outputURL.path })
        var added: [UpscaleJob] = []

        for url in urls {
            let standardized = url.standardizedFileURL
            guard !jobs.contains(where: { $0.sourceURL == standardized }) else { continue }
            guard !added.contains(where: { $0.sourceURL == standardized }) else { continue }

            let output = UpscaleQueuePolicy.outputURL(
                for: standardized, factor: factor,
                outputDirectory: outputDirectory, claimed: claimed)
            claimed.insert(output.path)

            added.append(UpscaleJob(id: UUID(),
                                     sourceURL: standardized,
                                     method: method,
                                     factor: factor,
                                     state: .queued,
                                     outputURL: output))
        }

        guard !added.isEmpty else { return }
        jobs.append(contentsOf: added)
        // 必须走 refreshBatchState 而不是直接 pump：
        // pump 的第一句是 `guard isBatchRunning`，而这个标记只有
        // refreshBatchState 会置起来。直接 pump 的话它当场返回，
        // 队列里排着任务却永远不开始（端到端测试抓到的就是这个）。
        refreshBatchState()
    }

    /// 移除一个任务。正在跑的先取消。
    func remove(id: UUID) {
        running[id]?.cancel()
        running[id] = nil
        jobs.removeAll { $0.id == id }
        refreshBatchState()
    }

    /// 清掉所有已结束的任务。
    func clearFinished() {
        jobs.removeAll { $0.state.isFinished }
    }

    /// 清空整个队列。
    func removeAll() {
        for task in running.values { task.cancel() }
        running.removeAll()
        jobs.removeAll()
        refreshBatchState()
    }

    // MARK: - 取消

    /// 取消一个任务。
    ///
    /// 排队中的直接落成「已取消」。正在跑的：底层放大算完就停，
    /// 结果丢弃 —— 与单张超分页原有的取消语义一致（不假装已经算完）。
    func cancel(id: UUID) {
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            switch jobs[index].state {
            case .queued:
                jobs[index].state = .cancelled
                refreshBatchState()
            case .running:
                running[id]?.cancel()
            default:
                break
            }
        }
    }

    /// 取消整批。
    func cancelAll() {
        for index in jobs.indices where jobs[index].state == .queued {
            jobs[index].state = .cancelled
        }
        for task in running.values { task.cancel() }
        refreshBatchState()
    }

    // MARK: - 调度

    /// 补满空位：能开始的就开始。
    private func pump() {
        guard isBatchRunning else { return }
        let starters = UpscaleQueuePolicy.nextToStart(
            jobs: jobs, runningCount: running.count, maxConcurrent: effectiveConcurrency)
        for job in starters { start(job) }
    }

    /// 开跑一个任务。
    private func start(_ job: UpscaleJob) {
        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[index].state = .running
        }

        let outputURL = job.outputURL
        let sourceURL = job.sourceURL
        let method = job.method
        let factor = job.factor
        let started = Date()

        // 放大是 CPU 密集的，挪出主线程 —— 否则一张 4 倍大图能卡住整个界面。
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let image = try ImageUpscaler.loadImage(at: sourceURL)
                let output = try await ImageUpscaler.upscale(
                    image: image, method: method, factor: factor)
                // 取消语义：算完了但不要了，结果丢弃，不写盘。
                if Task.isCancelled { return }
                try ImageUpscaler.writeImage(output, to: outputURL)
                let elapsed = Date().timeIntervalSince(started)
                await self?.finish(id: job.id, state: .succeeded, elapsed: elapsed)
            } catch {
                if Task.isCancelled {
                    await self?.finish(id: job.id, state: .cancelled, elapsed: nil)
                } else {
                    await self?.finish(id: job.id,
                                       state: .failed(error.localizedDescription),
                                       elapsed: nil)
                }
            }
        }
        running[job.id] = task
    }

    /// 一个任务收尾。
    private func finish(id: UUID, state: UpscaleJobState, elapsed: Double?) {
        running[id] = nil
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            // 已被用户移除的任务不再写回状态。
            jobs[index].state = state
            jobs[index].elapsed = elapsed
        }
        refreshBatchState()
        pump()
    }

    /// 重算批次状态，并决定要不要继续补位。
    private func refreshBatchState() {
        isBatchRunning = jobs.contains { !$0.state.isFinished }
        if !isBatchRunning {
            running.removeAll()
            return
        }
        pump()
    }

    // MARK: - 输出

    /// 打开输出目录。
    func revealOutputDirectory() {
        guard let directory = outputDirectory else { return }
        NSWorkspace.shared.open(directory)
    }

    /// 在访达里选中某个输出文件。
    func reveal(_ job: UpscaleJob) {
        NSWorkspace.shared.activateFileViewerSelecting([job.outputURL])
    }
}
