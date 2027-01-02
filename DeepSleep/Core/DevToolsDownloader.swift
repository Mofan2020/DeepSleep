//
//  DevToolsDownloader.swift
//  Deep Sleep
//
//  开发者工具的下载器：
//  - URLSession 传输实现（HEAD 探测 / Range 分块 / 整文件直落盘）；
//  - 自动测速选线（DevRouteSelector）→ 失败自动换下一条线路；
//  - 大文件分段并发下载（默认 4 条连接 × 4MB 分块）+ 单流回退；
//  - 下载完校验大小与 SHA-256；取消时清掉半成品。
//

import Foundation
import CryptoKit

// MARK: - 进度

public struct DevDownloadProgress: Sendable {
    public let routeLabel: String
    public let channel: DevDownloadChannel
    public let bytesReceived: Int64
    public let totalBytes: Int64?

    public var fraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, Double(bytesReceived) / Double(totalBytes))
    }

    public init(routeLabel: String,
                channel: DevDownloadChannel,
                bytesReceived: Int64,
                totalBytes: Int64?) {
        self.routeLabel = routeLabel
        self.channel = channel
        self.bytesReceived = bytesReceived
        self.totalBytes = totalBytes
    }
}

public struct DevHTTPFileResult: Sendable {
    public var statusCode: Int
    public var contentLength: Int64?

    public init(statusCode: Int, contentLength: Int64? = nil) {
        self.statusCode = statusCode
        self.contentLength = contentLength
    }
}

// MARK: - 传输协议扩展（整文件）

public protocol DevHTTPFileTransport: DevHTTPTransport {
    func getToFile(url: URL, destination: URL, timeout: TimeInterval) async throws -> DevHTTPFileResult
}

// MARK: - URLSession 实现

public final class URLSessionDevTransport: DevHTTPFileTransport, @unchecked Sendable {

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 3600
            configuration.httpMaximumConnectionsPerHost = 6
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.waitsForConnectivity = false
            self.session = URLSession(configuration: configuration)
        }
    }

    private func makeRequest(_ url: URL, method: String, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("DeepSleep-DevTools/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        return request
    }

    public func probe(url: URL, timeout: TimeInterval) async -> DevRouteProbeResult {
        if Task.isCancelled { return DevRouteProbeResult(ok: false, failure: "已取消") }
        let start = Date()
        var request = makeRequest(url, method: "GET", timeout: timeout)
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else {
                return DevRouteProbeResult(ok: false, failure: "非 HTTP 响应")
            }
            let latency = Int(Date().timeIntervalSince(start) * 1000)
            guard (200..<300).contains(http.statusCode) else {
                return DevRouteProbeResult(ok: false, latencyMs: latency,
                                           statusCode: http.statusCode,
                                           failure: "HTTP \(http.statusCode)")
            }
            // 读到第一个字节才算「线路真的能出数据」。读完就取消，不下载整个文件。
            var iterator = bytes.makeAsyncIterator()
            let first = try await iterator.next()
            guard first != nil else {
                return DevRouteProbeResult(ok: false, latencyMs: latency,
                                           statusCode: http.statusCode, failure: "响应为空")
            }
            return DevRouteProbeResult(ok: true, latencyMs: latency, statusCode: http.statusCode)
        } catch {
            return DevRouteProbeResult(ok: false, failure: error.localizedDescription)
        }
    }

    public func head(url: URL, timeout: TimeInterval) async throws -> DevHTTPHeadResult {
        if Task.isCancelled { throw CancellationError() }
        let request = makeRequest(url, method: "HEAD", timeout: timeout)
        let (_, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DevToolsError.downloadFailed("非 HTTP 响应")
        }
        let length: Int64? = {
            if let value = http.value(forHTTPHeaderField: "Content-Length"), let n = Int64(value) {
                return n
            }
            if http.expectedContentLength > 0 { return http.expectedContentLength }
            return nil
        }()
        let accepts = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes")
        return DevHTTPHeadResult(statusCode: http.statusCode, contentLength: length, acceptsRanges: accepts)
    }

    public func get(url: URL, byteRange: ClosedRange<Int64>?, timeout: TimeInterval) async throws -> DevHTTPGetResult {
        if Task.isCancelled { throw CancellationError() }
        var request = makeRequest(url, method: "GET", timeout: timeout)
        if let byteRange {
            request.setValue("bytes=\(byteRange.lowerBound)-\(byteRange.upperBound)", forHTTPHeaderField: "Range")
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DevToolsError.downloadFailed("非 HTTP 响应")
        }
        guard http.statusCode == 200 || http.statusCode == 206 else {
            throw DevToolsError.httpStatus(http.statusCode, url.absoluteString)
        }
        var total: Int64?
        if let contentRange = http.value(forHTTPHeaderField: "Content-Range") {
            // 形如 "bytes 0-1023/123456"
            if let slash = contentRange.lastIndex(of: "/") {
                let tail = contentRange[contentRange.index(after: slash)...]
                total = Int64(tail.trimmingCharacters(in: .whitespaces))
            }
        }
        return DevHTTPGetResult(statusCode: http.statusCode, data: data, contentRangeTotal: total)
    }

    public func getToFile(url: URL, destination: URL, timeout: TimeInterval) async throws -> DevHTTPFileResult {
        if Task.isCancelled { throw CancellationError() }
        let request = makeRequest(url, method: "GET", timeout: timeout)
        let (tempURL, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DevToolsError.downloadFailed("非 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw DevToolsError.httpStatus(http.statusCode, url.absoluteString)
        }
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        do {
            try manager.moveItem(at: tempURL, to: destination)
        } catch {
            // 跨卷时 move 会失败，退回 copy + 删除。
            try manager.copyItem(at: tempURL, to: destination)
            try? manager.removeItem(at: tempURL)
        }
        let length: Int64? = {
            if let value = http.value(forHTTPHeaderField: "Content-Length"), let n = Int64(value) { return n }
            return nil
        }()
        return DevHTTPFileResult(statusCode: http.statusCode, contentLength: length)
    }
}

