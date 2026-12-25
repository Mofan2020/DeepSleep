//
//  TrustMeService.swift
//  Deep Sleep
//
//  TrustMe：解决 DeepSleep 自己造成的两类信任麻烦。
//    1. 把 DeepSleep 使用的代码签名证书（CN=Skyc8266）与本地自签 CA 加入系统信任；
//    2. 扫描 DeepSleep 命名空间下的钥匙串条目（只读 ACL 元数据，不读取密文、不弹授权框），
//       列出哪些条目当前应用还没有访问权限；用户点「一键授权」时才逐条读取，
//       让系统只对缺权限的条目弹出一次授权窗口，用户选「始终允许」即完成授权。
//
//  约束：
//    - 扫描路径绝不调用 kSecReturnData，不触发钥匙串弹窗；
//    - 一键授权串行执行，遇到用户取消立即停止，不会连续弹出一串窗口；
//    - 授权结果用重扫后的 ACL 状态核对，不以单次读取返回的 errSecSuccess 作为最终依据。
//

import Foundation
import Security
import CryptoKit

public struct TrustMeCertificate: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let commonName: String
    public let kind: String
    public let certificatePEM: String
    public var userTrusted: Bool
    public var adminTrusted: Bool

    public var isTrustedAnywhere: Bool { userTrusted || adminTrusted }
}

public struct TrustMeKeychainItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let service: String
    public let account: String
    public let acl: TrustMeACLSummary
    public let note: String?

    public var authorized: Bool { acl.authorized }
}

public struct TrustMeAuthorizationReport: Sendable {
    public let attempted: Int
    public let succeeded: Int
    public let cancelled: Bool
    public let messages: [String]
}

@MainActor
public final class TrustMeService: ObservableObject {

    public static let shared = TrustMeService()

    @Published public private(set) var certificates: [TrustMeCertificate] = []
    @Published public private(set) var keychainItems: [TrustMeKeychainItem] = []
    @Published public private(set) var scanning = false
    @Published public private(set) var authorizing = false
    @Published public var statusMessage: String?
    @Published public var lastError: String?
    @Published public private(set) var lastReport: TrustMeAuthorizationReport?

    private let trustManager: CertificateTrustManaging
    private let currentAppData: Data?

    public init(trustManager: CertificateTrustManaging = CertificateTrustManager()) {
        self.trustManager = trustManager
        self.currentAppData = Self.currentApplicationData()
    }

    /// 不依赖任何 UI / 权限的系统调用，测试里可单独验证扫描结果为空也不崩。
    public func refreshAll() {
        refreshCertificates()
        refreshKeychain()
    }

    // MARK: - 证书信任

