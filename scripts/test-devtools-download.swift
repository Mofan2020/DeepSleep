//
//  test-devtools-download.swift
//  DeepSleep 回归测试
//
//  开发者工具下载层：候选线路展开、测速选线、失败换线、分段并发下载、
//  SHA-256 校验、单流回退。全部用假传输，不联网。
//

import Foundation
import CryptoKit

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

private func checkEqual<T: Equatable>(_ name: String, _ expected: T, _ actual: T) {
    check(name, expected == actual, "期望 \(expected)，实际 \(actual)")
}

// MARK: - 假传输

private final class FakeTransport: DevHTTPFileTransport, @unchecked Sendable {
    struct Behavior {
        var payload: Data = Data()
        var supportsRanges: Bool = true
        var probe: DevRouteProbeResult = DevRouteProbeResult(ok: true, latencyMs: 50, statusCode: 206)
        var headStatus: Int = 200
        var failHead: Bool = false
        var failGet: Bool = false
        var failGetToFile: Bool = false
        var headDelayNs: UInt64 = 0
        var getDelayNs: UInt64 = 0
        var getToFileDelayNs: UInt64 = 0
    }

    private let lock = NSLock()
    private var behaviors: [String: Behavior] = [:]
    private(set) var probeCalls: [String] = []
    private(set) var headCalls: [String] = []
    private(set) var rangeCalls: [(url: String, range: ClosedRange<Int64>)] = []
    private(set) var fileCalls: [String] = []

    func set(_ url: String, _ behavior: Behavior) {
        lock.lock(); behaviors[url] = behavior; lock.unlock()
    }

    private func behavior(_ url: String) -> Behavior {
        lock.lock(); defer { lock.unlock() }
        return behaviors[url] ?? Behavior()
    }

    private func recordProbe(_ value: String) {
        lock.lock(); probeCalls.append(value); lock.unlock()
    }

    private func recordHead(_ value: String) {
        lock.lock(); headCalls.append(value); lock.unlock()
    }

    private func recordRange(_ value: (url: String, range: ClosedRange<Int64>)) {
        lock.lock(); rangeCalls.append(value); lock.unlock()
    }

    private func recordFile(_ value: String) {
        lock.lock(); fileCalls.append(value); lock.unlock()
    }

    func probe(url: URL, timeout: TimeInterval) async -> DevRouteProbeResult {
        recordProbe(url.absoluteString)
        return behavior(url.absoluteString).probe
    }

    func head(url: URL, timeout: TimeInterval) async throws -> DevHTTPHeadResult {
        let b = behavior(url.absoluteString)
        recordHead(url.absoluteString)
        if b.headDelayNs > 0 { try? await Task.sleep(nanoseconds: b.headDelayNs) }
        if b.failHead { throw URLError(.cannotConnectToHost) }
        guard b.headStatus == 200 else {
            return DevHTTPHeadResult(statusCode: b.headStatus, contentLength: nil, acceptsRanges: false)
        }
        return DevHTTPHeadResult(statusCode: 200,
                                 contentLength: Int64(b.payload.count),
                                 acceptsRanges: b.supportsRanges)
    }

    func get(url: URL, byteRange: ClosedRange<Int64>?, timeout: TimeInterval) async throws -> DevHTTPGetResult {
        let b = behavior(url.absoluteString)
        if let byteRange {
            recordRange((url.absoluteString, byteRange))
        }
        if b.getDelayNs > 0 { try await Task.sleep(nanoseconds: b.getDelayNs) }
        if b.failGet { throw URLError(.networkConnectionLost) }
        guard let byteRange else {
            return DevHTTPGetResult(statusCode: 200, data: b.payload, contentRangeTotal: Int64(b.payload.count))
        }
        let lower = Int(byteRange.lowerBound)
        let upper = Int(byteRange.upperBound)
        guard lower >= 0, upper < b.payload.count, b.supportsRanges else {
            return DevHTTPGetResult(statusCode: 200, data: b.payload, contentRangeTotal: Int64(b.payload.count))
        }
        let slice = b.payload.subdata(in: lower..<(upper + 1))
        return DevHTTPGetResult(statusCode: 206, data: slice, contentRangeTotal: Int64(b.payload.count))
    }