// MARK: - 下载器

public final class DevToolsDownloader: @unchecked Sendable {

    private let transport: any DevHTTPFileTransport
    private let selector: DevRouteSelector
    private let chunkSize: Int64
    private let maxConcurrency: Int
    private let segmentedThreshold: Int64
    private let sdm: (any DevSDMDownloading)?

    /// - Parameters:
    ///   - chunkSize: 分段下载的单块大小，默认 4MB。
    ///   - maxConcurrency: 同时下载的分块数，默认 4。
    ///   - segmentedThreshold: 文件大于这个字节数且服务器支持 Range 才分段，默认 16MB。
    ///   - sdm: SuperDownloadManager 多线程下载；默认 nil 表示只用内置下载器，
    ///     生产代码由 DevToolsService 传入 `SDMDownloadService.shared`。
    public init(transport: any DevHTTPFileTransport = URLSessionDevTransport(),
                selector: DevRouteSelector? = nil,
                chunkSize: Int64 = 4 * 1024 * 1024,
                maxConcurrency: Int = 4,
                segmentedThreshold: Int64 = 16 * 1024 * 1024,
                sdm: (any DevSDMDownloading)? = nil) {
        self.transport = transport
        self.selector = selector ?? DevRouteSelector(transport: transport)
        self.chunkSize = chunkSize
        self.maxConcurrency = max(1, maxConcurrency)
        self.segmentedThreshold = segmentedThreshold
        self.sdm = sdm
    }

    public var routeSelector: DevRouteSelector { selector }

    /// 下载一个安装包的主归档到 `destination`。返回实际成功使用的线路。
    @discardableResult
    public func download(option: DevInstallOption,
                         destination: URL,
                         policy: DevDownloadPolicy = .automatic,
                         customProxyPrefix: String? = nil,
                         preferredRouteURL: URL? = nil,
                         probeLimit: Int = 6,
                         progress: (@Sendable (DevDownloadProgress) -> Void)? = nil) async throws -> DevRouteCandidate {
        try await download(part: option.parts[0], destination: destination,
                           policy: policy, customProxyPrefix: customProxyPrefix,
                           preferredRouteURL: preferredRouteURL,
                           probeLimit: probeLimit, progress: progress)
    }

