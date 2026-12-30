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
    @Published public private(set) var checkingAll = false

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
    /// refreshKeychain 自己设置的「列出条目失败」文案。成功时只清这一条，
    /// 不顺手清掉别的操作留下的 lastError（例如用户取消授权的提示）。
    private var keychainListingError: String?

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

    /// 打开页面时一次性自动检查：证书信任状态、钥匙串内容实际可读性、全部系统权限。
    public func refreshAll() async {
        guard !checkingAll && !authorizing else { return }
        checkingAll = true
        defer { checkingAll = false }
        refreshCertificates()
        refreshPermissions()
        await refreshKeychain()
        await checkFolderPermissions()
    }

    /// 是否有需要用户点击「开始授权」才能解决的项目。
    public var needsAuthorization: Bool {
        if keychainItems.contains(where: { !$0.authorized }) { return true }
        return permissions.contains { $0.id.canRequestFromApp && $0.state != .granted }
    }

    public var isBusy: Bool {
        checkingAll || scanning || permissionsBusy || authorizing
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

    private struct PermissionAuthorizationResult {
        let attempted: Int
        let succeeded: Int
        let messages: [String]
    }

    /// 「开始授权」：一次性请求所有可由系统弹窗授予的权限（照片、屏幕录制、
    /// 输入监控、辅助功能、桌面/文稿/下载文件夹）。
    private func requestAllPermissions() async -> PermissionAuthorizationResult {
        var attempted = 0
        var succeeded = 0
        var messages: [String] = []
        refreshPermissions()

        // 文件夹访问一次性检查三个目录；第一次读取时系统可能逐个弹 TCC 授权框。
        let folderIDs = permissions
            .filter { $0.id.isFolder && $0.id.canRequestFromApp && $0.state != .granted }
            .map(\.id)
        if !folderIDs.isEmpty {
            let result = await Task.detached(priority: .userInitiated) {
                SystemPermissionChecker.checkFolders()
            }.value
            folderPermissionStates.merge(result) { _, new in new }
            refreshPermissions()
            for id in folderIDs {
                attempted += 1
                let state = permissions.first { $0.id == id }?.state ?? .unknown
                if state == .granted {
                    succeeded += 1
                    messages.append(L10n.f("已授权：{0}", id.title))
                } else {
                    messages.append(L10n.f("{0}：未授权，可在系统设置里开启", id.title))
                }
            }
        }

        let requestables = permissions.filter {
            !$0.id.isFolder && $0.id.canRequestFromApp && $0.state != .granted
        }.map(\.id)
        for id in requestables {
            switch id {
            case .photosAdd:
                _ = await SystemPermissionChecker.requestPhotosAdd()
            case .screenRecording:
                _ = SystemPermissionChecker.requestScreenRecording()
            case .inputMonitoring:
                _ = SystemPermissionChecker.requestInputMonitoring()
            case .accessibility:
                _ = SystemPermissionChecker.requestAccessibility()
            default:
                break
            }
            attempted += 1
            refreshPermissions()
            let state = permissions.first { $0.id == id }?.state ?? .unknown
            if state == .granted {
                succeeded += 1
                messages.append(L10n.f("已授权：{0}", id.title))
            } else {
                messages.append(L10n.f("{0}：未授权，可在系统设置里开启", id.title))
            }
        }

        refreshPermissions()
        return PermissionAuthorizationResult(attempted: attempted, succeeded: succeeded,
                                             messages: messages)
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

    /// 扫描 CN=Skyc8266 的代码签名身份私钥；对自身 ACL 信任当前应用（或已授权过）的
    /// 身份实际做一次最小签名，确认真的能调用，而不是只看 ACL 文本。
    private func scanSigningIdentities() async -> [TrustMeKeychainItem] {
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

            let verified = verifiedIdentityIDs.contains(id)
            var aclSummary: TrustMeACLSummary?
            if let currentAppData, let lists = Self.aclApplicationLists(itemRef: key) {
                aclSummary = TrustMePolicy.summarize(aclApplicationLists: lists,
                                                     currentAppData: currentAppData,
                                                     knownSelfBlobs: knownSelfBlobs)
            }
            let shouldProbe = verified || (aclSummary?.authorized == true)
            var authorized = false
            var note: String?
            if shouldProbe {
                let status = await Self.requestIdentityKeyAccess(key: key)
                authorized = status == errSecSuccess
                if !authorized {
                    note = Self.describe(status, prefix: L10n.t("身份私钥实际签名失败，需要重新授权"))
                }
            } else {
                note = L10n.t("需要授权：点「开始授权」后会做一次签名探测。")
            }
            out.append(TrustMeKeychainItem(id: id, service: TrustMePolicy.signingIdentityService,
                                           account: "CN=Skyc8266 · \(digest)",
                                           authorized: authorized, note: note))
        }
        return out
    }

    /// 把某一个钥匙串条目转换为「每条 ACL 的受信任应用数据列表」。
    /// 这个调用链只读 ACL 元数据，不涉及密文；仅用于避免对明确未授权的旧条目
    /// 发起会卡在 SecurityServer 的读取，最终是否可读仍以实际读取内容为准。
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
    /// 集中条目（vault）在扫描时实际 `kSecReturnData` 读取并解析内容：
    /// 能读出 = 可读取；读不到 = 待授权。旧版独立条目只列出来，留给「开始授权」
    /// 逐个实际读取并合并进 vault，避免打开页面时连续弹多个旧 ACL 授权框。
    public func refreshKeychain() async {
        scanning = true
        defer { scanning = false }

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
                let isVault = service == KeychainVault.service && account == KeychainVault.account

                // 旧版独立条目一律留给「开始授权」读取并合并，自动扫描不读它们的密文，
                // 以免多个旧 ACL 授权框在打开页面时连续弹出。
                if !isVault {
                    items.append(TrustMeKeychainItem(
                        id: id, service: service, account: account, authorized: false,
                        note: L10n.t("需要授权：点「开始授权」会实际读取这个条目的内容，成功后自动合并进集中条目。")))
                    continue
                }

                var aclSummary: TrustMeACLSummary?
                let refQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: account,
                    kSecReturnRef as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                ]
                var refResult: CFTypeRef?
                if SecItemCopyMatching(refQuery as CFDictionary, &refResult) == errSecSuccess,
                   let refResult, let currentAppData,
                   let lists = Self.aclApplicationLists(itemRef: refResult) {
                    aclSummary = TrustMePolicy.summarize(aclApplicationLists: lists,
                                                         currentAppData: currentAppData,
                                                         knownSelfBlobs: knownSelfBlobs)
                }

                let verified = verifiedItems.contains(id)
                // 集中条目必须实际读内容；旧条目只在 ACL 表明可读、或曾经读取成功时
                // 才自动探测，其余留给「开始授权」逐个实际读取，避免多个授权框同时弹出。
                let shouldProbe = verified
                    || (aclSummary?.authorized == true)
                    || (isVault && aclSummary == nil)
                if shouldProbe {
                    let read = await Self.requestReadData(service: service, account: account,
                                                          nonInteractive: true)
                    var authorized = read.status == errSecSuccess && read.data != nil
                    var note: String?
                    if authorized, isVault {
                        if let data = read.data,
                           (try? JSONDecoder().decode([String: Data].self, from: data)) == nil {
                            authorized = false
                            note = L10n.t("集中条目已经读出，但内容无法解析；请重新保存凭据或联系维护者。")
                        }
                    }
                    if !authorized, note == nil {
                        note = read.status == errSecSuccess
                            ? L10n.t("读取成功但没有返回内容；点「开始授权」再试一次。")
                            : Self.describe(read.status,
                                            prefix: L10n.t("实际读取失败，点「开始授权」后重新读取内容："))
                    }
                    items.append(TrustMeKeychainItem(id: id, service: service, account: account,
                                                     authorized: authorized, note: note))
                } else {
                    items.append(TrustMeKeychainItem(
                        id: id, service: service, account: account, authorized: false,
                        note: L10n.t("需要授权：点「开始授权」会实际读取这个条目的内容，成功后自动合并进集中条目。")))
                }
            }
        } else if status != errSecItemNotFound {
            let message = Self.describe(status, prefix: L10n.t("列出钥匙串条目失败"))
            keychainListingError = message
            lastError = message
        }
        if status == errSecSuccess || status == errSecItemNotFound,
           let previous = keychainListingError {
            if lastError == previous { lastError = nil }
            keychainListingError = nil
        }

        // 代码签名身份（CN=Skyc8266）的私钥：不是 generic password，单独扫描并实际签名探测。
        items.append(contentsOf: await scanSigningIdentities())
        keychainItems = items.sorted {
            if $0.authorized != $1.authorized { return !$0.authorized }
            return $0.id < $1.id
        }
    }

    /// 「开始授权」：对未授权的钥匙串条目逐个实际读取内容（身份私钥做签名探测），
    /// 旧版独立条目读成功后立即并入集中条目 KeychainVault；再一次性请求所有可由
    /// 系统弹窗授予的权限。取消授权时停止后续请求并如实报告。
    public func authorizeAll() async -> TrustMeAuthorizationReport {
        guard !authorizing else {
            return lastReport ?? TrustMeAuthorizationReport(attempted: 0, succeeded: 0,
                                                            cancelled: false, messages: [])
        }
        authorizing = true
        defer { authorizing = false }
        lastError = nil
        var messages: [String] = []
        var succeeded = 0
        var attempted = 0
        var cancelled = false

        let pending = keychainItems.filter { !$0.authorized }.sorted { lhs, rhs in
            let lhsVault = lhs.service == KeychainVault.service && lhs.account == KeychainVault.account
            let rhsVault = rhs.service == KeychainVault.service && rhs.account == KeychainVault.account
            if lhsVault != rhsVault { return lhsVault }
            return lhs.id < rhs.id
        }
        if pending.isEmpty {
            messages.append(L10n.t("钥匙串条目已经可以读取，无需授权"))
        }

        for (offset, entry) in pending.enumerated() {
            statusMessage = L10n.f("正在请求钥匙串访问（{0}/{1}）：{2}", offset + 1, pending.count,
                                    Self.serviceLabel(entry.service))
            attempted += 1
            var status: OSStatus = errSecSuccess
            var validationError: String?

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
                let read = await Self.requestReadData(service: entry.service, account: entry.account,
                                                      nonInteractive: false)
                status = read.status
                if status == errSecSuccess {
                    if let data = read.data {
                        if entry.service == KeychainVault.service && entry.account == KeychainVault.account {
                            if (try? JSONDecoder().decode([String: Data].self, from: data)) == nil {
                                validationError = L10n.t("集中条目内容无法解析，未完成授权")
                            }
                        } else if KeychainVault.vaultKey(forLegacyService: entry.service,
                                                         account: entry.account) != nil {
                            if KeychainVault.shared.absorbLegacyItem(service: entry.service,
                                                                      account: entry.account, data: data) {
                                let vaultID = "\(KeychainVault.service)|\(KeychainVault.account)"
                                verifiedItems.insert(vaultID)
                                let check = await Self.requestReadData(service: KeychainVault.service,
                                                                       account: KeychainVault.account,
                                                                       nonInteractive: true)
                                if check.status != errSecSuccess {
                                    validationError = Self.describe(check.status,
                                                                    prefix: L10n.t("集中条目合并后仍无法读取"))
                                }
                            } else {
                                validationError = L10n.t("旧条目内容无法并入集中条目")
                            }
                        }
                        if validationError == nil {
                            verifiedItems.insert(entry.id)
                            UserDefaults.standard.set(Array(verifiedItems), forKey: verifiedItemsKey)
                        }
                    } else {
                        status = errSecDecode
                    }
                }
            }

            if status == errSecSuccess, let validationError {
                messages.append(L10n.f("{0}：{1}", displayName(entry), validationError))
            } else {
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
            }
            if cancelled { break }
        }

        if !cancelled {
            statusMessage = L10n.t("正在请求系统权限…")
            let permissionResult = await requestAllPermissions()
            attempted += permissionResult.attempted
            succeeded += permissionResult.succeeded
            messages.append(contentsOf: permissionResult.messages)
        }

        await refreshKeychain()
        refreshPermissions()
        let stillMissing = keychainItems.filter { !$0.authorized }
        let stillMissingPermissions = permissions.filter {
            $0.id.canRequestFromApp && $0.state != .granted
        }
        let manualMissing = permissions.filter {
            !$0.id.canRequestFromApp && $0.state != .granted
        }
        if !cancelled {
            for item in manualMissing {
                messages.append(L10n.f("{0}：需在系统设置中手动开启", item.id.title))
            }
        }
        let report = TrustMeAuthorizationReport(attempted: attempted,
                                                succeeded: succeeded,
                                                cancelled: cancelled,
                                                messages: messages)
        lastReport = report
        if cancelled {
            statusMessage = L10n.t("授权已停止")
        } else if stillMissing.isEmpty && stillMissingPermissions.isEmpty {
            statusMessage = manualMissing.isEmpty
                ? L10n.t("所有授权已完成")
                : L10n.f("可自动授权的项目已完成；还有 {0} 项需在系统设置中手动开启", manualMissing.count)
        } else {
            let remaining = stillMissing.count + stillMissingPermissions.count
            statusMessage = L10n.f("{0} 项授权还需要确认", remaining)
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

    private static func requestReadData(service: String, account: String,
                                        nonInteractive: Bool) async -> KeychainVault.ReadResult {
        await withCheckedContinuation { (continuation: CheckedContinuation<KeychainVault.ReadResult, Never>) in
            performReadData(service: service, account: account,
                            nonInteractive: nonInteractive) { result in
                continuation.resume(returning: result)
            }
        }
    }

    private static func performReadData(service: String, account: String,
                                        nonInteractive: Bool,
                                        completion: @escaping (KeychainVault.ReadResult) -> Void) {
        let work = DispatchWorkItem(block: {
            completion(KeychainVault.readRaw(service: service, account: account,
                                             nonInteractive: nonInteractive))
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