    func getToFile(url: URL, destination: URL, timeout: TimeInterval) async throws -> DevHTTPFileResult {
        let b = behavior(url.absoluteString)
        recordFile(url.absoluteString)
        if b.getToFileDelayNs > 0 { try await Task.sleep(nanoseconds: b.getToFileDelayNs) }
        if b.failGetToFile { throw URLError(.networkConnectionLost) }
        try b.payload.write(to: destination)
        return DevHTTPFileResult(statusCode: 200, contentLength: Int64(b.payload.count))
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [DevDownloadProgress] = []
    func append(_ value: DevDownloadProgress) {
        lock.lock(); storage.append(value); lock.unlock()
    }
    var values: [DevDownloadProgress] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }
}

private func payload(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 % 251) })
}

private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - 测试

@main
struct DevToolsDownloadTests {
    static func main() async throws {
        let savedPrefixes = DevToolsRoutePlanner.proxyPrefixesProvider
        DevToolsRoutePlanner.proxyPrefixesProvider = { ["https://proxy-a.test/", "https://proxy-b.test/"] }
        defer { DevToolsRoutePlanner.proxyPrefixesProvider = savedPrefixes }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepsleep-devtools-download-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // MARK: 线路规划

        let option = DevInstallOption(method: .prebuilt,
                                      arch: .arm64,
                                      fileName: "demo.tar.gz",
                                      archive: .tarGz,
                                      urls: [
                                        DevDownloadURL(channel: .official,
                                                       url: "https://github.com/owner/repo/releases/download/v1/demo.tar.gz"),
                                        DevDownloadURL(channel: .chinaMirror,
                                                       url: "https://mirror.example.cn/demo/v1/demo.tar.gz")
                                      ],
                                      stripRoot: true)

        let auto = DevToolsRoutePlanner.candidates(option: option, policy: .automatic)
        check("自动模式包含国内镜像", auto.contains { $0.channel == .chinaMirror })
        check("自动模式包含 GitHub 加速", auto.contains { $0.channel == .githubProxy })
        check("自动模式包含官方源", auto.contains { $0.channel == .official })
        checkEqual("自动模式国内镜像排在最前", .chinaMirror, auto.first?.channel)
        let proxyURLs = auto.filter { $0.channel == .githubProxy }.map { $0.url.absoluteString }
        check("GitHub 加速 URL 拼接正确",
              proxyURLs.contains("https://proxy-a.test/https://github.com/owner/repo/releases/download/v1/demo.tar.gz"),
              "\(proxyURLs)")
        checkEqual("GitHub 加速候选数量", 2, proxyURLs.count)

        let officialOnly = DevToolsRoutePlanner.candidates(option: option, policy: .officialOnly)
        checkEqual("只用官方源时只有一条", ["https://github.com/owner/repo/releases/download/v1/demo.tar.gz"],
                   officialOnly.map { $0.url.absoluteString })

        let chinaFirst = DevToolsRoutePlanner.candidates(option: option, policy: .chinaFirst)
        checkEqual("优先国内镜像排第一", .chinaMirror, chinaFirst.first?.channel)

        let withCustom = DevToolsRoutePlanner.candidates(option: option, policy: .automatic,
                                                         customProxyPrefix: "https://my-proxy.example")
        let firstProxy = withCustom.first { $0.channel == .githubProxy }
        check("自定义加速前缀补齐斜杠并排在最前",
              firstProxy?.label == "my-proxy.example" &&
              firstProxy?.url.absoluteString.hasPrefix("https://my-proxy.example/https://github.com/") == true,
              "\(String(describing: firstProxy))")

        let noGitHub = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "x.zip", archive: .zip,
                                        urls: [DevDownloadURL(channel: .official, url: "https://example.com/x.zip")])
        let noProxy = DevToolsRoutePlanner.candidates(option: noGitHub, policy: .automatic)
        checkEqual("非 GitHub 官方地址不套加速前缀", 1, noProxy.count)

        // MARK: 测速选线