    /// 下载单个归档（主归档或附加归档）到 `destination`。
    @discardableResult
    public func download(part: DevInstallPart,
                         destination: URL,
                         policy: DevDownloadPolicy = .automatic,
                         customProxyPrefix: String? = nil,
                         preferredRouteURL: URL? = nil,
                         probeLimit: Int = 6,
                         progress: (@Sendable (DevDownloadProgress) -> Void)? = nil) async throws -> DevRouteCandidate {
        let candidateOption = DevInstallOption(method: .prebuilt, fileName: part.fileName,
                                                archive: part.archive, sizeBytes: part.sizeBytes,
                                                sha256: part.sha256, md5: part.md5,
                                                urls: part.urls, stripRoot: part.stripRoot)
        let candidates = DevToolsRoutePlanner.candidates(option: candidateOption,
                                                         policy: policy,
                                                         customProxyPrefix: customProxyPrefix)
        guard !candidates.isEmpty else {
            throw DevToolsError.downloadFailed(L10n.t("没有可用的下载地址"))
        }
        let ranked = await selector.rankedCandidates(candidates, probeLimit: probeLimit)
        if Task.isCancelled { throw DevToolsError.cancelled }
        // 用户在下载前选了线路：把它排在最前，失败后仍按测速顺序自动换下一条。
        let ordered: [DevRouteCandidate]
        if let preferredRouteURL,
           let preferred = candidates.first(where: { $0.url == preferredRouteURL }) {
            ordered = [preferred] + ranked.filter { $0.url != preferredRouteURL }
        } else {
            ordered = ranked
        }

        var lastError: Error = DevToolsError.downloadFailed(L10n.t("所有线路都失败了"))
        // 先走 SDM 多线程下载（集成在应用里、默认启用）。SDM 只有在连续失败
        // 两次后才回退到内置下载器；SDM 不可用（没装 / 拉不起来）时直接走内置。
        if let sdm, let primary = ordered.first {
            let available = await sdm.isAvailable()
            if available {
                for attempt in 0..<2 {
                    if Task.isCancelled { throw DevToolsError.cancelled }
                    do {
                        try await sdm.download(url: primary.url, label: primary.label,
                                               channel: primary.channel,
                                               destination: destination, progress: progress)
                        try verifyDownloadedFile(destination,
                                                 expectedSize: part.sizeBytes,
                                                 sha256: part.sha256,
                                                 md5: part.md5)
                        await selector.recordSuccess(url: primary.url.absoluteString)
                        return primary
                    } catch is CancellationError {
                        try? FileManager.default.removeItem(at: destination)
                        throw DevToolsError.cancelled
                    } catch let error as DevToolsError where error == .cancelled {
                        try? FileManager.default.removeItem(at: destination)
                        throw error
                    } catch {
                        lastError = error
                        try? FileManager.default.removeItem(at: destination)
                        if Task.isCancelled { throw DevToolsError.cancelled }
                        _ = attempt
                    }
                }
            }
        }
        for candidate in ordered {
            if Task.isCancelled { throw DevToolsError.cancelled }
            do {
                try await attemptDownload(candidate: candidate,
                                          option: candidateOption,
                                          destination: destination,
                                          progress: progress)
                await selector.recordSuccess(url: candidate.url.absoluteString)
                return candidate
            } catch is CancellationError {
                throw DevToolsError.cancelled
            } catch let error as DevToolsError where error == .cancelled {
                throw error
            } catch {
                if Task.isCancelled {
                    throw DevToolsError.cancelled
                }
                await selector.recordFailure(url: candidate.url.absoluteString)
                lastError = error
                continue
            }
        }
        throw lastError
    }

    // MARK: - 单线路尝试

