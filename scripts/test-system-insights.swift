//
//  test-system-insights.swift
//  DeepSleep 自测
//
//  验证系统监控的智能洞察判据。
//
//  跑：
//    swiftc -parse-as-library Shared/SystemInsights.swift Shared/SystemMetrics.swift \
//      scripts/test-system-insights.swift -o /tmp/t_insights && /tmp/t_insights
//
//  这套断言盯的是**判据**，不是措辞 —— 判据错了界面会给用户错误建议，
//  而这种错误在界面上看不出来（数字是真的，结论是错的）。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ condition: Bool, _ name: String) {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)")
    }
}

/// 造一段历史，CPU 与内存都给定值。
private func history(cpu: [Double], memory: [Double]) -> [SystemMetrics.HistorySample] {
    let count = max(cpu.count, memory.count)
    var samples: [SystemMetrics.HistorySample] = []
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    for index in 0..<count {
        samples.append(SystemMetrics.HistorySample(
            timestamp: base.addingTimeInterval(Double(index)),
            cpuPercent: index < cpu.count ? cpu[index] : (cpu.last ?? 0),
            memoryPercent: index < memory.count ? memory[index] : (memory.last ?? 0),
            cpuTempCelsius: nil
        ))
    }
    return samples
}

// MARK: - CPU

private func testSustainedCPU() {
    // 连续 10 次都 90% 以上 → 应当报持续满载。
    let hot = history(cpu: Array(repeating: 92, count: 12), memory: Array(repeating: 40, count: 12))
    let hotInsights = SystemInsightEngine.analyze(InsightInput(
        history: hot, cpuPercent: 92, coreCount: 8
    ))
    check(hotInsights.contains { $0.id == "cpu.sustained-high" },
          "CPU：连续满载会报出来")

    // 只有一次峰值，其余很低 → 不应报。
    var spike = Array(repeating: 20.0, count: 11)
    spike[11 - 1] = 99
    let spikeInsights = SystemInsightEngine.analyze(InsightInput(
        history: history(cpu: spike, memory: Array(repeating: 40, count: 11)),
        cpuPercent: 99,
        coreCount: 8
    ))
    check(!spikeInsights.contains { $0.id == "cpu.sustained-high" },
          "CPU：单次峰值不报持续满载")

    // 历史不足 → 不该硬报（数据不够说明「持续」）。
    let few = history(cpu: [95, 96], memory: [40, 40])
    let fewInsights = SystemInsightEngine.analyze(InsightInput(
        history: few, cpuPercent: 96, coreCount: 8
    ))
    check(!fewInsights.contains { $0.id == "cpu.sustained-high" },
          "CPU：历史太少时不报持续满载")
}

private func testCoreSaturation() {
    // 全部核心 95% → 「所有核心」。
    let all = SystemInsightEngine.analyze(InsightInput(
        cpuPercent: 95, perCoreCPU: [95, 96, 94, 97], coreCount: 4
    ))
    check(all.contains { $0.id == "cpu.all-cores-saturated" }, "CPU：全核满载报出来")
    check(!all.contains { $0.id == "cpu.some-cores-saturated" }, "CPU：全核满载不重复报部分核")

    // 只有 1 个核心 95% → 「部分核心」。
    let some = SystemInsightEngine.analyze(InsightInput(
        cpuPercent: 30, perCoreCPU: [95, 10, 8, 12], coreCount: 4
    ))
    check(some.contains { $0.id == "cpu.some-cores-saturated" }, "CPU：单核满载报部分核")
    check(!some.contains { $0.id == "cpu.all-cores-saturated" }, "CPU：单核满载不报全核")

    // 都低 → 都不报。
    let calm = SystemInsightEngine.analyze(InsightInput(
        cpuPercent: 12, perCoreCPU: [10, 15, 8, 14], coreCount: 4
    ))
    check(!calm.contains { $0.id.hasPrefix("cpu.") }, "CPU：都低时不出 CPU 洞察")
}

// MARK: - 内存