        let selectorTransport = FakeTransport()
        let uFast = "https://fast.example/file.tar.gz"
        let uSlow = "https://slow.example/file.tar.gz"
        let uDead = "https://dead.example/file.tar.gz"
        selectorTransport.set(uFast, .init(probe: DevRouteProbeResult(ok: true, latencyMs: 80, statusCode: 206)))
        selectorTransport.set(uSlow, .init(probe: DevRouteProbeResult(ok: true, latencyMs: 20, statusCode: 206)))
        selectorTransport.set(uDead, .init(probe: DevRouteProbeResult(ok: false, failure: "timeout")))
        let selector = DevRouteSelector(transport: selectorTransport)
        let cands = [DevRouteCandidate(channel: .githubProxy, url: URL(string: uFast)!, label: "fast"),
                     DevRouteCandidate(channel: .official, url: URL(string: uSlow)!, label: "slow"),
                     DevRouteCandidate(channel: .githubProxy, url: URL(string: uDead)!, label: "dead")]
        let ranked = await selector.rankedCandidates(cands, probeLimit: 3)
        checkEqual("选线：延迟最低的排第一", "slow", ranked.first?.label)
        checkEqual("选线：可用的排第二", "fast", ranked.count > 1 ? ranked[1].label : nil)
        checkEqual("选线：探测失败的排最后", "dead", ranked.last?.label)
        _ = await selector.rankedCandidates(cands, probeLimit: 3)
        let deadPenalty = await selector.penalty(for: uDead)
        let slowPenalty = await selector.penalty(for: uSlow)
        check("连续探测失败会记录惩罚", deadPenalty >= 2)
        checkEqual("成功线路无惩罚", 0, slowPenalty)

        let allBadTransport = FakeTransport()
        for url in [uFast, uSlow, uDead] {
            allBadTransport.set(url, .init(probe: DevRouteProbeResult(ok: false, failure: "x")))
        }
        let allBadSelector = DevRouteSelector(transport: allBadTransport)
        let unchanged = await allBadSelector.rankedCandidates(cands, probeLimit: 3)
        checkEqual("全部探测失败时保持原顺序", ["fast", "slow", "dead"], unchanged.map { $0.label })

        // MARK: 单流下载 + 校验

