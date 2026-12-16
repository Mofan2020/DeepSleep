//
//  MiniUptimeExpiry.swift
//  Deep Sleep
//
//  Mini Uptime 的域名有效期与 HTTPS 证书有效期查询。
//
//  ## 为什么单独一个文件
//
//  这两项是慢查询（RDAP + TLS 握手），一天最多查一次，和周期探测分开跑；
//  探测失败不影响它们，它们查不到也不影响监控状态。纯解析函数抽出来单测，
//  真实网络只在应用里与手工验证脚本里跑。
//
//  ## 语义
//
//  - **域名有效期**：向 RDAP 查域名的 `expiration` 事件；只对域名目标查，
//    IP 字面量与单标签主机名（localhost）跳过。
//  - **证书有效期**：只对 HTTPS 目标查；走一次 TLS 握手拿到服务器叶子证书，
//    用 `SecCertificateCopyNotValidAfterDate` 取到期时间。自签证书同样能读到 ——
//    这里报的是「证书什么时候到期」，不是「证书受不受信任」。
//  - 失败也记 `checkedAt`：一天重试一次，不在每一轮循环里反复打网络。
//

import Foundation
import Security

public typealias MiniUptimeExpiryProvider =
    @Sendable (MiniUptimeMonitorConfig) async -> MiniUptimeExpiryInfo

public enum MiniUptimeExpiryProbeError: Error, Equatable, Sendable {
    case message(String)
}

public enum MiniUptimeExpiryProbe {

    // MARK: 目标判定（纯函数）

    /// 域名目标（用于 RDAP 查询）。IP 字面量与没有点的主机名返回 nil。
    public static func domainName(for config: MiniUptimeMonitorConfig) -> String? {
        guard let target = MiniUptimeTargetParser.parse(config) else { return nil }
        return domainName(fromHost: target.host)
    }