private func testMemoryCompression() {
    let total: UInt64 = 16 * 1024 * 1024 * 1024
    let heavy = SystemMetrics.MemoryBreakdown(
        totalBytes: total,
        appBytes: 6 * 1024 * 1024 * 1024,
        wiredBytes: 2 * 1024 * 1024 * 1024,
        compressedBytes: 4 * 1024 * 1024 * 1024,   // 25%
        cachedBytes: 2 * 1024 * 1024 * 1024,
        freeBytes: 2 * 1024 * 1024 * 1024,
        swapUsedBytes: 6 * 1024 * 1024 * 1024,     // swap 高
        swapTotalBytes: 16 * 1024 * 1024 * 1024
    )
    let insights = SystemInsightEngine.analyze(InsightInput(
        memoryPercent: heavy.usedPercent, memoryDetail: heavy, coreCount: 8
    ))
    check(insights.contains { $0.id == "memory.compression-high" }, "内存：压缩占比高会报")
    check(insights.contains { $0.id == "memory.swap-high" }, "内存：swap 高会报")

    // 压缩占比低 → 不报。
    let light = SystemMetrics.MemoryBreakdown(
        totalBytes: total,
        appBytes: 3 * 1024 * 1024 * 1024,
        wiredBytes: 2 * 1024 * 1024 * 1024,
        compressedBytes: 512 * 1024 * 1024,        // 3%
        cachedBytes: 6 * 1024 * 1024 * 1024,
        freeBytes: 4 * 1024 * 1024 * 1024,
        swapUsedBytes: 0,
        swapTotalBytes: 16 * 1024 * 1024 * 1024
    )
    let lightInsights = SystemInsightEngine.analyze(InsightInput(
        memoryPercent: light.usedPercent, memoryDetail: light, coreCount: 8
    ))
    check(!lightInsights.contains { $0.id == "memory.compression-high" },
          "内存：压缩占比低时不报")
    check(!lightInsights.contains { $0.id == "memory.swap-high" },
          "内存：没用 swap 时不报")
}

private func testRisingMemory() {
    // 单调上涨 → 报泄漏。
    let rising = Array(stride(from: 40.0, through: 70.0, by: 2.0))
    let risingInsights = SystemInsightEngine.analyze(InsightInput(
        history: history(cpu: Array(repeating: 10, count: rising.count), memory: rising),
        memoryPercent: 70, coreCount: 8
    ))
    check(risingInsights.contains { $0.id == "memory.rising" }, "内存：单调上涨报出来")

    // 锯齿（涨了又回落）→ 不报。这是防误报的关键一条。
    //
    // 这组数据的「后半段平均」比前半段高 13 个点（涨幅足够），
    // 所以会通过涨幅判据、走到「回落」判据那一行 —— 必须由回落判据拦下来。
    // 如果回落判据写错（比如看波动幅度、或者干脆不判），这条会红。
    let sawtooth: [Double] =
        Array(repeating: 40.0, count: 10)
        + [55, 56, 45, 56, 57, 45, 57, 58, 45, 58]
    let sawInsights = SystemInsightEngine.analyze(InsightInput(
        history: history(cpu: Array(repeating: 10, count: sawtooth.count), memory: sawtooth),
        memoryPercent: 58, coreCount: 8
    ))
    check(!sawInsights.contains { $0.id == "memory.rising" }, "内存：正常锯齿不报泄漏")

    // 平稳 → 不报。
    let flat = Array(repeating: 55.0, count: 20)
    let flatInsights = SystemInsightEngine.analyze(InsightInput(
        history: history(cpu: Array(repeating: 10, count: 20), memory: flat),
        memoryPercent: 55, coreCount: 8
    ))
    check(!flatInsights.contains { $0.id == "memory.rising" }, "内存：平稳时不报")
}

// MARK: - 温度

private func testThermal() {
    let critical = SystemInsightEngine.analyze(InsightInput(coreCount: 8, cpuTempCelsius: 98))
    check(critical.contains { $0.id == "thermal.critical" }, "温度：98 度报严重")

    let warm = SystemInsightEngine.analyze(InsightInput(coreCount: 8, cpuTempCelsius: 88))
    check(warm.contains { $0.id == "thermal.high" }, "温度：88 度报偏高")
    check(!warm.contains { $0.id == "thermal.critical" }, "温度：88 度不报严重")

    let cool = SystemInsightEngine.analyze(InsightInput(coreCount: 8, cpuTempCelsius: 50))
    check(!cool.contains { $0.id.hasPrefix("thermal.") }, "温度：正常温度不报")

    let unknown = SystemInsightEngine.analyze(InsightInput(coreCount: 8, cpuTempCelsius: nil))
    check(!unknown.contains { $0.id.hasPrefix("thermal.") }, "温度：读不到时不报")
}

