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
    private let knownSelfBlobsKey = "com.skyc8266.deepsleep.trustMe.knownSelfBlobs"
    /// 授权过程中系统新写进 ACL 的「当前应用」数据；下次扫描仍按自己人处理。
    private var knownSelfBlobs: Set<Data> = []
    /// 本次扫描到的代码签名身份私钥引用，授权时按 id 取用。
    private var identityKeys: [String: SecKey] = [:]

    public init(trustManager: CertificateTrustManaging = CertificateTrustManager()) {
        self.trustManager = trustManager
        self.currentAppData = Self.currentApplicationData()
        let stored = UserDefaults.standard.array(forKey: knownSelfBlobsKey) as? [Data] ?? []
        self.knownSelfBlobs = Set(stored)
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
                let summary = TrustMePolicy.summarize(aclApplicationLists: lists,
                                                      currentAppData: currentAppData,
                                                      knownSelfBlobs: knownSelfBlobs)
                items.append(TrustMeKeychainItem(id: id, service: service, account: account,
                                                 acl: summary, note: nil))
            } else {
                items.append(TrustMeKeychainItem(
                    id: id, service: service, account: account,
                    acl: TrustMeACLSummary(authorized: false, matchedACLCount: 0, openACLCount: 0, aclCount: 0),
                    note: L10n.t("这个条目的 ACL 不是旧式钥匙串 ACL，无法预先判断")))
            }
        }

        // 代码签名身份（CN=Skyc8266）的私钥：它们不是 generic password，
        // 但签名管理 / 邮件签名 / 文档签名都会读到它，必须一起列出来授权。
        items.append(contentsOf: scanSigningIdentities())
        keychainItems = items.sorted {
            if $0.authorized != $1.authorized { return !$0.authorized }
            return $0.id < $1.id
        }
        lastError = nil
    }

    /// 扫描 CN=Skyc8266 的代码签名身份私钥，并把私钥引用存进 identityKeys 供授权时使用。
    private func scanSigningIdentities() -> [TrustMeKeychainItem] {
        guard let currentAppData else { return [] }
        identityKeys = [:]
        var out: [TrustMeKeychainItem] = []
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let identities = result as? [SecIdentity] else { return [] }
        for identity in identities {
            var cert: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else { continue }
            var commonNameRef: CFString?
            SecCertificateCopyCommonName(cert, &commonNameRef)
            let commonName = (commonNameRef as String?) ?? ""
            guard commonName.lowercased() == "skyc8266" else { continue }
            var key: SecKey?
            guard SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess, let key else { continue }
            let der = SecCertificateCopyData(cert) as Data
            // 同名的证书可能有多张（重复导入的 p12），用证书 DER + 公钥标签一起算摘要，
            // 保证每条私钥的 id 唯一（否则后面那条会把前面那条的私钥引用覆盖掉）。
            let keyAttributes = SecKeyCopyAttributes(key) as? [String: Any] ?? [:]
            let keyLabel = keyAttributes[kSecAttrLabel as String] as? String ?? ""
            let appLabel = keyAttributes[kSecAttrApplicationLabel as String] as? Data ?? Data()
            var digestInput = der
            digestInput.append(Data(keyLabel.utf8))
            digestInput.append(appLabel)
            let digest = SHA256.hash(data: digestInput).prefix(6).map { String(format: "%02x", $0) }.joined()
            let id = "\(TrustMePolicy.signingIdentityService)|\(digest)"
            guard identityKeys[id] == nil else { continue }
            identityKeys[id] = key
            let lists = Self.aclApplicationLists(itemRef: key)
            let summary: TrustMeACLSummary
            if let lists {
                summary = TrustMePolicy.summarize(aclApplicationLists: lists,
                                                  currentAppData: currentAppData,
                                                  knownSelfBlobs: knownSelfBlobs)
                out.append(TrustMeKeychainItem(id: id, service: TrustMePolicy.signingIdentityService,
                                               account: "CN=Skyc8266 · \(digest)",
                                               acl: summary, note: nil))
            } else {
                out.append(TrustMeKeychainItem(id: id, service: TrustMePolicy.signingIdentityService,
                                               account: "CN=Skyc8266 · \(digest)",
                                               acl: TrustMeACLSummary(authorized: false, matchedACLCount: 0,
                                                                      openACLCount: 0, aclCount: 0),
                                               note: L10n.t("无法读取这个身份私钥的访问控制信息")))
            }
        }
        return out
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
            let beforeLists = aclLists(for: entry)
            let status: OSStatus
            if entry.service == TrustMePolicy.signingIdentityService {
                if let key = identityKeys[entry.id] {
                    status = await Self.requestIdentityKeyAccess(key: key)
                } else {
                    status = errSecItemNotFound
                }
            } else {
                status = await Self.requestReadData(service: entry.service, account: entry.account)
            }
            if status == errSecSuccess {
                if let newlyAdded = newlyAuthorizedBlobs(before: beforeLists, after: aclLists(for: entry)) {
                    recordKnownSelfBlobs(newlyAdded)
                }
            }
            switch status {
            case errSecSuccess:
                succeeded += 1
                messages.append(L10n.f("已读取：{0}", displayName(entry)))
            case errSecUserCanceled, errSecAuthFailed:
                cancelled = true
                messages.append(L10n.f("用户取消：{0}", displayName(entry)))
                lastError = L10n.t("你在系统授权框里选择了取消，已停止后续授权。")
            default:
                messages.append(L10n.f("{0}：{1}", displayName(entry),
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

    /// 读取某条目的 ACL 应用数据列表（只读元数据）。
    private func aclLists(for entry: TrustMeKeychainItem) -> [[Data]?]? {
        if entry.service == TrustMePolicy.signingIdentityService {
            guard let key = identityKeys[entry.id] else { return nil }
            return Self.aclApplicationLists(itemRef: key)
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: entry.service,
            kSecAttrAccount as String: entry.account,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let result else { return nil }
        return Self.aclApplicationLists(itemRef: result)
    }

    private func displayName(_ entry: TrustMeKeychainItem) -> String {
        if entry.service == TrustMePolicy.signingIdentityService {
            return L10n.f("代码签名身份私钥（{0}）", entry.account)
        }
        return entry.service
    }

    /// 授权前后 ACL 里新冒出来的自身应用数据（系统在「始终允许」时写入）。
    private func newlyAuthorizedBlobs(before: [[Data]?]?, after: [[Data]?]?) -> Set<Data>? {
        guard let after else { return nil }
        let beforeAll = Set((before ?? []).compactMap { $0 }.flatMap { $0 })
        let afterAll = Set(after.compactMap { $0 }.flatMap { $0 })
        let added = afterAll.subtracting(beforeAll)
        return added.isEmpty ? nil : added
    }

    private func recordKnownSelfBlobs(_ blobs: Set<Data>) {
        let merged = knownSelfBlobs.union(blobs)
        guard merged != knownSelfBlobs else { return }
        knownSelfBlobs = merged
        UserDefaults.standard.set(Array(merged), forKey: knownSelfBlobsKey)
    }

    /// 触发系统为代码签名身份私钥弹出一次访问授权框。
    /// 用私钥做一次最小签名（不导出密钥材料），返回 OSStatus 便于统一判断取消/拒绝。
    private static func requestIdentityKeyAccess(key: SecKey) async -> OSStatus {
        await withCheckedContinuation { (continuation: CheckedContinuation<OSStatus, Never>) in
            performIdentityKeyProbe(key: key) { status in
                continuation.resume(returning: status)
            }
        }
    }

    /// 在全局队列上执行一次最小签名，触发系统访问授权框。
    private static func performIdentityKeyProbe(key: SecKey, completion: @escaping (OSStatus) -> Void) {
        let work = DispatchWorkItem(block: {
            completion(identityKeyProbeStatus(for: key))
        })
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

    private static func identityKeyProbeStatus(for key: SecKey) -> OSStatus {
        let attributes = SecKeyCopyAttributes(key) as? [String: Any] ?? [:]
        let keyType = attributes[kSecAttrKeyType as String] as? String ?? ""
        let probe = Data("Deep Sleep TrustMe authorization probe".utf8)
        var error: Unmanaged<CFError>?
        var succeeded = false
        let isRSA = keyType == (kSecAttrKeyTypeRSA as String)
        let isEC = keyType == (kSecAttrKeyTypeEC as String)
            || keyType == (kSecAttrKeyTypeECSECPrimeRandom as String)
        if isRSA {
            succeeded = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                              probe as CFData, &error) != nil
        } else if isEC {
            succeeded = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256,
                                              probe as CFData, &error) != nil
        } else {
            succeeded = SecKeyCopyExternalRepresentation(key, &error) != nil
        }
        if succeeded { return errSecSuccess }
        if let cfError = error?.takeRetainedValue() {
            let nsError: NSError = cfError as NSError
            return OSStatus(nsError.code)
        }
        return errSecInternalError
    }

    private static func requestReadData(service: String, account: String) async -> OSStatus {
        await withCheckedContinuation { (continuation: CheckedContinuation<OSStatus, Never>) in
            performReadData(service: service, account: account) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private static func performReadData(service: String, account: String,
                                        completion: @escaping (OSStatus) -> Void) {
        let work = DispatchWorkItem(block: {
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
            completion(status)
        })
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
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