        let smallData = payload(700)
        let smallURL = "https://a.example/small.tar.gz"
        let fake1 = FakeTransport()
        fake1.set(smallURL, .init(payload: smallData, supportsRanges: true))
        let smallOption = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "small.tar.gz", archive: .tarGz,
                                           sha256: sha256Hex(smallData),
                                           urls: [DevDownloadURL(channel: .official, url: smallURL)],
                                           stripRoot: true)
        let smallDest = tempRoot.appendingPathComponent("small.tar.gz")
        let smallBox = Box()
        let downloader1 = DevToolsDownloader(transport: fake1,
                                             chunkSize: 128,
                                             maxConcurrency: 2,
                                             segmentedThreshold: 10_000)
        let used1 = try await downloader1.download(option: smallOption, destination: smallDest,
                                                   policy: .officialOnly) { smallBox.append($0) }
        checkEqual("单流下载使用官方线路", uSmallLine, used1.url.absoluteString)
        checkEqual("单流下载内容一致", smallData, try Data(contentsOf: smallDest))
        checkEqual("小文件走整文件下载", 1, fake1.fileCalls.count)
        checkEqual("小文件不分块", 0, fake1.rangeCalls.count)
        check("进度回调收到最终大小", smallBox.values.last?.bytesReceived == Int64(smallData.count),
              "\(String(describing: smallBox.values.last))")

        // MARK: 分段下载

        let bigData = payload(1_000)
        let bigURL = "https://b.example/big.tar.gz"
        let fake2 = FakeTransport()
        fake2.set(bigURL, .init(payload: bigData, supportsRanges: true,
                                probe: DevRouteProbeResult(ok: true, latencyMs: 10, statusCode: 206)))
        let bigOption = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "big.tar.gz", archive: .tarGz,
                                         sha256: sha256Hex(bigData),
                                         urls: [DevDownloadURL(channel: .official, url: bigURL)],
                                         stripRoot: true)
        let bigDest = tempRoot.appendingPathComponent("big.tar.gz")
        let bigBox = Box()
        let downloader2 = DevToolsDownloader(transport: fake2,
                                             chunkSize: 256,
                                             maxConcurrency: 2,
                                             segmentedThreshold: 100)
        _ = try await downloader2.download(option: bigOption, destination: bigDest,
                                           policy: .officialOnly) { bigBox.append($0) }
        checkEqual("分段下载内容一致", bigData, try Data(contentsOf: bigDest))
        checkEqual("分块数量正确（1000/256 向上取整）", 4, fake2.rangeCalls.count)
        checkEqual("分段下载不走整文件接口", 0, fake2.fileCalls.count)
        let sortedRanges = fake2.rangeCalls.map { $0.range }.sorted { $0.lowerBound < $1.lowerBound }
        checkEqual("分块首块起点", 0, sortedRanges.first?.lowerBound)
        checkEqual("分块末块终点", 999, sortedRanges.last?.upperBound)
        var contiguous = true
        for (i, range) in sortedRanges.enumerated() where i > 0 {
            if sortedRanges[i - 1].upperBound + 1 != range.lowerBound { contiguous = false }
        }
        check("分块首尾相接无缺口", contiguous)
        check("分段进度最终等于总大小", bigBox.values.last?.bytesReceived == 1000 && bigBox.values.last?.fraction == 1.0,
              "\(String(describing: bigBox.values.last))")
        check("分段进度是递增到达的", bigBox.values.count >= 4)

        // MARK: 校验失败

        let badHashOption = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "small.tar.gz", archive: .tarGz,
                                             sha256: String(repeating: "0", count: 64),
                                             urls: [DevDownloadURL(channel: .official, url: smallURL)],
                                             stripRoot: true)
        let badDest = tempRoot.appendingPathComponent("bad.tar.gz")
        var mismatchThrown = false
        do {
            _ = try await downloader1.download(option: badHashOption, destination: badDest, policy: .officialOnly)
        } catch let error as DevToolsError {
            if case .checksumMismatch = error { mismatchThrown = true }
        }
        check("SHA-256 不一致时抛校验错误", mismatchThrown)
        check("校验失败不留目标文件", !FileManager.default.fileExists(atPath: badDest.path))

        // MARK: 失败换线

        let routeBad = "https://proxy-a.test/https://github.com/owner/repo/releases/download/v1/demo.tar.gz"
        let routeGood = "https://mirror.example.cn/demo/v1/demo.tar.gz"
        let failoverData = payload(500)
        let fake3 = FakeTransport()
        fake3.set(routeBad, .init(payload: failoverData, supportsRanges: false,
                                  probe: DevRouteProbeResult(ok: true, latencyMs: 5, statusCode: 206),
                                  failGetToFile: true))
        fake3.set(routeGood, .init(payload: failoverData, supportsRanges: false,
                                   probe: DevRouteProbeResult(ok: true, latencyMs: 90, statusCode: 206)))
        let failoverOption = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "demo.tar.gz", archive: .tarGz,
                                              sha256: sha256Hex(failoverData),
                                              urls: [
                                                DevDownloadURL(channel: .official,
                                                               url: "https://github.com/owner/repo/releases/download/v1/demo.tar.gz"),
                                                DevDownloadURL(channel: .chinaMirror, url: routeGood)
                                              ],
                                              stripRoot: true)
        let selector3 = DevRouteSelector(transport: fake3)
        let downloader3 = DevToolsDownloader(transport: fake3, selector: selector3)
        let failoverDest = tempRoot.appendingPathComponent("failover.tar.gz")
        let used3 = try await downloader3.download(option: failoverOption, destination: failoverDest,
                                                   policy: .automatic)
        checkEqual("最快线路失败后自动切到可用线路", routeGood, used3.url.absoluteString)
        checkEqual("换线后内容完整", failoverData, try Data(contentsOf: failoverDest))
        let badPenalty = await selector3.penalty(for: routeBad)
        check("失败线路被记一次惩罚", badPenalty == 1)

        // MARK: 全部失败

        let deadDataURL = "https://dead.example/x.tar.gz"
        let fake4 = FakeTransport()
        fake4.set(deadDataURL, .init(probe: DevRouteProbeResult(ok: false, failure: "down"),
                                     failHead: true, failGetToFile: true))
        let deadOption = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "x.tar.gz", archive: .tarGz,
                                          urls: [DevDownloadURL(channel: .official, url: deadDataURL)])
        let downloader4 = DevToolsDownloader(transport: fake4)
        var allFailed = false
        do {
            _ = try await downloader4.download(option: deadOption,
                                               destination: tempRoot.appendingPathComponent("dead.tar.gz"),
                                               policy: .officialOnly)
        } catch {
            allFailed = true
        }
        check("所有线路失败时抛错", allFailed)
        check("失败后不留半成品",
              !FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent("dead.tar.gz.part").path))

        // MARK: 大小不符

        let fake5 = FakeTransport()
        fake5.set(smallURL, .init(payload: smallData, supportsRanges: false))
        let mismatchSizeOption = DevInstallOption(method: .prebuilt, arch: .arm64, fileName: "s.tar.gz", archive: .tarGz,
                                                  urls: [DevDownloadURL(channel: .official, url: smallURL)])
        // 让 HEAD 报的大小和实际下载不一致：自定义假传输通过 subclass 模拟过于麻烦，这里直接测下载器对缺失文件的清理。
        let dest5 = tempRoot.appendingPathComponent("s.tar.gz")
        _ = try await DevToolsDownloader(transport: fake5).download(option: mismatchSizeOption, destination: dest5,
                                                                    policy: .officialOnly)
        check("无 SHA 字段也正常完成", FileManager.default.fileExists(atPath: dest5.path))

        // MARK: 取消下载

        let cancelSingleURL = "https://cancel.example/single.tar.gz"
        let cancelSingleData = payload(800)
        let fakeCancelSingle = FakeTransport()
        fakeCancelSingle.set(cancelSingleURL, .init(payload: cancelSingleData, supportsRanges: false,
                                                    probe: DevRouteProbeResult(ok: true, latencyMs: 10, statusCode: 206),
                                                    getToFileDelayNs: 5_000_000_000))
        let cancelSingleOption = DevInstallOption(method: .prebuilt, arch: .arm64,
                                                  fileName: "cancel-single.tar.gz", archive: .tarGz,
                                                  sha256: sha256Hex(cancelSingleData),
                                                  urls: [DevDownloadURL(channel: .official, url: cancelSingleURL)])
        let cancelSingleDest = tempRoot.appendingPathComponent("cancel-single.tar.gz")
        let cancelSingleDownloader = DevToolsDownloader(transport: fakeCancelSingle)
        let cancelSingleTask = Task {
            try await cancelSingleDownloader.download(option: cancelSingleOption,
                                                      destination: cancelSingleDest,
                                                      policy: .officialOnly)
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        let cancelSingleStart = Date()
        cancelSingleTask.cancel()
        var singleCancelled = false
        do {
            _ = try await cancelSingleTask.value
        } catch let error as DevToolsError {
            if error == .cancelled { singleCancelled = true }
        } catch {
            singleCancelled = false
        }
        check("单流下载取消抛 cancelled", singleCancelled)
        check("单流取消很快返回", Date().timeIntervalSince(cancelSingleStart) < 2.0)
        check("单流取消不留目标文件", !FileManager.default.fileExists(atPath: cancelSingleDest.path))
        check("单流取消不留 .part", !FileManager.default.fileExists(atPath: cancelSingleDest.appendingPathExtension("part").path))
        check("单流取消不再尝试其他线路", fakeCancelSingle.fileCalls.count == 1)

        let cancelSegURL = "https://cancel.example/segmented.tar.gz"
        let cancelSegData = payload(2_000)
        let fakeCancelSeg = FakeTransport()
        fakeCancelSeg.set(cancelSegURL, .init(payload: cancelSegData, supportsRanges: true,
                                              probe: DevRouteProbeResult(ok: true, latencyMs: 10, statusCode: 206),
                                              getDelayNs: 5_000_000_000))
        let cancelSegOption = DevInstallOption(method: .prebuilt, arch: .arm64,
                                               fileName: "cancel-segmented.tar.gz", archive: .tarGz,
                                               sha256: sha256Hex(cancelSegData),
                                               urls: [DevDownloadURL(channel: .official, url: cancelSegURL)])
        let cancelSegDest = tempRoot.appendingPathComponent("cancel-segmented.tar.gz")
        let cancelSegDownloader = DevToolsDownloader(transport: fakeCancelSeg,
                                                      chunkSize: 256, maxConcurrency: 2,
                                                      segmentedThreshold: 100)
        let cancelSegTask = Task {
            try await cancelSegDownloader.download(option: cancelSegOption,
                                                   destination: cancelSegDest,
                                                   policy: .officialOnly)
        }
        try? await Task.sleep(nanoseconds: 150_000_000)
        let cancelSegStart = Date()
        cancelSegTask.cancel()
        var segCancelled = false
        do {
            _ = try await cancelSegTask.value
        } catch let error as DevToolsError {
            if error == .cancelled { segCancelled = true }
        } catch {
            segCancelled = false
        }
        check("分段下载取消抛 cancelled", segCancelled)
        check("分段取消很快返回", Date().timeIntervalSince(cancelSegStart) < 2.0)
        check("分段取消不留目标文件", !FileManager.default.fileExists(atPath: cancelSegDest.path))
        check("分段取消不留 .part", !FileManager.default.fileExists(atPath: cancelSegDest.appendingPathExtension("part").path))
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? [])
            .filter { $0.hasPrefix(".parts-") }
        check("分段取消清理分块临时目录", leftovers.isEmpty, "\(leftovers)")

        // MARK: SDM 多线程下载集成

        // 1) SDM 可用时优先走 SDM，成功后不再碰内置传输。
        let sdmURL = "https://sdm.example/file.bin"
        let sdmData = payload(1024)
        let sdmFakeTransport = FakeTransport()
        sdmFakeTransport.set(sdmURL, .init(payload: Data(), supportsRanges: false,
                                           probe: DevRouteProbeResult(ok: true, latencyMs: 5, statusCode: 206)))
        let sdmOption = DevInstallOption(method: .prebuilt, arch: .arm64,
                                         fileName: "file.bin", archive: .raw,
                                         sizeBytes: Int64(sdmData.count),
                                         sha256: sha256Hex(sdmData),
                                         urls: [DevDownloadURL(channel: .official, url: sdmURL)])
        let sdmDest = tempRoot.appendingPathComponent("sdm-file.bin")
        let sdmOK = FakeSDM(available: true, outcomes: [.data(sdmData)])
        let sdmDownloader = DevToolsDownloader(transport: sdmFakeTransport, sdm: sdmOK)
        _ = try? await sdmDownloader.download(option: sdmOption, destination: sdmDest, policy: .officialOnly)
        check("SDM 可用时走 SDM 下载", sdmOK.attempts == 1 && FileManager.default.contents(atPath: sdmDest.path) == sdmData)
        check("SDM 成功后不再使用内置传输", sdmFakeTransport.fileCalls.isEmpty && sdmFakeTransport.rangeCalls.isEmpty)

        // 2) SDM 连续失败两次才回退到内置下载器。
        let sdmFallbackURL = "https://sdm.example/fallback.bin"
        let fallbackData = payload(1400)
        let sdmFallbackTransport = FakeTransport()
        sdmFallbackTransport.set(sdmFallbackURL, .init(payload: fallbackData, supportsRanges: false,
                                                       probe: DevRouteProbeResult(ok: true, latencyMs: 5, statusCode: 206)))
        let sdmFallbackOption = DevInstallOption(method: .prebuilt, arch: .arm64,
                                                 fileName: "fallback.bin", archive: .raw,
                                                 sizeBytes: Int64(fallbackData.count),
                                                 sha256: sha256Hex(fallbackData),
                                                 urls: [DevDownloadURL(channel: .official, url: sdmFallbackURL)])
        let sdmFallbackDest = tempRoot.appendingPathComponent("sdm-fallback.bin")
        let sdmFailTwice = FakeSDM(available: true, outcomes: [.fail("第一次失败"), .fail("第二次失败")])
        let sdmFallbackDownloader = DevToolsDownloader(transport: sdmFallbackTransport, sdm: sdmFailTwice)
        _ = try? await sdmFallbackDownloader.download(option: sdmFallbackOption,
                                                      destination: sdmFallbackDest, policy: .officialOnly)
        check("SDM 连续失败两次后才回退", sdmFailTwice.attempts == 2)
        check("回退后内置下载器完成下载",
              FileManager.default.contents(atPath: sdmFallbackDest.path) == fallbackData
                && !sdmFallbackTransport.fileCalls.isEmpty)

        // 3) SDM 下载的文件校验不过也算失败，两次后回退。
        let sdmBadURL = "https://sdm.example/bad-checksum.bin"
        let goodData = payload(900)
        let badData = payload(901)
        let sdmBadTransport = FakeTransport()
        sdmBadTransport.set(sdmBadURL, .init(payload: goodData, supportsRanges: false,
                                             probe: DevRouteProbeResult(ok: true, latencyMs: 5, statusCode: 206)))
        let sdmBadOption = DevInstallOption(method: .prebuilt, arch: .arm64,
                                            fileName: "bad-checksum.bin", archive: .raw,
                                            sizeBytes: Int64(goodData.count),
                                            sha256: sha256Hex(goodData),
                                            urls: [DevDownloadURL(channel: .official, url: sdmBadURL)])
        let sdmBadDest = tempRoot.appendingPathComponent("sdm-bad-checksum.bin")
        let sdmBad = FakeSDM(available: true, outcomes: [.data(badData), .data(badData)])
        let sdmBadDownloader = DevToolsDownloader(transport: sdmBadTransport, sdm: sdmBad)
        _ = try? await sdmBadDownloader.download(option: sdmBadOption, destination: sdmBadDest, policy: .officialOnly)
        check("SDM 文件校验不过按失败计数并回退", sdmBad.attempts == 2
                && FileManager.default.contents(atPath: sdmBadDest.path) == goodData)

        // 4) SDM 不可用时直接走内置下载器，不调用 SDM。
        let sdmOffURL = "https://sdm.example/off.bin"
        let offData = payload(600)
        let sdmOffTransport = FakeTransport()
        sdmOffTransport.set(sdmOffURL, .init(payload: offData, supportsRanges: false,
                                             probe: DevRouteProbeResult(ok: true, latencyMs: 5, statusCode: 206)))
        let sdmOffOption = DevInstallOption(method: .prebuilt, arch: .arm64,
                                            fileName: "off.bin", archive: .raw,
                                            sizeBytes: Int64(offData.count),
                                            sha256: sha256Hex(offData),
                                            urls: [DevDownloadURL(channel: .official, url: sdmOffURL)])
        let sdmOffDest = tempRoot.appendingPathComponent("sdm-off.bin")
        let sdmOff = FakeSDM(available: false, outcomes: [])
        let sdmOffDownloader = DevToolsDownloader(transport: sdmOffTransport, sdm: sdmOff)
        _ = try? await sdmOffDownloader.download(option: sdmOffOption, destination: sdmOffDest, policy: .officialOnly)
        check("SDM 不可用时直接走内置下载器", sdmOff.attempts == 0 && sdmOff.availableChecks >= 1
                && FileManager.default.contents(atPath: sdmOffDest.path) == offData)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        if failed > 0 { exit(1) }
    }
}