    private func attemptDownload(candidate: DevRouteCandidate,
                                 option: DevInstallOption,
                                 destination: URL,
                                 progress: (@Sendable (DevDownloadProgress) -> Void)?) async throws {
        let manager = FileManager.default
        if Task.isCancelled { throw DevToolsError.cancelled }
        try manager.createDirectory(at: destination.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
        let partial = destination.appendingPathExtension("part")
        defer {
            try? manager.removeItem(at: partial)
            if Task.isCancelled { try? manager.removeItem(at: destination) }
        }
        try? manager.removeItem(at: destination)

        // 先 HEAD 判断大小与是否支持 Range。HEAD 失败时直接退回整文件下载。
        var total: Int64?
        var segmented = false
        if let head = try? await transport.head(url: candidate.url, timeout: 15),
           (200..<300).contains(head.statusCode) {
            total = head.contentLength
            if head.acceptsRanges, let length = total, length >= segmentedThreshold {
                segmented = true
            }
        }
        if Task.isCancelled { throw DevToolsError.cancelled }

        let started = Date()
        if segmented, let total {
            try await segmentedDownload(candidate: candidate, total: total,
                                        destination: destination, progress: progress)
        } else {
            try await singleStreamDownload(candidate: candidate, destination: destination,
                                           expectedTotal: total, progress: progress)
        }
        if Task.isCancelled {
            try? manager.removeItem(at: destination)
            throw DevToolsError.cancelled
        }

        // 校验大小与摘要（SDM 与内置下载共用同一套校验）。
        try verifyDownloadedFile(destination, expectedSize: total,
                                 sha256: option.sha256, md5: option.md5)
        _ = started
        try? manager.removeItem(at: partial)
        if Task.isCancelled {
            try? manager.removeItem(at: destination)
            throw DevToolsError.cancelled
        }
    }

    private func verifyDownloadedFile(_ destination: URL,
                                      expectedSize: Int64?,
                                      sha256: String?,
                                      md5: String?) throws {
        let manager = FileManager.default
        if let expectedSize, expectedSize > 0 {
            let size = (try? manager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            if size != expectedSize {
                try? manager.removeItem(at: destination)
                throw DevToolsError.downloadFailed(
                    L10n.f("文件大小不符：期望 {0} 字节，实际 {1} 字节", expectedSize, size)
                )
            }
        }
        if let expected = sha256?.lowercased(), !expected.isEmpty {
            let actual = try DevToolsFileHasher.sha256Hex(of: destination)
            if actual != expected {
                try? manager.removeItem(at: destination)
                throw DevToolsError.checksumMismatch(expected: expected, actual: actual)
            }
        } else if let expectedMD5 = md5?.lowercased(), !expectedMD5.isEmpty {
            let actual = try DevToolsFileHasher.md5Hex(of: destination)
            if actual != expectedMD5 {
                try? manager.removeItem(at: destination)
                throw DevToolsError.checksumMismatch(expected: "md5:" + expectedMD5, actual: "md5:" + actual)
            }
        }
    }

    private func singleStreamDownload(candidate: DevRouteCandidate,
                                      destination: URL,
                                      expectedTotal: Int64?,
                                      progress: (@Sendable (DevDownloadProgress) -> Void)?) async throws {
        let part = destination.appendingPathExtension("part")
        let result = try await transport.getToFile(url: candidate.url, destination: part, timeout: 3600)
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: part)
            throw DevToolsError.cancelled
        }
        guard (200..<300).contains(result.statusCode) else {
            try? FileManager.default.removeItem(at: part)
            throw DevToolsError.httpStatus(result.statusCode, candidate.url.absoluteString)
        }
        let manager = FileManager.default
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: part, to: destination)
        let size = (try? manager.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        let total = expectedTotal ?? result.contentLength ?? size
        progress?(DevDownloadProgress(routeLabel: candidate.label,
                                      channel: candidate.channel,
                                      bytesReceived: size,
                                      totalBytes: total > 0 ? total : nil))
    }