    public static func domainName(fromHost host: String) -> String? {
        let lower = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !lower.isEmpty, !lower.contains(":") else { return nil }
        let labels = lower.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        // IPv4 字面量不是域名。
        if labels.count == 4,
           labels.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) {
            return nil
        }
        guard let tld = labels.last, tld.count >= 2 else { return nil }
        return lower
    }

    /// HTTPS 目标的 TLS 握手地址（用于证书到期时间）。
    public static func tlsTarget(for config: MiniUptimeMonitorConfig) -> (host: String, port: Int)? {
        guard config.kind == .http,
              let target = MiniUptimeTargetParser.parse(config),
              target.scheme == "https" else { return nil }
        return (target.host, target.port ?? 443)
    }

    /// 这条监控有没有需要查询的有效期信息。
    public static func needsLookup(_ config: MiniUptimeMonitorConfig) -> Bool {
        domainName(for: config) != nil || tlsTarget(for: config) != nil
    }

    /// 距上次查询是否已经该重查了。两项分别按 `checkedAt` 判断。
    public static func needsRefresh(_ config: MiniUptimeMonitorConfig,
                                    info: MiniUptimeExpiryInfo,
                                    now: Date) -> Bool {
        if domainName(for: config) != nil,
           MiniUptimeExpiryRules.needsRefresh(checkedAt: info.domainCheckedAt, now: now) {
            return true
        }
        if tlsTarget(for: config) != nil,
           MiniUptimeExpiryRules.needsRefresh(checkedAt: info.certificateCheckedAt, now: now) {
            return true
        }
        return false
    }

    // MARK: 总入口

    public static func probe(_ config: MiniUptimeMonitorConfig,
                             now: Date = Date(),
                             timeout: TimeInterval = 10) async -> MiniUptimeExpiryInfo {
        var info = MiniUptimeExpiryInfo()

        if let domain = domainName(for: config) {
            info.domainCheckedAt = now
            do {
                info.domainExpiresAt = try await fetchDomainExpiry(domain, timeout: timeout)
            } catch {
                info.domainError = shortExpiryReason(error)
            }
        }

        if let tls = tlsTarget(for: config) {
            info.certificateCheckedAt = now
            do {
                info.certificateExpiresAt = try await fetchCertificateExpiry(
                    host: tls.host, port: tls.port, timeout: timeout)
            } catch {
                info.certificateError = shortExpiryReason(error)
            }
        }
        return info
    }

    // MARK: 纯解析

    /// RDAP JSON 里的 `expiration` 事件日期。
    public static func expirationDate(fromRDAP data: Data) -> Date? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = object["events"] as? [[String: Any]] else { return nil }
        for event in events {
            let action = (event["eventAction"] as? String)?.lowercased() ?? ""
            guard action == "expiration" || action == "expiry" else { continue }
            guard let text = event["eventDate"] as? String,
                  let date = parseISO8601(text) else { continue }
            return date
        }
        return nil
    }

    public static func parseISO8601(_ text: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }

    // MARK: 域名（RDAP）

    public static func fetchDomainExpiry(_ domain: String,
                                         timeout: TimeInterval = 10) async throws -> Date {
        guard let encoded = domain.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://rdap.org/domain/\(encoded)") else {
            throw MiniUptimeExpiryProbeError.message(L10n.t("域名不合法"))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = timeout
        request.setValue("MiniUptime/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/rdap+json, application/json",
                         forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw MiniUptimeExpiryProbeError.message(
                L10n.f("RDAP 返回 HTTP {0}", code))
        }
        guard let date = expirationDate(fromRDAP: data) else {
            throw MiniUptimeExpiryProbeError.message(L10n.t("RDAP 响应里没有到期时间"))
        }
        return date
    }

    // MARK: 证书（TLS）

    /// 叶子证书的到期时间。只做 TLS 握手并读取证书，不校验证书链。
    public static func fetchCertificateExpiry(host: String,
                                              port: Int,
                                              timeout: TimeInterval = 10) async throws -> Date {
        guard (1...65535).contains(port) else {
            throw MiniUptimeExpiryProbeError.message(L10n.t("端口不合法"))
        }
        let hostPart = host.contains(":") ? "[\(host)]" : host
        let portPart = port == 443 ? "" : ":\(port)"
        guard let url = URL(string: "https://\(hostPart)\(portPart)/") else {
            throw MiniUptimeExpiryProbeError.message(L10n.t("证书目标不合法"))
        }

        let delegate = MiniUptimeCertificateCaptureDelegate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration,
                                 delegate: delegate,
                                 delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = timeout
        // 握手发生在请求发出去之前，响应失败（405/404 或证书不受信）都不影响
        // 已经从 challenge 里拿到证书。
        _ = try? await session.data(for: request)

        guard let certificate = delegate.capturedCertificate() else {
            throw MiniUptimeExpiryProbeError.message(L10n.t("没有拿到服务器证书"))
        }
        guard let expiry = SecCertificateCopyNotValidAfterDate(certificate) else {
            throw MiniUptimeExpiryProbeError.message(L10n.t("证书里没有到期时间"))
        }
        return expiry as Date
    }

    static func shortExpiryReason(_ error: Error) -> String {
        let raw: String
        if case MiniUptimeExpiryProbeError.message(let text) = error {
            raw = text
        } else {
            raw = (error as NSError).localizedDescription
        }
        let collapsed = raw.split(whereSeparator: \.isNewline)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return collapsed.count > 160 ? String(collapsed.prefix(160)) + "…" : collapsed
    }
}

/// 在 TLS 握手的 server trust challenge 里抓一张服务器证书。
private final class MiniUptimeCertificateCaptureDelegate: NSObject, URLSessionDelegate,
                                                           @unchecked Sendable {
    private let lock = NSLock()
    private var certificate: SecCertificate?

    func capturedCertificate() -> SecCertificate? {
        lock.lock()
        defer { lock.unlock() }
        return certificate
    }

    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition,
                                                  URLCredential?) -> Void) {
        if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate]
            lock.lock()
            if certificate == nil { certificate = chain?.first }
            lock.unlock()
            completionHandler(.cancelAuthenticationChallenge, nil)
        } else {
            completionHandler(.performDefaultHandling, nil)
        }
    }
}