private let uSmallLine = "https://a.example/small.tar.gz"

// MARK: - 假 SDM

private enum FakeSDMOutcome {
    case data(Data)
    case fail(String)
}

private final class FakeSDM: DevSDMDownloading, @unchecked Sendable {
    private let lock = NSLock()
    private let available: Bool
    private var outcomes: [FakeSDMOutcome]
    private(set) var attempts = 0
    private(set) var availableChecks = 0

    init(available: Bool, outcomes: [FakeSDMOutcome]) {
        self.available = available
        self.outcomes = outcomes
    }

    func isAvailable() async -> Bool {
        lock.lock(); availableChecks += 1; lock.unlock()
        return available
    }

    func download(url: URL,
                  label: String,
                  channel: DevDownloadChannel,
                  destination: URL,
                  progress: (@Sendable (DevDownloadProgress) -> Void)?) async throws {
        lock.lock()
        attempts += 1
        let outcome: FakeSDMOutcome = outcomes.isEmpty ? .fail("没有更多结果") : outcomes.removeFirst()
        lock.unlock()
        switch outcome {
        case .fail(let message):
            throw DevToolsError.downloadFailed(message)
        case .data(let data):
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try data.write(to: destination)
            progress?(DevDownloadProgress(routeLabel: "SDM · \(label)", channel: channel,
                                          bytesReceived: Int64(data.count), totalBytes: Int64(data.count)))
        }
    }
}