// MARK: - 磁盘

private func testDisk() {
    let total: UInt64 = 500 * 1024 * 1024 * 1024
    let full = SystemMetrics.DiskVolume(
        name: "Macintosh HD", mountPath: "/", totalBytes: total,
        availableBytes: total / 20, isRemovable: false          // 95% 已用
    )
    let insights = SystemInsightEngine.analyze(InsightInput(volumes: [full], coreCount: 8))
    check(insights.contains { $0.id == "disk./" }, "磁盘：95% 已用报空间不足")
    check(insights.contains { $0.severity == .critical }, "磁盘：95% 已用是严重级")

    let roomy = SystemMetrics.DiskVolume(
        name: "Macintosh HD", mountPath: "/", totalBytes: total,
        availableBytes: total / 2, isRemovable: false
    )
    let roomyInsights = SystemInsightEngine.analyze(InsightInput(volumes: [roomy], coreCount: 8))
    check(!roomyInsights.contains { $0.id.hasPrefix("disk.") }, "磁盘：空间充足时不报")

    // 可用量读不到 → 不报（不能拿 0 冒充）。
    let unknown = SystemMetrics.DiskVolume(
        name: "USB", mountPath: "/Volumes/USB", totalBytes: total,
        availableBytes: nil, isRemovable: true
    )
    let unknownInsights = SystemInsightEngine.analyze(InsightInput(volumes: [unknown], coreCount: 8))
    check(!unknownInsights.contains { $0.id.hasPrefix("disk.") }, "磁盘：读不到可用量时不报")
}

// MARK: - 负载

private func testLoad() {
    let queued = SystemInsightEngine.analyze(InsightInput(loadAverage: 12, coreCount: 8))
    check(queued.contains { $0.id == "load.queued" }, "负载：超过核数时报排队")

    let idle = SystemInsightEngine.analyze(InsightInput(loadAverage: 1.5, coreCount: 8))
    check(!idle.contains { $0.id == "load.queued" }, "负载：低于核数时不报")
}

// MARK: - 排序与空态

private func testOrdering() {
    // 一条 critical + 一条 notice → critical 排在前面。
    let total: UInt64 = 100 * 1024 * 1024 * 1024
    let full = SystemMetrics.DiskVolume(
        name: "Disk", mountPath: "/", totalBytes: total,
        availableBytes: total / 100, isRemovable: false   // 99% 已用 → critical
    )
    let insights = SystemInsightEngine.analyze(InsightInput(
        volumes: [full],
        coreCount: 8,
        cpuTempCelsius: 88                 // notice
    ))
    check(insights.count >= 2, "排序：两条洞察都出来了")
    check(insights.first?.severity == .critical, "排序：最严重的排在第一位")
    check(insights.first!.severity >= insights.last!.severity, "排序：整体按严重程度倒序")
}

private func testEmpty() {
    let nothing = SystemInsightEngine.analyze(InsightInput(coreCount: 8))
    check(nothing.isEmpty, "空态：什么指标都没有时不出洞察")
}

private func testNoLooseAdvice() {
    // 「温度偏高」是事实，不该硬给建议。
    let warm = SystemInsightEngine.analyze(InsightInput(coreCount: 8, cpuTempCelsius: 88))
    if let high = warm.first(where: { $0.id == "thermal.high" }) {
        check(high.suggestion == nil, "措辞：事实类洞察不硬凑建议")
        check(!high.evidence.isEmpty, "措辞：事实类洞察带具体数字")
    } else {
        check(false, "措辞：应当有 temperature.high")
    }
}

// MARK: - 温度趋势