    public func refreshCertificates() {
        var candidates: [(title: String, kind: String, commonName: String, pem: String)] = []
        var seenPEM = Set<String>()

        func addCandidate(title: String, kind: String, commonName: String, pem: String) {
            let normalized = pem.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty, !seenPEM.contains(normalized) else { return }
            seenPEM.insert(normalized)
            candidates.append((title, kind, commonName, normalized))
        }

        // 0) 当前应用自己的代码签名链：正式构建里带 CN=Skyc8266 与签发它的 Deep Sleep Local CA，
        //    即使本地 CA 不在钥匙串里也能拿到（钥匙串里的身份列表可能只有叶子证书）。
        var staticCode: SecStaticCode?
        if SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
           let staticCode {
            var info: CFDictionary?
            if SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
               let dict = info as? [String: Any],
               let chain = dict[kSecCodeInfoCertificates as String] as? [SecCertificate] {
                for cert in chain {
                    var commonNameRef: CFString?
                    SecCertificateCopyCommonName(cert, &commonNameRef)
                    let commonName = (commonNameRef as String?) ?? ""
                    guard TrustMePolicy.isDeepSleepTargetCertificate(commonName: commonName) else { continue }
                    if let pem = Self.pem(from: cert) {
                        let kind = commonName.lowercased() == "skyc8266"
                            ? L10n.t("代码签名证书") : L10n.t("本地自签 CA")
                        addCandidate(title: commonName, kind: kind, commonName: commonName, pem: pem)
                    }
                }
            }
        }

        // 1) 钥匙串里的身份（代码签名证书：CN=Skyc8266）
        let idQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var idResult: CFTypeRef?
        if SecItemCopyMatching(idQuery as CFDictionary, &idResult) == errSecSuccess,
           let identities = idResult as? [SecIdentity] {
            for identity in identities {
                var cert: SecCertificate?
                guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { continue }
                var commonNameRef: CFString?
                SecCertificateCopyCommonName(cert, &commonNameRef)
                let commonName = (commonNameRef as String?) ?? ""
                guard TrustMePolicy.isDeepSleepTargetCertificate(commonName: commonName) else { continue }
                if let pem = Self.pem(from: cert) {
                    let kind = commonName.lowercased() == "skyc8266"
                        ? L10n.t("代码签名证书") : L10n.t("本地自签 CA")
                    addCandidate(title: commonName, kind: kind, commonName: commonName, pem: pem)
                }
            }
        }

        // 2) 钥匙串里的证书（本地自签 CA 往往没有配套私钥，只以证书形式存在）
        let certQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var certResult: CFTypeRef?
        if SecItemCopyMatching(certQuery as CFDictionary, &certResult) == errSecSuccess,
           let certs = certResult as? [SecCertificate] {
            for cert in certs {
                var commonNameRef: CFString?
                SecCertificateCopyCommonName(cert, &commonNameRef)
                let commonName = (commonNameRef as String?) ?? ""
                guard TrustMePolicy.isDeepSleepTargetCertificate(commonName: commonName) else { continue }
                if let pem = Self.pem(from: cert) {
                    addCandidate(title: commonName, kind: L10n.t("本地自签 CA"),
                                 commonName: commonName, pem: pem)
                }
            }
        }

        // 3) 证书中心里由 DeepSleep 创建的 CA
        let authorities = CertificateService.shared.authorities
        for authority in authorities {
            addCandidate(title: authority.name, kind: L10n.t("证书中心 CA"),
                         commonName: authority.subject.commonName,
                         pem: authority.certificatePEM)
        }

        certificates = candidates.map { candidate in
            let status = trustManager.status(for: candidate.pem)
            // 非 root 进程读不到系统级信任写入状态；证书中心自己记的写入事实取并集。
            let normalized = candidate.pem.trimmingCharacters(in: .whitespacesAndNewlines)
            let recorded = authorities.first {
                $0.certificatePEM.trimmingCharacters(in: .whitespacesAndNewlines) == normalized
            }
            let digest = SHA256.hash(data: Data(candidate.pem.utf8))
                .prefix(8).map { String(format: "%02x", $0) }.joined()
            return TrustMeCertificate(
                id: digest,
                title: candidate.title,
                commonName: candidate.commonName,
                kind: candidate.kind,
                certificatePEM: candidate.pem,
                userTrusted: status.userTrusted || (recorded?.trustUserDomain ?? false),
                adminTrusted: status.adminTrusted || (recorded?.trustAdminDomain ?? false))
        }
    }

    private static func pem(from certificate: SecCertificate) -> String? {
        let der = SecCertificateCopyData(certificate) as Data
        let base64 = der.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
        return "-----BEGIN CERTIFICATE-----\n\(base64)\n-----END CERTIFICATE-----\n"
    }

    /// 把某张证书加入指定信任域。admin 域由系统弹出管理员授权框（不经过特权助手）。
    public func addTrust(certificateID: String, domain: CertificateTrustDomain) async {
        guard let cert = certificates.first(where: { $0.id == certificateID }) else {
            lastError = L10n.t("找不到选中的证书，请刷新列表")
            return
        }
        lastError = nil
        statusMessage = L10n.f("正在把 {0} 加入{1}信任…", cert.commonName, domain.title)
        do {
            try await trustManager.add(certificatePEM: cert.certificatePEM, domain: domain)
            refreshCertificates()
            statusMessage = L10n.f("{0} 已加入{1}信任", cert.commonName, domain.title)
        } catch {
            lastError = error.localizedDescription
            statusMessage = L10n.f("加入{0}信任失败：{1}", domain.title, error.localizedDescription)
            refreshCertificates()
        }
    }

