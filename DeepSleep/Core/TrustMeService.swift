//
//  TrustMeService.swift
//  Deep Sleep
//
//  TrustMe：解决 DeepSleep 自己造成的两类信任麻烦。
//    1. 把 DeepSleep 使用的代码签名证书（CN=Skyc8266）与本地自签 CA 加入系统信任；
//    2. 钥匙串条目：所有凭据集中在 KeychainVault 的一个条目里。扫描时用
//       「不弹窗的读取探测」判断当前应用是否真的能读；点「一键授权」后逐个实际读取
//       （系统会弹授权框，选「始终允许」），并把旧的独立条目自动并入集中条目。
//    3. 系统权限检查：系统音频录制、屏幕录制、完全磁盘访问、照片/麦克风/相机、
//       辅助功能、输入监控，以及桌面 / 文稿 / 下载文件夹。
//

import Foundation
import Security
import CryptoKit
import AppKit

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
    /// 当前应用能否真正读出这条目的内容（不是 ACL 推断）。
    public let authorized: Bool
    public let note: String?

    public init(id: String, service: String, account: String, authorized: Bool, note: String? = nil) {
        self.id = id
        self.service = service
        self.account = account
        self.authorized = authorized
        self.note = note
    }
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
    @Published public private(set) var permissions: [SystemPermissionItem] = []
    @Published public private(set) var permissionsCheckedAt: Date?
    @Published public private(set) var permissionsBusy = false

    private let trustManager: CertificateTrustManaging
    private let currentAppData: Data?
    private let knownSelfBlobsKey = "com.skyc8266.deepsleep.trustMe.knownSelfBlobs"
    /// 授权过程中系统新写进 ACL 的「当前应用」数据；下次扫描仍按自己人处理。
    private var knownSelfBlobs: Set<Data> = []
    /// 本次扫描到的代码签名身份私钥引用，授权时按 id 取用。
    private var identityKeys: [String: SecKey] = [:]
    private let verifiedIdentityIDsKey = "com.skyc8266.deepsleep.trustMe.verifiedIdentityIDs"
    private var verifiedIdentityIDs: Set<String> = []
    /// 实际读取成功过的普通条目（含集成的 vault）。ACL 读不出来或系统没写回 ACL 时，
    /// 以「真的读成功过」为准，避免反复显示待授权。
    private let verifiedItemsKey = "com.skyc8266.deepsleep.trustMe.verifiedItems"
    private var verifiedItems: Set<String> = []
    private var folderPermissionStates: [PermissionID: PermissionState] = [:]

    public init(trustManager: CertificateTrustManaging = CertificateTrustManager()) {
        self.trustManager = trustManager
        self.currentAppData = Self.currentApplicationData()
        let stored = UserDefaults.standard.array(forKey: knownSelfBlobsKey) as? [Data] ?? []
        self.knownSelfBlobs = Set(stored)
        let verified = UserDefaults.standard.stringArray(forKey: verifiedIdentityIDsKey) ?? []
        self.verifiedIdentityIDs = Set(verified)
        let verifiedItemsStored = UserDefaults.standard.stringArray(forKey: verifiedItemsKey) ?? []
        self.verifiedItems = Set(verifiedItemsStored)
    }

    public func refreshAll() {
        refreshCertificates()
        refreshKeychain()
        refreshPermissions()
    }

    // MARK: - 权限检查

    /// 重新读取系统权限状态（文件夹权限用上次检查结果，不主动弹窗）。
    public func refreshPermissions() {
        let snapshot = SystemPermissionChecker.evaluate(folderStates: folderPermissionStates)
        permissions = snapshot.items
        permissionsCheckedAt = snapshot.checkedAt
    }

    /// 检查桌面 / 文稿 / 下载文件夹访问权限（可能触发系统授权框）。
    public func checkFolderPermissions() async {
        permissionsBusy = true
        defer { permissionsBusy = false }
        let result = await Task.detached(priority: .userInitiated) {
            SystemPermissionChecker.checkFolders()
        }.value
        folderPermissionStates = result
        refreshPermissions()
    }

    /// 请求某单项权限（会弹系统授权框的那几项）。文件夹权限用 checkFolderPermissions。
    public func requestPermission(_ id: PermissionID) async {
        permissionsBusy = true
        defer { permissionsBusy = false }
        switch id {
        case .photosAdd:
            _ = await SystemPermissionChecker.requestPhotosAdd()
        case .screenRecording:
            _ = SystemPermissionChecker.requestScreenRecording()
        case .inputMonitoring:
            _ = SystemPermissionChecker.requestInputMonitoring()
        case .accessibility:
            _ = SystemPermissionChecker.requestAccessibility()
        case .desktopFolder, .documentsFolder, .downloadsFolder:
            let result = await Task.detached(priority: .userInitiated) {
                SystemPermissionChecker.checkFolders()
            }.value
            folderPermissionStates.merge(result) { _, new in new }
        default:
            break
        }
        refreshPermissions()
    }

    public func openPermissionSettings(for id: PermissionID) {
        if let url = SystemPermissionChecker.settingsURL(for: id) {
            NSWorkspace.shared.open(url)
        } else if let url = SystemPermissionChecker.privacyOverviewURL {
            NSWorkspace.shared.open(url)
        }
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
                                               authorized: summary.authorized || verifiedIdentityIDs.contains(id),
                                               note: nil))
            } else {
                out.append(TrustMeKeychainItem(id: id, service: TrustMePolicy.signingIdentityService,
                                               account: "CN=Skyc8266 · \(digest)",
                                               authorized: verifiedIdentityIDs.contains(id),
                                               note: L10n.t("无法读取这个身份私钥的访问控制信息，点「一键授权」会做一次签名探测")))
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

    // MARK: - 钥匙串扫描与授权

    /// 扫描所有 DeepSleep 命名空间下的通用密码条目 + 代码签名身份私钥。
    /// 通用密码条目的状态用「不弹窗的读取探测」判断（能读=已授权，读不到=需授权），
    /// 不再读旧式 ACL 元数据（数据保护钥匙串没有旧式 ACL，那条路永远判不出结果）。
    public func refreshKeychain() {
        scanning = true
        defer { scanning = false }

        guard let currentAppData else {
            keychainItems = []
            lastError = L10n.t("无法确定当前应用的钥匙串身份，跳过权限扫描")
            return
        }

        var items: [TrustMeKeychainItem] = []
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let rows = result as? [[String: Any]] {
            for row in rows {
                guard let service = row[kSecAttrService as String] as? String,
                      TrustMePolicy.isDeepSleepService(service) else { continue }
                let account = (row[kSecAttrAccount as String] as? String) ?? ""
                let id = "\(service)|\(account)"
                let refQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecReturnRef as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                ]
                var refResult: CFTypeRef?
                let refStatus = SecItemCopyMatching(refQuery as CFDictionary, &refResult)
                let verified = verifiedItems.contains(id)
                if refStatus == errSecSuccess, let refResult,
                   let lists = Self.aclApplicationLists(itemRef: refResult) {
                    let summary = TrustMePolicy.summarize(aclApplicationLists: lists,
                                                          currentAppData: currentAppData,
                                                          knownSelfBlobs: knownSelfBlobs)
                    let authorized = summary.authorized || verified
                    items.append(TrustMeKeychainItem(id: id, service: service, account: account,
                                                     authorized: authorized,
                                                     note: authorized ? nil : L10n.t("需要授权：点「一键授权」后系统会弹窗，选择「始终允许」。")))
                } else {
                    // 不是旧式钥匙串 ACL（或读取元数据失败）：无法预先判断，以曾经实际读取成功为准。
                    items.append(TrustMeKeychainItem(id: id, service: service, account: account,
                                                     authorized: verified,
                                                     note: verified ? nil : L10n.t("这个条目不是旧式钥匙串 ACL，无法预先判断；点「一键授权」实际读取一次即可。")))
                }
            }
        } else if status != errSecItemNotFound {
            lastError = Self.describe(status, prefix: L10n.t("列出钥匙串条目失败"))
        }
        if status == errSecSuccess || status == errSecItemNotFound {
            lastError = nil
        }

        // 代码签名身份（CN=Skyc8266）的私钥：不是 generic password，单独扫描。
        items.append(contentsOf: scanSigningIdentities())
        keychainItems = items.sorted {
            if $0.authorized != $1.authorized { return !$0.authorized }
            return $0.id < $1.id
        }
    }

    /// 针对未授权的条目逐个触发系统授权框：普通条目实际读一次内容，
    /// 身份私钥做一次最小签名；旧版独立条目读成功后立即并入集中条目 KeychainVault。
    public func authorizeMissing() async -> TrustMeAuthorizationReport {
        guard !authorizing else {
            return lastReport ?? TrustMeAuthorizationReport(attempted: 0, succeeded: 0,
                                                            cancelled: false, messages: [])
        }
        let pending = keychainItems.filter { !$0.authorized }
        guard !pending.isEmpty else {
            let report = TrustMeAuthorizationReport(attempted: 0, succeeded: 0, cancelled: false,
                                                    messages: [L10n.t("所有条目都可以读取，无需授权")])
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
            statusMessage = L10n.f("正在请求授权（{0}/{1}）：{2}", offset + 1, pending.count,
                                    Self.serviceLabel(entry.service))
            attempted += 1
            let status: OSStatus
            if entry.service == TrustMePolicy.signingIdentityService {
                if let key = identityKeys[entry.id] {
                    status = await Self.requestIdentityKeyAccess(key: key)
                    if status == errSecSuccess {
                        verifiedIdentityIDs.insert(entry.id)
                        UserDefaults.standard.set(Array(verifiedIdentityIDs), forKey: verifiedIdentityIDsKey)
                    }
                } else {
                    status = errSecItemNotFound
                }
            } else {
                status = await Self.requestReadData(service: entry.service, account: entry.account)
                if status == errSecSuccess {
                    if KeychainVault.shared.absorbLegacyItem(service: entry.service, account: entry.account) {
                        // 旧条目已并入集中条目：标记 vault 可读、旧条目会从扫描里消失。
                        verifiedItems.insert("\(KeychainVault.service)|\(KeychainVault.account)")
                    }
                    verifiedItems.insert(entry.id)
                    UserDefaults.standard.set(Array(verifiedItems), forKey: verifiedItemsKey)
                }
            }
            switch status {
            case errSecSuccess:
                succeeded += 1
                messages.append(L10n.f("已读取：{0}", displayName(entry)))
            case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
                cancelled = true
                messages.append(L10n.f("用户取消：{0}", displayName(entry)))
                lastError = L10n.t("你在系统授权框里选择了取消，已停止后续授权。")
            default:
                messages.append(L10n.f("{0}：{1}", displayName(entry),
                                       Self.describe(status, prefix: L10n.t("请求失败"))))
            }
            if cancelled { break }
        }

        refreshKeychain()
        // 刷新后再统计真正还缺的条目：刚授权的应该已经消失（旧条目已并入集中条目）。
        let stillMissing = keychainItems.filter { !$0.authorized }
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

    public static func serviceLabel(_ service: String) -> String {
        if service == TrustMePolicy.signingIdentityService { return L10n.t("代码签名身份私钥") }
        if service == KeychainVault.service { return L10n.t("Deep Sleep 凭据（集中条目）") }
        switch service {
        case KeychainVault.LegacyService.ddns:        return L10n.t("DDNS 凭据")
        case KeychainVault.LegacyService.certificate: return L10n.t("证书私钥")
        case KeychainVault.LegacyService.database:    return L10n.t("数据库密码")
        case KeychainVault.LegacyService.keepalive:   return L10n.t("AI 保活 API Key")
        case KeychainVault.LegacyService.email:       return L10n.t("邮件 SMTP 密码")
        default: return service
        }
    }

    private func displayName(_ entry: TrustMeKeychainItem) -> String {
        if entry.service == TrustMePolicy.signingIdentityService {
            return L10n.f("代码签名身份私钥（{0}）", entry.account)
        }
        return Self.serviceLabel(entry.service)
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
            return OSStatus(CFErrorGetCode(cfError))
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
            completion(KeychainVault.probeRead(service: service, account: account, nonInteractive: false))
        })
        DispatchQueue.global(qos: .userInitiated).async(execute: work)
    }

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