private func testThermalRising() {
    // 温度从 60 升到 68：持续升温要报。
    var samples: [SystemMetrics.HistorySample] = []
    let base = Date(timeIntervalSince1970: 1_700_000_000)
    for index in 0..<10 {
        samples.append(SystemMetrics.HistorySample(
            timestamp: base.addingTimeInterval(Double(index)),
            cpuPercent: 30,
            memoryPercent: 40,
            cpuTempCelsius: index < 5 ? 60 : 68
        ))
    }
    let rising = SystemInsightEngine.analyze(InsightInput(
        history: samples, cpuPercent: 30, cpuTempCelsius: 68
    ))
    check(rising.contains { $0.id == "thermal.rising" }, "温度：持续升温报出来")

    // 平稳温度不报。
    let flatSamples = samples.map {
        SystemMetrics.HistorySample(timestamp: $0.timestamp, cpuPercent: 30,
                                    memoryPercent: 40, cpuTempCelsius: 62)
    }
    let flat = SystemInsightEngine.analyze(InsightInput(
        history: flatSamples, cpuPercent: 30, cpuTempCelsius: 62
    ))
    check(!flat.contains { $0.id == "thermal.rising" }, "温度：平稳时不报")
}

// MARK: - 网络

private func testNetworkThroughput() {
    // 下载 20 MB/s：报高速传输。
    let fast = SystemInsightEngine.analyze(InsightInput(
        network: SystemMetrics.NetworkRate(downloadBytesPerSecond: 20 * 1024 * 1024,
                                           uploadBytesPerSecond: 100 * 1024)
    ))
    check(fast.contains { $0.id == "network.high-throughput" }, "网络：下载快时报出来")

    // 上传 6 MB/s：也报。
    let up = SystemInsightEngine.analyze(InsightInput(
        network: SystemMetrics.NetworkRate(downloadBytesPerSecond: 0,
                                           uploadBytesPerSecond: 6 * 1024 * 1024)
    ))
    check(up.contains { $0.id == "network.high-throughput" }, "网络：上传快时报出来")

    // 低速不报。
    let slow = SystemInsightEngine.analyze(InsightInput(
        network: SystemMetrics.NetworkRate(downloadBytesPerSecond: 512 * 1024,
                                           uploadBytesPerSecond: 64 * 1024)
    ))
    check(!slow.contains { $0.id == "network.high-throughput" }, "网络：低速时不报")

    // 没有网络数据不报。
    let none = SystemInsightEngine.analyze(InsightInput())
    check(!none.contains { $0.id == "network.high-throughput" }, "网络：没有数据时不报")
}

// MARK: - 刚开机

private func testUptimeNote() {
    let hot = history(cpu: Array(repeating: 92, count: 12), memory: Array(repeating: 40, count: 12))
    let justBooted = SystemInsightEngine.analyze(InsightInput(
        history: hot, cpuPercent: 92, coreCount: 8, uptimeSeconds: 120
    ))
    if let insight = justBooted.first(where: { $0.id == "cpu.sustained-high" }) {
        check(insight.evidence.contains("刚启动"), "CPU：刚开机时依据里写明原因")
    } else {
        check(false, "CPU：刚开机时应当仍报持续满载")
    }

    let longRun = SystemInsightEngine.analyze(InsightInput(
        history: hot, cpuPercent: 92, coreCount: 8, uptimeSeconds: 3600
    ))
    if let insight = longRun.first(where: { $0.id == "cpu.sustained-high" }) {
        check(!insight.evidence.contains("刚启动"), "CPU：运行久了不写刚开机原因")
    } else {
        check(false, "CPU：持续满载应当报出来")
    }
}

// MARK: - 入口

@main
struct TestEntry {
    static func main() {
        testSustainedCPU()
        testCoreSaturation()
        testMemoryCompression()
        testRisingMemory()
        testThermal()
        testThermalRising()
        testNetworkThroughput()
        testUptimeNote()
        testDisk()
        testLoad()
        testOrdering()
        testEmpty()
        testNoLooseAdvice()

        print("")
        if failed == 0 {
            print("OK: \(passed) 项断言全部通过")
            exit(0)
        } else {
            print("FAIL: \(failed) 项失败 / 共 \(passed + failed) 项")
            exit(1)
        }
    }
}
