//
//  MiniUptimeRuntime.swift
//  Deep Sleep
//
//  把 Mini Uptime 的两个回调（故障通知、WebUI 实时状态源）在应用启动时就接好。
//
//  以前这两个回调挂在 MiniUptimeView 的 `.task` 里：监控循环本身开机自动恢复，
//  但用户没打开过页面时回调是空的，站点挂了不会发通知、WebUI 也没有系统状态栏。
//  现在由 AppDelegate 在恢复监控之前调用一次；页面挂载时再调一次是无害的（幂等）。
//

import Foundation

@MainActor
enum MiniUptimeRuntime {

    /// 接通故障通知与 WebUI 的实时系统状态源。重复调用结果相同。
    static func wireAppHooks() {
        MiniUptimeWebServer.liveStatusSource = {
            let sample = SystemMetricsCollector.shared.sample
            var status = MiniUptimeSystemStatus()
            status.cpuPercent = sample.overallCPUPercent
            status.memoryPercent = sample.memory?.usedPercent
            status.cpuTemperatureCelsius = ThermalMonitor.shared.hottestCelsius
            status.downloadBytesPerSecond = sample.network?.downloadBytesPerSecond
            status.uploadBytesPerSecond = sample.network?.uploadBytesPerSecond
            status.loadAverage = sample.loadAverage.first
            status.sampledAt = sample.sampledAt
            return status.isEmpty ? nil : status
        }
        MiniUptimeService.shared.onTransitionToDown = { monitor in
            MiniUptimeNotifier.postDown(monitor)
        }
    }
}
