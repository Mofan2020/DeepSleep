//
//  test-trustme-service.swift
//  Deep Sleep 回归测试
//
//  只验证纯逻辑（命名空间筛选、ACL 判定、集中条目 key 规则、权限清单文案）。
//  不访问真实钥匙串、不读取 TCC 状态，不触发任何系统授权弹窗。
//

import Foundation
import Security

// MARK: - 最小桩（只给 TrustMeService 编译用）

public enum CertificateTrustDomain: Sendable {
    case user
    case admin
    public var title: String { self == .user ? "user" : "admin" }
}

public struct CertificateTrustStatus: Sendable {
    public var userTrusted: Bool
    public var adminTrusted: Bool
}

public protocol CertificateTrustManaging {
    func status(for certificatePEM: String) -> CertificateTrustStatus
    func add(certificatePEM: String, domain: CertificateTrustDomain) async throws
    func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws
}

public struct CertificateTrustManager: CertificateTrustManaging {
    public init() {}
    public func status(for certificatePEM: String) -> CertificateTrustStatus {
        CertificateTrustStatus(userTrusted: false, adminTrusted: false)
    }
    public func add(certificatePEM: String, domain: CertificateTrustDomain) async throws {}
    public func remove(certificatePEM: String, domain: CertificateTrustDomain) async throws {}
}

public struct StubSubject {
    public var commonName: String
}

public struct StubAuthority {
    public var name: String
    public var subject: StubSubject
    public var certificatePEM: String
    public var trustUserDomain: Bool = false
    public var trustAdminDomain: Bool = false
    public init(name: String, subject: StubSubject, certificatePEM: String,
                trustUserDomain: Bool = false, trustAdminDomain: Bool = false) {
        self.name = name
        self.subject = subject
        self.certificatePEM = certificatePEM
        self.trustUserDomain = trustUserDomain
        self.trustAdminDomain = trustAdminDomain
    }
}

public final class CertificateService {
    public static let shared = CertificateService()
    public var authorities: [StubAuthority] = []
    public init() {}
}

// MARK: - 测试

@MainActor
@main
struct TrustMeServiceTests {

    static func main() async {
        var passed = 0
        var failed = 0
        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                passed += 1
                print("[通过] \(name)")
            } else {
                failed += 1
                print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
            }
        }

        // 命名空间筛选：只认 Deep Sleep 自己的条目。
        check("集中条目属于 Deep Sleep 命名空间",
              TrustMePolicy.isDeepSleepService(KeychainVault.service))
        check("旧版 DDNS 条目属于 Deep Sleep 命名空间",
              TrustMePolicy.isDeepSleepService(KeychainVault.LegacyService.ddns))
        check("前缀相同但无分隔点的不算",
              !TrustMePolicy.isDeepSleepService("com.skyc8266.deepsleepfoo"))
        check("不相关条目不算", !TrustMePolicy.isDeepSleepService("com.apple.foo"))

        // 目标证书筛选。
        check("代码签名证书纳入目标", TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Skyc8266"))
        check("本地自签 CA 纳入目标",
              TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Deep Sleep Local CA"))
        check("其它证书不纳入", !TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Other"))

        // ACL 判定（纯数据）。
        let selfApp = Data("self-app".utf8)
        let otherApp = Data("other-app".utf8)
        let authorized = TrustMePolicy.summarize(aclApplicationLists: [[selfApp], [otherApp]],
                                                  currentAppData: selfApp)
        check("ACL 含当前应用即已授权", authorized.authorized && authorized.matchedACLCount == 1)
        let openOnly = TrustMePolicy.summarize(aclApplicationLists: [nil, []],
                                                currentAppData: selfApp)
        check("空应用列表不计为已授权", !openOnly.authorized && openOnly.openACLCount == 2)
        let remembered = TrustMePolicy.summarize(aclApplicationLists: [[otherApp]],
                                                  currentAppData: selfApp,
                                                  knownSelfBlobs: [otherApp])
        check("记住的自身应用数据视为已授权", remembered.authorized)

        // 集中条目的 key 规则。
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        check("DDNS key 带账户 UUID", VaultKey.ddns(id) == "ddns.11111111-2222-3333-4444-555555555555")
        check("证书 key 带证书 UUID",
              VaultKey.certificate(id) == "certificate.11111111-2222-3333-4444-555555555555")
        check("数据库 key 带安装 UUID",
              VaultKey.database(id) == "database.11111111-2222-3333-4444-555555555555")
        check("保活 key 带账户名", VaultKey.keepAlive(account: "work") == "keepalive.work")
        check("邮件密码 key 固定", VaultKey.emailPassword == "email.smtp-password")
        let keys = [VaultKey.ddns(id), VaultKey.certificate(id), VaultKey.database(id),
                    VaultKey.keepAlive(account: "work"), VaultKey.emailPassword]
        check("各类凭据 key 互不冲突", Set(keys).count == keys.count)

        // 条目模型。
        let item = TrustMeKeychainItem(id: "key", service: KeychainVault.service,
                                       account: KeychainVault.account, authorized: true)
        check("可读状态保存在条目上", item.authorized && item.note == nil)
        let locked = TrustMeKeychainItem(id: "key2", service: KeychainVault.service,
                                         account: KeychainVault.account, authorized: false,
                                         note: "需要授权")
        check("未授权条目可带说明", !locked.authorized && locked.note == "需要授权")

        // 服务名展示文案。
        check("集中条目的展示名",
              TrustMeService.serviceLabel(KeychainVault.service) == "Deep Sleep 凭据（集中条目）")
        check("DDNS 条目的展示名",
              TrustMeService.serviceLabel(KeychainVault.LegacyService.ddns) == "DDNS 凭据")
        check("未知服务原样显示", TrustMeService.serviceLabel("com.example.x") == "com.example.x")

        // 权限清单文案（不读取实际状态）。
        let ids = PermissionID.allCases
        check("权限项数量", ids.count == 11, "\(ids.count)")
        check("权限 id 唯一", Set(ids.map(\.id)).count == ids.count)
        check("权限标题非空", ids.allSatisfy { !$0.title.isEmpty })
        check("权限用途说明非空", ids.allSatisfy { !$0.purpose.isEmpty })
        check("权限可由应用主动请求",
              PermissionID.photosAdd.canRequestFromApp
                && PermissionID.screenRecording.canRequestFromApp
                && PermissionID.inputMonitoring.canRequestFromApp
                && PermissionID.accessibility.canRequestFromApp
                && PermissionID.desktopFolder.canRequestFromApp
                && PermissionID.documentsFolder.canRequestFromApp
                && PermissionID.downloadsFolder.canRequestFromApp)
        check("完全磁盘访问、系统音频录制、麦克风、相机只能到系统设置开启",
              !PermissionID.fullDiskAccess.canRequestFromApp
                && !PermissionID.audioCapture.canRequestFromApp
                && !PermissionID.microphone.canRequestFromApp
                && !PermissionID.camera.canRequestFromApp)
        check("音频录制持久化键稳定",
              SystemPermissionDefaults.audioTapPermissionKey == "com.skyc8266.deepsleep.audioTapPermission")

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