    public func addAllTrust(domain: CertificateTrustDomain) async {
        let pending = certificates.filter {
            domain == .admin ? !$0.adminTrusted : !$0.userTrusted
        }
        guard !pending.isEmpty else {
            statusMessage = L10n.t("所有证书都已在信任列表里")
            return
        }
        for cert in pending {
            await addTrust(certificateID: cert.id, domain: domain)
            if lastError != nil { break }
        }
    }

    public func removeTrust(certificateID: String, domain: CertificateTrustDomain) async {
        guard let cert = certificates.first(where: { $0.id == certificateID }) else { return }
        do {
            try await trustManager.remove(certificatePEM: cert.certificatePEM, domain: domain)
            refreshCertificates()
            statusMessage = L10n.f("已从{0}信任移除 {1}", domain.title, cert.commonName)
        } catch {
            lastError = error.localizedDescription
        }
    }

    // MARK: - 钥匙串扫描（只读 ACL 元数据）

    /// 扫描所有 DeepSleep 命名空间下的通用密码条目。只读条目引用与 ACL，
    /// 不请求密文，不会触发系统授权弹窗。
    public func refreshKeychain() {
        scanning = true
        defer { scanning = false }

        guard let currentAppData else {
            keychainItems = []
            lastError = L10n.t("无法确定当前应用的钥匙串身份，跳过权限扫描")
            return
        }

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else {
            if status == errSecItemNotFound {
                keychainItems = []
                lastError = nil
            } else {
                keychainItems = []
                lastError = Self.describe(status, prefix: L10n.t("列出钥匙串条目失败"))
            }
            return
        }

        var items: [TrustMeKeychainItem] = []
        for row in rows {
            guard let service = row[kSecAttrService as String] as? String,
                  TrustMePolicy.isDeepSleepService(service) else { continue }
            let account = (row[kSecAttrAccount as String] as? String) ?? ""
            let refQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnRef as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var refResult: CFTypeRef?
            let refStatus = SecItemCopyMatching(refQuery as CFDictionary, &refResult)
            let id = "\(service)|\(account)"
            guard refStatus == errSecSuccess, let refResult else {
                items.append(TrustMeKeychainItem(
                    id: id, service: service, account: account,
                    acl: TrustMeACLSummary(authorized: false, matchedACLCount: 0, openACLCount: 0, aclCount: 0),
                    note: Self.describe(refStatus, prefix: L10n.t("读取条目 ACL 失败"))))
                continue
            }
            let lists = Self.aclApplicationLists(itemRef: refResult)
            if let lists {
                let summary = TrustMePolicy.summarize(aclApplicationLists: lists, currentAppData: currentAppData)
                items.append(TrustMeKeychainItem(id: id, service: service, account: account,
                                                 acl: summary, note: nil))
            } else {
                items.append(TrustMeKeychainItem(
                    id: id, service: service, account: account,
                    acl: TrustMeACLSummary(authorized: false, matchedACLCount: 0, openACLCount: 0, aclCount: 0),
                    note: L10n.t("这个条目的 ACL 不是旧式钥匙串 ACL，无法预先判断")))
            }
        }
        keychainItems = items.sorted {
            if $0.authorized != $1.authorized { return !$0.authorized }
            return $0.id < $1.id
        }
        lastError = nil
    }

    /// 把某一个钥匙串条目转换为「每条 ACL 的受信任应用数据列表」。
    /// 这个调用链只读 ACL 元数据，不涉及密文。
    private static func aclApplicationLists(itemRef: CFTypeRef) -> [[Data]?]? {
        let item = itemRef as! SecKeychainItem
        var access: SecAccess?
        guard SecKeychainItemCopyAccess(item, &access) == errSecSuccess, let access else { return nil }
        var aclsRef: CFArray?
        guard SecAccessCopyACLList(access, &aclsRef) == errSecSuccess,
              let acls = aclsRef as? [SecACL] else { return nil }
        var out: [[Data]?] = []
        for acl in acls {
            var apps: CFArray?
            var description: CFString?
            var selector = SecKeychainPromptSelector(rawValue: 0)
            guard SecACLCopyContents(acl, &apps, &description, &selector) == errSecSuccess else { continue }
            guard let apps else {
                out.append(nil)
                continue
            }
            let list = (apps as? [SecTrustedApplication]) ?? []
            var datas: [Data] = []
            for app in list {
                var dataRef: CFData?
                if SecTrustedApplicationCopyData(app, &dataRef) == errSecSuccess, let dataRef {
                    datas.append(dataRef as Data)
                }
            }
            out.append(datas)
        }
        return out
    }