    private func segmentedDownload(candidate: DevRouteCandidate,
                                   total: Int64,
                                   destination: URL,
                                   progress: (@Sendable (DevDownloadProgress) -> Void)?) async throws {
        if Task.isCancelled { throw DevToolsError.cancelled }
        let manager = FileManager.default
        let partsDirectory = destination.deletingLastPathComponent()
            .appendingPathComponent(".parts-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: partsDirectory, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: partsDirectory) }

        let chunkSize = self.chunkSize
        let chunkCount = Int((total + chunkSize - 1) / chunkSize)
        let counter = ProgressCounter(total: total, routeLabel: candidate.label, channel: candidate.channel, progress: progress)

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextIndex = 0
            let maxInFlight = min(maxConcurrency, chunkCount)
            func addChunk(_ index: Int) {
                let lower = Int64(index) * chunkSize
                let upper = min(total - 1, lower + chunkSize - 1)
                group.addTask { [transport] in
                    var lastError: Error = DevToolsError.downloadFailed(L10n.t("分块下载失败"))
                    for attempt in 0..<3 {
                        if Task.isCancelled { throw DevToolsError.cancelled }
                        do {
                            let result = try await transport.get(url: candidate.url,
                                                                 byteRange: lower...upper,
                                                                 timeout: 120)
                            guard result.statusCode == 206 || (result.statusCode == 200 && lower == 0 && upper == total - 1) else {
                                throw DevToolsError.downloadFailed(L10n.f("分块请求返回 HTTP {0}", result.statusCode))
                            }
                            let expectedLength = Int(upper - lower + 1)
                            if result.data.count != expectedLength {
                                throw DevToolsError.downloadFailed(
                                    L10n.f("分块长度异常：期望 {0} 字节，实际 {1} 字节", expectedLength, result.data.count)
                                )
                            }
                            return (index, result.data)
                        } catch {
                            if Task.isCancelled || error is CancellationError { throw DevToolsError.cancelled }
                            lastError = error
                            if attempt == 2 { break }
                        }
                    }
                    throw lastError
                }
            }

            while nextIndex < chunkCount && nextIndex < maxInFlight {
                if Task.isCancelled { throw DevToolsError.cancelled }
                addChunk(nextIndex)
                nextIndex += 1
            }
            while let (index, data) = try await group.next() {
                if Task.isCancelled { throw DevToolsError.cancelled }
                let partURL = partsDirectory.appendingPathComponent(String(format: "part-%06d", index))
                try data.write(to: partURL, options: .atomic)
                counter.add(bytes: Int64(data.count))
                if nextIndex < chunkCount {
                    addChunk(nextIndex)
                    nextIndex += 1
                }
            }
        }
        if Task.isCancelled { throw DevToolsError.cancelled }

        // 合并分块（顺序拼接）。
        let assembled = destination.appendingPathExtension("part")
        try? manager.removeItem(at: assembled)
        manager.createFile(atPath: assembled.path, contents: nil)
        let writer = try FileHandle(forWritingTo: assembled)
        defer { try? writer.close() }
        for index in 0..<chunkCount {
            if Task.isCancelled {
                try? writer.close()
                try? manager.removeItem(at: assembled)
                throw DevToolsError.cancelled
            }
            let partURL = partsDirectory.appendingPathComponent(String(format: "part-%06d", index))
            let reader = try FileHandle(forReadingFrom: partURL)
            while true {
                let data = try reader.read(upToCount: 1 << 20) ?? Data()
                if data.isEmpty { break }
                try writer.write(contentsOf: data)
            }
            try? reader.close()
        }
        try writer.close()
        if Task.isCancelled {
            try? manager.removeItem(at: assembled)
            throw DevToolsError.cancelled
        }
        try? manager.removeItem(at: destination)
        try manager.moveItem(at: assembled, to: destination)
        counter.finish()
    }
}

// MARK: - 进度计数

private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var done: Int64 = 0
    private let total: Int64
    private let routeLabel: String
    private let channel: DevDownloadChannel
    private let progress: (@Sendable (DevDownloadProgress) -> Void)?

    init(total: Int64,
         routeLabel: String,
         channel: DevDownloadChannel,
         progress: (@Sendable (DevDownloadProgress) -> Void)?) {
        self.total = total
        self.routeLabel = routeLabel
        self.channel = channel
        self.progress = progress
    }

    func add(bytes: Int64) {
        lock.lock()
        done += bytes
        let snapshot = done
        lock.unlock()
        progress?(DevDownloadProgress(routeLabel: routeLabel,
                                      channel: channel,
                                      bytesReceived: snapshot,
                                      totalBytes: total))
    }

    func finish() {
        progress?(DevDownloadProgress(routeLabel: routeLabel,
                                      channel: channel,
                                      bytesReceived: total,
                                      totalBytes: total))
    }
}

// MARK: - 文件摘要

public enum DevToolsFileHasher {

    public static func md5Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while true {
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: 1 << 20) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