    // MARK: - 一键授权

    /// 逐条请求当前应用对未授权条目的访问权。系统会在缺失权限的条目上弹出一次
    /// 「xxx 想要使用钥匙串中的机密信息」；用户选「始终允许」后该条目永久授权。
    /// 用户取消（-128）立刻停止，不再弹后面的条目。
    public func authorizeMissing() async -> TrustMeAuthorizationReport {
        guard !authorizing else {
            return lastReport ?? TrustMeAuthorizationReport(attempted: 0, succeeded: 0,
                                                            cancelled: false, messages: [])
        }
        guard let currentAppData else {
            let report = TrustMeAuthorizationReport(attempted: 0, succeeded: 0, cancelled: false,
                                                    messages: [L10n.t("无法确定当前应用的钥匙串身份")])
            lastReport = report
            return report
        }
        let pending = keychainItems.filter { !$0.authorized }
        guard !pending.isEmpty else {
            let report = TrustMeAuthorizationReport(attempted: 0, succeeded: 0, cancelled: false,
                                                    messages: [L10n.t("所有条目都已授权，无需操作")])
            lastReport = report
            statusMessage = report.messages[0]
            return report
        }

        authorizing = true
        defer { authorizing = false }
        lastError = nil
        var messages: [String] = []
        var succeeded = 0
        var attempted = 0
        var cancelled = false

        for (offset, entry) in pending.enumerated() {
            statusMessage = L10n.f("正在请求授权（{0}/{1}）：{2}", offset + 1, pending.count, entry.service)
            attempted += 1
            let status = await Self.requestReadData(service: entry.service, account: entry.account)
            switch status {
            case errSecSuccess:
                succeeded += 1
                messages.append(L10n.f("已读取：{0}", entry.service))
            case errSecUserCanceled, errSecAuthFailed:
                cancelled = true
                messages.append(L10n.f("用户取消：{0}", entry.service))
                lastError = L10n.t("你在系统授权框里选择了取消，已停止后续授权。")
            default:
                messages.append(L10n.f("{0}：{1}", entry.service,
                                       Self.describe(status, prefix: L10n.t("请求失败"))))
            }
            if cancelled { break }
        }

        // 以重扫后的 ACL 状态核对授权结果，而不是单次读取的返回码。
        refreshKeychain()
        let pendingIDs = Set(pending.map(\.id))
        let stillMissing = keychainItems.filter { !$0.authorized && pendingIDs.contains($0.id) }
        let report = TrustMeAuthorizationReport(attempted: attempted,
                                                succeeded: succeeded,
                                                cancelled: cancelled,
                                                messages: messages)
        lastReport = report
        if cancelled {
            statusMessage = L10n.t("授权已停止")
        } else if stillMissing.isEmpty {
            statusMessage = L10n.t("全部条目已获得访问权限")
        } else {
            statusMessage = L10n.f("还有 {0} 个条目需要确认", stillMissing.count)
        }
        return report
    }

    private static func requestReadData(service: String, account: String) async -> OSStatus {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne
                ]
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &result)
                if let data = result as? Data { _ = data.count }
                continuation.resume(returning: status)
            }
        }
    }

    // MARK: - 辅助

    private static func currentApplicationData() -> Data? {
        var app: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app else { return nil }
        var data: CFData?
        guard SecTrustedApplicationCopyData(app, &data) == errSecSuccess, let data else { return nil }
        return data as Data
    }

    private static func describe(_ status: OSStatus, prefix: String) -> String {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        return "\(prefix)：\(message)"
    }
}
