//
//  test-certificate-service.swift
//  DeepSleep 回归测试
//
//  证书服务层：CA / 证书签发、用途与校验、信任自动回退、自动与手动续期、
//  导出与备份、导入自签 CA 与备份、删除连带清理。全部使用假引擎 / 内存
//  钥匙串 / 内存存档 / 内存信任，不联网、不碰真实钥匙串或系统信任设置。
//

import Foundation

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

private final class CertTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init() { current = Date(timeIntervalSince1970: 1_797_422_400) }

    var now: Date {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    func advance(days: Double) { advance(seconds: days * 86_400) }

    func advance(seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class FakeCertificateEngine: CertificateEngineProtocol, @unchecked Sendable {

    struct AuthorityCall {
        let subject: CertificateSubject
        let algorithm: CertificateKeyAlgorithm
        let validityDays: Int
        let now: Date
    }
    struct RenewCall {
        let authority: CertificateAuthority
        let privateKey: Data
        let validityDays: Int
        let now: Date
    }
    struct IssueCall {
        let authority: CertificateAuthority
        let privateKey: Data
        let subject: CertificateSubject
        let purpose: CertificatePurpose
        let sanDNS: [String]
        let sanIP: [String]
        let sanEmails: [String]
        let validityDays: Int
        let now: Date
    }

    var authorityCalls: [AuthorityCall] = []
    var renewCalls: [RenewCall] = []
    var issueCalls: [IssueCall] = []
    var inspectCalls = 0
    var normalizeCalls = 0
    var generateError: Error?
    var renewError: Error?
    var issueError: Error?
    var inspectError: Error?
    var normalizeError: Error?
    var imported = ImportedAuthorityMaterial(
        subject: CertificateSubject(commonName: "Imported Existing CA", organization: "Existing Org"),
        keyAlgorithm: .rsa2048,
        certificatePEM: "IMPORTED-CA-PEM",
        serialHex: "0000000000000000000000000000feed",
        subjectKeyIdentifierHex: "000000000000000000000000000000000000beef",
        notBefore: Date(timeIntervalSince1970: 1_700_000_000),
        notAfter: Date(timeIntervalSince1970: 1_700_000_000 + 365 * 86_400),
        privateKeyPKCS1: Data("imported-ca-key".utf8)
    )

    private var authorityCounter = 0
    private var renewCounter = 1000
    private var issueCounter = 2000

    func generateAuthority(subject: CertificateSubject,
                           algorithm: CertificateKeyAlgorithm,
                           validityDays: Int,
                           now: Date) throws -> IssuedCertificateMaterial {
        if let generateError { throw generateError }
        authorityCounter += 1
        authorityCalls.append(.init(subject: subject, algorithm: algorithm, validityDays: validityDays, now: now))
        let n = authorityCounter
        return IssuedCertificateMaterial(
            certificatePEM: "FAKE-CA-PEM-\(n)",
            serialHex: String(format: "%032x", n),
            subjectKeyIdentifierHex: String(format: "%040x", 100 + n),
            notBefore: now.addingTimeInterval(-300),
            notAfter: now.addingTimeInterval(Double(validityDays) * 86_400),
            privateKeyPKCS1: Data("fake-ca-key-\(n)".utf8)
        )
    }

    func renewAuthority(authority: CertificateAuthority,
                        privateKeyPKCS1: Data,
                        validityDays: Int,
                        now: Date) throws -> IssuedCertificateMaterial {
        if let renewError { throw renewError }
        renewCounter += 1
        renewCalls.append(.init(authority: authority, privateKey: privateKeyPKCS1,
                                validityDays: validityDays, now: now))
        let n = renewCounter
        return IssuedCertificateMaterial(
            certificatePEM: "FAKE-CA-RENEWED-\(n)",
            serialHex: String(format: "%032x", n),
            subjectKeyIdentifierHex: authority.subjectKeyIdentifierHex,
            notBefore: now.addingTimeInterval(-300),
            notAfter: now.addingTimeInterval(Double(validityDays) * 86_400),
            privateKeyPKCS1: privateKeyPKCS1
        )
    }

    func issueCertificate(authority: CertificateAuthority,
                          authorityPrivateKeyPKCS1: Data,
                          subject: CertificateSubject,
                          purpose: CertificatePurpose,
                          sanDNS: [String],
                          sanIP: [String],
                          sanEmails: [String],
                          validityDays: Int,
                          now: Date) throws -> IssuedCertificateMaterial {
        if let issueError { throw issueError }
        issueCounter += 1
        issueCalls.append(.init(authority: authority, privateKey: authorityPrivateKeyPKCS1,
                                subject: subject, purpose: purpose,
                                sanDNS: sanDNS, sanIP: sanIP, sanEmails: sanEmails,
                                validityDays: validityDays, now: now))
        let n = issueCounter
        return IssuedCertificateMaterial(
            certificatePEM: "FAKE-LEAF-PEM-\(n)",
            serialHex: String(format: "%032x", n),
            subjectKeyIdentifierHex: String(format: "%040x", 42_000 + n),
            notBefore: now.addingTimeInterval(-300),
            notAfter: now.addingTimeInterval(Double(validityDays) * 86_400),
            privateKeyPKCS1: Data("fake-leaf-key-\(n)".utf8)
        )
    }

    func inspectAuthority(certificateData: Data,
                          privateKeyData: Data) throws -> ImportedAuthorityMaterial {
        inspectCalls += 1
        if let inspectError { throw inspectError }
        return imported
    }

    func normalizePrivateKey(_ data: Data) throws -> (pkcs1: Data, bits: Int) {
        normalizeCalls += 1
        if let normalizeError { throw normalizeError }
        let text = String(data: data, encoding: .utf8) ?? ""
        guard text.contains("PRIVATE KEY") else {
            throw CertificateError.invalidPrivateKey("missing PEM header")
        }
        return (data, 2048)
    }
}

private struct ServiceHarness {
    let engine = FakeCertificateEngine()
    let keys = CertificateMemoryKeyStore()
    let trust = CertificateMemoryTrustManager()
    let store = CertificateMemoryStore()
    let clock = CertTestClock()

    @MainActor
    func make(loopInterval: TimeInterval = 300) -> CertificateService {
        CertificateService(engine: engine,
                           keyStore: keys,
                           trust: trust,
                           store: store,
                           now: { [clock] in clock.now },
                           sleeper: { _ in
                               try? await Task.sleep(nanoseconds: 60_000_000_000)
                           },
                           loopInterval: loopInterval)
    }
}

private func subject(_ cn: String = "Test Root CA") -> CertificateSubject {
    CertificateSubject(commonName: cn, organization: "Skyc8266",
                       organizationalUnit: "Test", country: "CN",
                       emailAddress: "ca@example.com")
}

@main
struct CertificateServiceTests {

    @MainActor
    static func main() async {
        // MARK: 自动添加信任：系统级失败后回退当前用户
        let h1 = ServiceHarness()
        h1.trust.alwaysFailAdminMessage = "helper not installed"
        let firstService = h1.make()
        do {
            let ca = try await firstService.createAuthority(name: "Test CA",
                                                       subject: subject(),
                                                       keyAlgorithm: .rsa2048,
                                                       validityDays: 3650,
                                                       renewBeforeDays: 30,
                                                       autoRenew: true)
            checkEqual("创建 CA 名称", "Test CA", ca.name)
            checkEqual("创建 CA 状态 keyUsage 算法", .rsa2048, ca.keyAlgorithm)
            checkEqual("创建 CA 保存私钥", Data("fake-ca-key-1".utf8), h1.keys.keys[ca.id])
            checkEqual("创建 CA 保存存档", 1, h1.store.archive?.authorities.count)
            checkEqual("创建 CA 自动回退用户信任", true, firstService.trustStatuses[ca.id]?.userTrusted)
            checkEqual("创建 CA 系统级未生效", false, firstService.trustStatuses[ca.id]?.adminTrusted)
            check("自动回退记录提示", firstService.lastTrustWarning?.contains("已加入当前用户信任") == true,
                  firstService.lastTrustWarning ?? "nil")
            checkEqual("自动回退只实际写入用户域", [CertificateTrustDomain.user], h1.trust.addedDomains.map { $0.1 })
            check("CA 存档不含私钥明文", !String(data: try JSONEncoder().encode(h1.store.archive), encoding: .utf8)!.contains("fake-ca-key"))
        } catch {
            check("创建 CA 自动回退", false, "\(error)")
        }

        // 系统级成功
        h1.trust.alwaysFailAdminMessage = nil
        h1.trust.resetCalls()
        let service = h1.make()
        do {
            let adminCA = try await service.createAuthority(name: "Admin CA",
                                                            subject: subject("Admin Root"),
                                                            keyAlgorithm: .rsa2048,
                                                            validityDays: 3650,
                                                            renewBeforeDays: 30,
                                                            autoRenew: true)
            checkEqual("系统级信任写入", [.admin], h1.trust.addedDomains.map { $0.1 })
            checkEqual("系统级信任状态", true, service.trustStatuses[adminCA.id]?.adminTrusted)
            check("系统级成功清空回退提示", service.lastTrustWarning == nil, service.lastTrustWarning ?? "nil")
        } catch {
            check("系统级信任创建", false, "\(error)")
        }

        // 校验失败不落盘、不生成密钥
        let beforeAuthorities = service.authorities.count
        let beforeKeys = h1.keys.saveCount
        do {
            _ = try await service.createAuthority(name: "Bad",
                                                  subject: CertificateSubject(commonName: ""),
                                                  keyAlgorithm: .rsa2048,
                                                  validityDays: 3650,
                                                  renewBeforeDays: 30,
                                                  autoRenew: true)
            check("空 CN 被拒", false)
        } catch let error as CertificateError {
            if case .validation = error { check("空 CN 被拒", true) }
            else { check("空 CN 被拒", false, "\(error)") }
        } catch { check("空 CN 被拒", false, "\(error)") }
        checkEqual("校验失败不新增 CA", beforeAuthorities, service.authorities.count)
        checkEqual("校验失败不写钥匙串", beforeKeys, h1.keys.saveCount)

        do {
            _ = try await service.createAuthority(name: "Bad Renew",
                                                  subject: subject("Renew"),
                                                  keyAlgorithm: .rsa2048,
                                                  validityDays: 10,
                                                  renewBeforeDays: 10,
                                                  autoRenew: true)
            check("提前续期不小于有效期被拒", false)
        } catch let error as CertificateError {
            if case .validation = error { check("提前续期不小于有效期被拒", true) }
            else { check("提前续期不小于有效期被拒", false, "\(error)") }
        } catch { check("提前续期不小于有效期被拒", false, "\(error)") }

        // 用户级信任也失败：记录保留但抛 trustFailed
        let hBoth = ServiceHarness()
        hBoth.trust.alwaysFailAdminMessage = "admin down"
        hBoth.trust.failDomain = .user
        hBoth.trust.failMessage = "user down"
        let bothService = hBoth.make()
        do {
            _ = try await bothService.createAuthority(name: "Both Fail", subject: subject("Both"),
                                                      keyAlgorithm: .rsa2048, validityDays: 365,
                                                      renewBeforeDays: 30, autoRenew: true)
            check("两种信任都失败时抛错", false)
        } catch let error as CertificateError {
            if case .trustFailed(let message) = error {
                check("两种信任都失败时抛错", true)
                check("信任错误包含两个原因", message.contains("admin down") && message.contains("user down"), message)
            } else { check("两种信任都失败时抛错", false, "\(error)") }
        } catch { check("两种信任都失败时抛错", false, "\(error)") }
        checkEqual("信任失败仍保留 CA 记录", 1, bothService.authorities.count)
        checkEqual("信任失败仍保存私钥", true, hBoth.keys.keys[bothService.authorities.first?.id ?? UUID()] != nil)
        checkEqual("信任失败状态为未信任", .untrusted, bothService.trustStatuses[bothService.authorities.first?.id ?? UUID()])
        check("信任失败写入 lastError", bothService.lastError != nil)

        // 钥匙串写入失败：不留下 CA 记录
        let hKeyFail = ServiceHarness()
        let keyFailService = hKeyFail.make()
        hKeyFail.keys.failNextSave = true
        do {
            _ = try await keyFailService.createAuthority(name: "Key Fail", subject: subject("Key Fail"),
                                                         keyAlgorithm: .rsa2048, validityDays: 365,
                                                         renewBeforeDays: 30, autoRenew: true)
            check("钥匙串失败抛错", false)
        } catch let error as CertificateError {
            if case .keyStoreFailed = error { check("钥匙串失败抛错", true) }
            else { check("钥匙串失败抛错", false, "\(error)") }
        } catch { check("钥匙串失败抛错", false, "\(error)") }
        checkEqual("钥匙串失败不新增 CA", 0, keyFailService.authorities.count)

        // 存档保存失败：回滚 CA 与私钥
        let hStoreFail = ServiceHarness()
        let storeFailService = hStoreFail.make()
        hStoreFail.store.failNextSave = true
        do {
            _ = try await storeFailService.createAuthority(name: "Store Fail", subject: subject("Store Fail"),
                                                           keyAlgorithm: .rsa2048, validityDays: 365,
                                                           renewBeforeDays: 30, autoRenew: true)
            check("存档失败抛错", false)
        } catch let error as CertificateError {
            if case .persistenceFailed = error { check("存档失败抛错", true) }
            else { check("存档失败抛错", false, "\(error)") }
        } catch { check("存档失败抛错", false, "\(error)") }
        checkEqual("存档失败回滚 CA", 0, storeFailService.authorities.count)
        checkEqual("存档失败回滚私钥", 1, hStoreFail.keys.deleteCount)

        // MARK: 签发证书
        guard let ca = service.authorities.first(where: { $0.name == "Test CA" }) else {
            print("[失败] 找不到测试 CA")
            exit(1)
        }

        do {
            let tls = try await service.issueCertificate(
                caID: ca.id,
                name: "Website",
                purpose: .tlsServer,
                subject: CertificateSubject(commonName: "example.com", organization: "Skyc8266"),
                sanDNS: ["Example.COM", "*.example.com", "example.com"],
                sanIP: ["192.168.1.10", "2001:db8::1"],
                sanEmails: ["ignored@example.com"],
                validityDays: 365,
                renewBeforeDays: 30,
                autoRenew: true
            )
            checkEqual("签发 TLS 名称", "Website", tls.name)
            checkEqual("TLS DNS 归一化去重", ["example.com", "*.example.com"], tls.sanDNS)
            checkEqual("TLS 忽略邮箱 SAN", [] as [String], tls.sanEmails)
            checkEqual("TLS 期限天数", 365, Int((tls.notAfter.timeIntervalSince(tls.notBefore) / 86_400).rounded()))
            checkEqual("TLS 保存私钥", Data("fake-leaf-key-2001".utf8), h1.keys.keys[tls.id])
            checkEqual("TLS 传给引擎的 CA", ca.certificatePEM, h1.engine.issueCalls.last?.authority.certificatePEM)
            checkEqual("TLS 传给引擎的私钥", Data("fake-ca-key-1".utf8), h1.engine.issueCalls.last?.privateKey)
            checkEqual("签发后存档证书数", 1, service.certificates.count)
            checkEqual("签发后存档写入", 1, h1.store.archive?.certificates.count)
            checkEqual("签发清空 lastError", nil, service.lastError)

            // 更新设置
            let updated = try service.updateCertificateSettings(id: tls.id, name: "Website Prod",
                                                                validityDays: 365, renewBeforeDays: 20, autoRenew: false)
            checkEqual("更新证书名称", "Website Prod", updated.name)
            checkEqual("更新证书有效期", 365, updated.validityDays)
            checkEqual("更新证书续期开关", false, updated.autoRenew)

            // 手动续期：新密钥替换、计数加一
            h1.clock.advance(days: 170)
            let renewed = try await service.renewCertificate(id: tls.id)
            checkEqual("手动续期次数", 1, renewed.renewalCount)
            checkEqual("手动续期新证书", "FAKE-LEAF-PEM-2002", renewed.certificatePEM)
            checkEqual("手动续期替换私钥", Data("fake-leaf-key-2002".utf8), h1.keys.keys[tls.id])
            check("手动续期延长到期", renewed.notAfter > tls.notAfter)
            checkEqual("手动续期保留用途", CertificatePurpose.tlsServer, renewed.purpose)
            checkEqual("手动续期 lastRenewedAt", h1.clock.now, renewed.lastRenewedAt ?? .distantPast)
        } catch {
            check("签发与续期 TLS 证书", false, "\(error)")
        }

        // 用途校验
        do {
            _ = try await service.issueCertificate(caID: ca.id, name: "Bad DNS", purpose: .tlsServer,
                                                   subject: CertificateSubject(commonName: "x"),
                                                   sanDNS: ["localhost"], sanIP: [], sanEmails: [],
                                                   validityDays: 30, renewBeforeDays: 10, autoRenew: true)
            check("TLS 非法 DNS 被拒", false)
        } catch let error as CertificateError {
            if case .validation = error { check("TLS 非法 DNS 被拒", true) }
            else { check("TLS 非法 DNS 被拒", false, "\(error)") }
        } catch { check("TLS 非法 DNS 被拒", false, "\(error)") }

        do {
            _ = try await service.issueCertificate(caID: ca.id, name: "Bad IP", purpose: .tlsServer,
                                                   subject: CertificateSubject(commonName: "x.example.com"),
                                                   sanDNS: [], sanIP: ["999.1.1.1"], sanEmails: [],
                                                   validityDays: 30, renewBeforeDays: 10, autoRenew: true)
            check("TLS 非法 IP 被拒", false)
        } catch let error as CertificateError {
            if case .validation = error { check("TLS 非法 IP 被拒", true) }
            else { check("TLS 非法 IP 被拒", false, "\(error)") }
        } catch { check("TLS 非法 IP 被拒", false, "\(error)") }

        do {
            _ = try await service.issueCertificate(caID: ca.id, name: "Too Long", purpose: .tlsServer,
                                                   subject: CertificateSubject(commonName: "x.example.com"),
                                                   sanDNS: ["x.example.com"], sanIP: [], sanEmails: [],
                                                   validityDays: 5000, renewBeforeDays: 30, autoRenew: true)
            check("超过 CA 剩余有效期被拒", false)
        } catch let error as CertificateError {
            if case .validation = error { check("超过 CA 剩余有效期被拒", true) }
            else { check("超过 CA 剩余有效期被拒", false, "\(error)") }
        } catch { check("超过 CA 剩余有效期被拒", false, "\(error)") }

        do {
            _ = try await service.issueCertificate(caID: UUID(), name: "No CA", purpose: .document,
                                                   subject: CertificateSubject(commonName: "Doc"),
                                                   sanDNS: [], sanIP: [], sanEmails: [],
                                                   validityDays: 30, renewBeforeDays: 10, autoRenew: true)
            check("不存在的 CA 报错", false)
        } catch let error as CertificateError {
            if case .notFound = error { check("不存在的 CA 报错", true) }
            else { check("不存在的 CA 报错", false, "\(error)") }
        } catch { check("不存在的 CA 报错", false, "\(error)") }

        let issueCountBefore = service.certificates.count
        do {
            let email = try await service.issueCertificate(
                caID: ca.id, name: "Mail", purpose: .email,
                subject: CertificateSubject(commonName: "Alice", emailAddress: "alice@example.com"),
                sanDNS: ["ignored.example.com"], sanIP: [], sanEmails: ["Alice.Work@example.com"],
                validityDays: 90, renewBeforeDays: 20, autoRenew: true)
            checkEqual("电邮自动补上主题邮箱并小写", ["alice.work@example.com", "alice@example.com"], email.sanEmails)
            checkEqual("电邮清空 DNS SAN", [] as [String], email.sanDNS)
            checkEqual("电邮传给引擎的 SAN", ["alice.work@example.com", "alice@example.com"], h1.engine.issueCalls.last?.sanEmails)

            let doc = try await service.issueCertificate(
                caID: ca.id, name: "Doc", purpose: .document,
                subject: CertificateSubject(commonName: "Doc Signer"),
                sanDNS: ["ignored.com"], sanIP: ["10.0.0.2"], sanEmails: ["x@y.com"],
                validityDays: 90, renewBeforeDays: 20, autoRenew: false)
            checkEqual("文档清空所有 SAN", 0, doc.sanDNS.count + doc.sanIP.count + doc.sanEmails.count)
            checkEqual("文档用途传引擎", CertificatePurpose.document, h1.engine.issueCalls.last?.purpose)
        } catch {
            check("签发电邮与文档证书", false, "\(error)")
        }
        checkEqual("签发失败/被拒不新增记录", issueCountBefore + 2, service.certificates.count)

        // 引擎错误
        h1.engine.issueError = CertificateError.cryptoFailed("engine down")
        do {
            _ = try await service.issueCertificate(caID: ca.id, name: "Engine Fail", purpose: .document,
                                                   subject: CertificateSubject(commonName: "Engine Fail"),
                                                   sanDNS: [], sanIP: [], sanEmails: [],
                                                   validityDays: 30, renewBeforeDays: 10, autoRenew: true)
            check("引擎失败抛错", false)
        } catch let error as CertificateError {
            if case .cryptoFailed = error { check("引擎失败抛错", true) }
            else { check("引擎失败抛错", false, "\(error)") }
        } catch { check("引擎失败抛错", false, "\(error)") }
        h1.engine.issueError = nil
        check("引擎失败写入 lastError", service.lastError?.contains("engine down") == true, service.lastError ?? "nil")

        // 缺少 CA 私钥
        let hMissingCAKey = ServiceHarness()
        hMissingCAKey.trust.alwaysFailAdminMessage = nil
        let missingService = hMissingCAKey.make()
        do {
            let missingCA = try await missingService.createAuthority(name: "Missing Key Caveat", subject: subject("Missing"),
                                                                     keyAlgorithm: .rsa2048, validityDays: 365,
                                                                     renewBeforeDays: 30, autoRenew: true)
            try hMissingCAKey.keys.deleteKey(id: missingCA.id)
            check("缺私钥的 CA 不可用于签发", missingService.signingUnavailableReason(for: missingCA) != nil)
            _ = try await missingService.issueCertificate(caID: missingCA.id, name: "Leaf",
                                                          purpose: .document,
                                                          subject: CertificateSubject(commonName: "Leaf"),
                                                          sanDNS: [], sanIP: [], sanEmails: [],
                                                          validityDays: 30, renewBeforeDays: 10, autoRenew: true)
            check("缺 CA 私钥时报错", false)
        } catch let error as CertificateError {
            if case .missingPrivateKey = error { check("缺 CA 私钥时报错", true) }
            else { check("缺 CA 私钥时报错", false, "\(error)") }
        } catch { check("缺 CA 私钥时报错", false, "\(error)") }

        // MARK: 自动续期
        let hAuto = ServiceHarness()
        let autoService = hAuto.make()
        do {
            let autoCA = try await autoService.createAuthority(name: "Auto CA", subject: subject("Auto CA"),
                                                               keyAlgorithm: .rsa2048, validityDays: 365,
                                                               renewBeforeDays: 30, autoRenew: true)
            let leaf = try await autoService.issueCertificate(caID: autoCA.id, name: "Auto Leaf",
                                                              purpose: .document,
                                                              subject: CertificateSubject(commonName: "Auto Leaf"),
                                                              sanDNS: [], sanIP: [], sanEmails: [],
                                                              validityDays: 60, renewBeforeDays: 10, autoRenew: true)
            let manual = try await autoService.issueCertificate(caID: autoCA.id, name: "Manual Leaf",
                                                                purpose: .document,
                                                                subject: CertificateSubject(commonName: "Manual Leaf"),
                                                                sanDNS: [], sanIP: [], sanEmails: [],
                                                                validityDays: 5, renewBeforeDays: 10, autoRenew: false)
            let noneDue = await autoService.runRenewalCheck()
            checkEqual("未到期自动续期跳过", 0, noneDue)
            hAuto.clock.advance(days: 51)
            let renewedCount = await autoService.runRenewalCheck()
            checkEqual("到期自动续期 1 项", 1, renewedCount)
            let refreshedLeaf = autoService.certificates.first(where: { $0.id == leaf.id })
            checkEqual("自动续期增加计数", 1, refreshedLeaf?.renewalCount)
            checkEqual("自动续期使用 CA 私钥", Data("fake-ca-key-1".utf8), hAuto.engine.issueCalls.last?.privateKey)
            let refreshedManual = autoService.certificates.first(where: { $0.id == manual.id })
            checkEqual("关闭自动续期不续期", 0, refreshedManual?.renewalCount)
            checkEqual("自动续期一次只做到期项", 3, hAuto.engine.issueCalls.count)

            // CA 临近到期：先续 CA（同私钥），再续叶子
            hAuto.clock.advance(days: 310) // CA 剩 4 天；叶子创建约 361 天前（60天有效）已过期且自动续期
            let renewCACount = await autoService.runRenewalCheck()
            let refreshedCA = authFor(autoService, id: autoCA.id)
            checkEqual("CA 自动续期计数", 1, refreshedCA?.renewalCount)
            checkEqual("CA 续期复用原私钥", Data("fake-ca-key-1".utf8), hAuto.keys.keys[autoCA.id])
            checkEqual("CA 续期传给引擎的私钥", Data("fake-ca-key-1".utf8), hAuto.engine.renewCalls.first?.privateKey)
            check("CA 自动续期延长到期", (refreshedCA?.notAfter ?? .distantPast) > autoCA.notAfter)
            check("CA 自动续期重新写入信任", hAuto.trust.addedDomains.contains(where: { $0.0 == restoredTrustPEM(refreshedCA) }))
            check("CA 自动续期后叶子也续期", renewCACount >= 2, "\(renewCACount)")
        } catch {
            check("自动续期流程", false, "\(error)")
        }

        // 管理 CA 到期导致续期失败，错误写进记录
        let hExpired = ServiceHarness()
        let expiredService = hExpired.make()
        do {
            let shortCA = try await expiredService.createAuthority(name: "Short CA", subject: subject("Short"),
                                                                   keyAlgorithm: .rsa2048, validityDays: 10,
                                                                   renewBeforeDays: 2, autoRenew: false)
            let leaf = try await expiredService.issueCertificate(caID: shortCA.id, name: "Short Leaf",
                                                                 purpose: .document,
                                                                 subject: CertificateSubject(commonName: "Short Leaf"),
                                                                 sanDNS: [], sanIP: [], sanEmails: [],
                                                                 validityDays: 5, renewBeforeDays: 1, autoRenew: true)
            hExpired.clock.advance(days: 11)
            check("过期 CA 不可用于签发", expiredService.signingUnavailableReason(for: shortCA) != nil)
            do {
                _ = try await expiredService.issueCertificate(caID: shortCA.id, name: "Late Leaf",
                                                               purpose: .document,
                                                               subject: CertificateSubject(commonName: "Late Leaf"),
                                                               sanDNS: [], sanIP: [], sanEmails: [],
                                                               validityDays: 1, renewBeforeDays: 1, autoRenew: false)
                check("用过期 CA 签发被拒绝", false)
            } catch let error as CertificateError {
                if case .validation(let issues) = error {
                    check("用过期 CA 签发被拒绝", issues.contains { $0.contains("已过期") })
                } else {
                    check("用过期 CA 签发被拒绝", false, "\(error)")
                }
            } catch {
                check("用过期 CA 签发被拒绝", false, "\(error)")
            }
            let count = await expiredService.runRenewalCheck()
            checkEqual("CA 过期不续期叶子", 0, count)
            let failedLeaf = expiredService.certificates.first(where: { $0.id == leaf.id })
            check("续期失败写入证书 lastError", failedLeaf?.lastError != nil, failedLeaf?.lastError ?? "nil")
            check("续期失败写入服务 lastError", expiredService.lastError != nil)
        } catch {
            check("过期 CA 续期失败场景", false, "\(error)")
        }

        // MARK: 信任增删
        let hTrust = ServiceHarness()
        hTrust.trust.alwaysFailAdminMessage = nil
        let trustService = hTrust.make()
        do {
            let trustCA = try await trustService.createAuthority(name: "Trust CA", subject: subject("Trust"),
                                                                 keyAlgorithm: .rsa2048, validityDays: 365,
                                                                 renewBeforeDays: 30, autoRenew: true)
            hTrust.trust.alwaysFailAdminMessage = "helper unavailable"
            do {
                _ = try await trustService.addTrust(id: trustCA.id, domain: .admin)
                check("手动加系统信任失败会抛错", false)
            } catch let error as CertificateError {
                if case .trustFailed = error { check("手动加系统信任失败会抛错", true) }
                else { check("手动加系统信任失败会抛错", false, "\(error)") }
            } catch { check("手动加系统信任失败会抛错", false, "\(error)") }
            hTrust.trust.alwaysFailAdminMessage = nil
            let status = try await trustService.addTrust(id: trustCA.id, domain: .admin)
            checkEqual("手动加系统信任状态", true, status.adminTrusted)
            let withUser = try await trustService.addTrust(id: trustCA.id, domain: .user)
            checkEqual("手动加用户信任状态", true, withUser.userTrusted)
            let removedStatus = try await trustService.removeTrust(id: trustCA.id, domain: .admin)
            checkEqual("手动删系统信任", false, removedStatus.adminTrusted)
            checkEqual("用户信任保留", true, trustService.trustStatuses[trustCA.id]?.userTrusted)
        } catch {
            check("信任增删场景", false, "\(error)")
        }

        // MARK: 导出与备份
        do {
            let publicCA = try service.exportAuthorityPEM(id: ca.id, includePrivateKey: false)
            checkEqual("导出 CA 公开证书", ca.certificatePEM, publicCA)
            let privateCA = try service.exportAuthorityPEM(id: ca.id, includePrivateKey: true)
            checkEqual("导出 CA 带私钥", ca.certificatePEM + "\n" + CertificateKeyTools.pkcs8PEM(fromPKCS1: Data("fake-ca-key-1".utf8)), privateCA)
            let caZip = try service.exportAuthorityZip(id: ca.id)
            check("CA 导出是 ZIP", caZip.prefix(4) == Data([0x50, 0x4b, 0x03, 0x04]))
            let caZipText = String(decoding: caZip, as: UTF8.self)
            check("CA ZIP 含 private-key.pem", caZipText.contains("private-key.pem"))
            check("CA ZIP 含私钥 PEM", caZipText.contains("BEGIN PRIVATE KEY"))
            check("CA ZIP 含 ca.pem 与 CA 证书", caZipText.contains("ca.pem") && caZipText.contains(ca.certificatePEM))
            check("CA ZIP 不含重复的 cert.pem", !caZipText.contains("cert.pem"))
            let backupData = try service.exportBackup()
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let backup = try decoder.decode(CertificateBackup.self, from: backupData)
            checkEqual("备份格式标识", CertificateBackup.formatIdentifier, backup.format)
            checkEqual("备份包含全部 CA", service.authorities.count, backup.authorities.count)
            checkEqual("备份包含全部证书", service.certificates.count, backup.certificates.count)
            check("备份含私钥 PEM", backup.authorities.allSatisfy { $0.privateKeyPEM.contains("BEGIN PRIVATE KEY") })
            let archiveText = String(data: try JSONEncoder().encode(h1.store.archive), encoding: .utf8) ?? ""
            check("公开存档不含私钥", !archiveText.contains("PRIVATE KEY") && !archiveText.contains("fake-ca-key"))
            let leafToExport = service.certificates[0]
            let leafPEM = try service.exportCertificatePEM(id: leafToExport.id, includePrivateKey: true)
            checkEqual("导出叶子证书带私钥",
                       leafToExport.certificatePEM + "\n" + CertificateKeyTools.pkcs8PEM(fromPKCS1: Data("fake-leaf-key-2002".utf8)),
                       leafPEM)
            let leafZip = try service.exportCertificateZip(id: leafToExport.id)
            let leafZipText = String(decoding: leafZip, as: UTF8.self)
            check("证书导出是 ZIP", leafZip.prefix(4) == Data([0x50, 0x4b, 0x03, 0x04]))
            check("证书 ZIP 含 private-key.pem", leafZipText.contains("private-key.pem"))
            check("证书 ZIP 含私钥 PEM", leafZipText.contains("BEGIN PRIVATE KEY"))
            check("证书 ZIP 含 ca.pem 与签发 CA", leafZipText.contains("ca.pem") && leafZipText.contains(ca.certificatePEM))
            check("证书 ZIP 含 cert.pem 与叶子证书", leafZipText.contains("cert.pem") && leafZipText.contains(leafToExport.certificatePEM))
        } catch {
            check("导出与备份", false, "\(error)")
        }
        do {
            guard let someCA = service.authorities.first else { throw CertificateError.notFound("CA") }
            try h1.keys.deleteKey(id: someCA.id)
            do {
                _ = try service.exportBackup()
                check("备份缺私钥抛错", false)
            } catch let error as CertificateError {
                if case .exportFailed = error { check("备份缺私钥抛错", true) }
                else { check("备份缺私钥抛错", false, "\(error)") }
            } catch { check("备份缺私钥抛错", false, "\(error)") }
        } catch {
            check("备份缺私钥场景", false, "\(error)")
        }

        // MARK: 导入自签 CA
        let hImport = ServiceHarness()
        let importService = hImport.make()
        do {
            let imported = try await importService.importAuthority(
                certificateData: Data("some cert".utf8),
                privateKeyData: Data("some key".utf8))
            checkEqual("导入 CA 名称取 CN", "Imported Existing CA", imported.name)
            checkEqual("导入 CA 标记", true, imported.isImported)
            checkEqual("导入 CA 默认不自动续期", false, imported.autoRenew)
            checkEqual("导入 CA 有效期按原证书", 365, imported.validityDays)
            checkEqual("导入 CA 保存私钥", Data("imported-ca-key".utf8), hImport.keys.keys[imported.id])
            check("导入 CA 初始未信任", importService.trustStatuses[imported.id] == .untrusted)
            do {
                _ = try await importService.importAuthority(certificateData: Data("some cert".utf8),
                                                            privateKeyData: Data("some key".utf8))
                check("重复导入被拒", false)
            } catch let error as CertificateError {
                if case .importFailed = error { check("重复导入被拒", true) }
                else { check("重复导入被拒", false, "\(error)") }
            } catch { check("重复导入被拒", false, "\(error)") }
        } catch {
            check("导入自签 CA", false, "\(error)")
        }

        // 导入失败与钥匙串失败回滚
        let hImportFail = ServiceHarness()
        let importFailService = hImportFail.make()
        hImportFail.engine.inspectError = CertificateError.keyMismatch
        do {
            _ = try await importFailService.importAuthority(certificateData: Data("c".utf8), privateKeyData: Data("k".utf8))
            check("导入不匹配抛错", false)
        } catch let error as CertificateError {
            if case .keyMismatch = error { check("导入不匹配抛错", true) }
            else { check("导入不匹配抛错", false, "\(error)") }
        } catch { check("导入不匹配抛错", false, "\(error)") }
        iCheckEmpty(importFailService.authorities, "导入不匹配不新增记录")

        let hImportKeyFail = ServiceHarness()
        let importKeyFailService = hImportKeyFail.make()
        hImportKeyFail.keys.failNextSave = true
        do {
            _ = try await importKeyFailService.importAuthority(certificateData: Data("c".utf8), privateKeyData: Data("k".utf8))
            check("导入写钥匙串失败抛错", false)
        } catch let error as CertificateError {
            if case .keyStoreFailed = error { check("导入写钥匙串失败抛错", true) }
            else { check("导入写钥匙串失败抛错", false, "\(error)") }
        } catch { check("导入写钥匙串失败抛错", false, "\(error)") }
        iCheckEmpty(importKeyFailService.authorities, "导入写钥匙串失败不新增记录")

        // MARK: 备份导入与文件导入
        let hBackupSource = ServiceHarness()
        let backupSourceService = hBackupSource.make()
        do {
            hBackupSource.trust.alwaysFailAdminMessage = nil
            let srcCA = try await backupSourceService.createAuthority(name: "Backup CA", subject: subject("Backup"),
                                                                       keyAlgorithm: .rsa2048, validityDays: 365,
                                                                       renewBeforeDays: 30, autoRenew: false)
            let srcLeaf = try await backupSourceService.issueCertificate(caID: srcCA.id, name: "Backup Leaf",
                                                                          purpose: .tlsServer,
                                                                          subject: CertificateSubject(commonName: "backup.example.com"),
                                                                          sanDNS: ["backup.example.com"], sanIP: [], sanEmails: [],
                                                                          validityDays: 90, renewBeforeDays: 20, autoRenew: false)
            let data = try backupSourceService.exportBackup()
            let hTarget = ServiceHarness()
            let targetService = hTarget.make()
            let count = try targetService.importBackup(data: data)
            checkEqual("备份恢复数量", 2, count)
            checkEqual("备份恢复 CA 名称", "Backup CA", targetService.authorities.first?.name)
            checkEqual("备份恢复证书名称", "Backup Leaf", targetService.certificates.first?.name)
            check("备份恢复 CA 私钥", hTarget.keys.keys[srcCA.id] != nil)
            check("备份恢复叶子私钥", hTarget.keys.keys[srcLeaf.id] != nil)
            let duplicateCount = try targetService.importBackup(data: data)
            checkEqual("重复导入备份不重复新增", 0, duplicateCount)
            checkEqual("恢复后 CA 未信任", .untrusted, targetService.trustStatuses[srcCA.id])

            // 新服务从存档 + 钥匙串重载
            let reloaded = hTarget.make()
            reloaded.loadIfNeeded()
            checkEqual("重载 CA 数量", 1, reloaded.authorities.count)
            checkEqual("重载证书数量", 1, reloaded.certificates.count)

            // 文件导入：分开的证书 + 私钥
            let hFiles = ServiceHarness()
            let filesService = hFiles.make()
            let fakeCertPEM = PEM.encode(Data("cert-bytes".utf8), label: "CERTIFICATE")
            let fakeKeyPEM = CertificateKeyTools.pkcs8PEM(fromPKCS1: Data("key-bytes".utf8))
            let message = try await filesService.importFiles([Data(fakeCertPEM.utf8), Data(fakeKeyPEM.utf8)])
            check("PEM 证书 + 私钥文件导入成功", message.contains("Imported Existing CA"), message)
            checkEqual("文件导入新增 CA", 1, filesService.authorities.count)

            // 备份文件导入
            let hFilesBackup = ServiceHarness()
            let filesBackupService = hFilesBackup.make()
            let backupMessage = try await filesBackupService.importFiles([data])
            check("备份文件导入成功", backupMessage.contains("2"), backupMessage)
            checkEqual("备份文件导入 CA", 1, filesBackupService.authorities.count)
            checkEqual("备份文件导入证书", 1, filesBackupService.certificates.count)

            // 只选证书没有私钥 / 不匹配
            let hFilesMissing = ServiceHarness()
            do {
                _ = try await hFilesMissing.make().importFiles([Data(fakeCertPEM.utf8)])
                check("缺私钥文件被拒", false)
            } catch let error as CertificateError {
                if case .importFailed = error { check("缺私钥文件被拒", true) }
                else { check("缺私钥文件被拒", false, "\(error)") }
            } catch { check("缺私钥文件被拒", false, "\(error)") }
            let hFilesMismatch = ServiceHarness()
            hFilesMismatch.engine.inspectError = CertificateError.keyMismatch
            do {
                _ = try await hFilesMismatch.make().importFiles([Data(fakeCertPEM.utf8), Data(fakeKeyPEM.utf8)])
                check("文件私钥不匹配被拒", false)
            } catch let error as CertificateError {
                if case .importFailed = error { check("文件私钥不匹配被拒", true) }
                else { check("文件私钥不匹配被拒", false, "\(error)") }
            } catch { check("文件私钥不匹配被拒", false, "\(error)") }

            // 损坏备份
            do {
                _ = try targetService.importBackup(data: Data("not-json".utf8))
                check("损坏备份被拒", false)
            } catch let error as CertificateError {
                if case .importFailed = error { check("损坏备份被拒", true) }
                else { check("损坏备份被拒", false, "\(error)") }
            } catch { check("损坏备份被拒", false, "\(error)") }
        } catch {
            check("备份与文件导入流程", false, "\(error)")
        }

        // MARK: 删除连带清理
        let hDelete = ServiceHarness()
        hDelete.trust.alwaysFailAdminMessage = nil
        let deleteService = hDelete.make()
        do {
            let delCA = try await deleteService.createAuthority(name: "Delete CA", subject: subject("Delete"),
                                                                 keyAlgorithm: .rsa2048, validityDays: 365,
                                                                 renewBeforeDays: 30, autoRenew: false)
            let delLeaf = try await deleteService.issueCertificate(caID: delCA.id, name: "Delete Leaf",
                                                                    purpose: .document,
                                                                    subject: CertificateSubject(commonName: "Delete Leaf"),
                                                                    sanDNS: [], sanIP: [], sanEmails: [],
                                                                    validityDays: 30, renewBeforeDays: 10, autoRenew: false)
            // 此时 CA 为系统级信任；再补上用户级，删除时两个都要移除。
            _ = try await deleteService.addTrust(id: delCA.id, domain: .user)
            hDelete.trust.resetCalls()
            await deleteService.deleteAuthority(id: delCA.id)
            checkEqual("删除 CA 移除记录", 0, deleteService.authorities.count)
            checkEqual("删除 CA 连带删除证书", 0, deleteService.certificates.count)
            check("删除 CA 删除 CA 与叶子私钥",
                  hDelete.keys.deletedIDs.contains(delCA.id) && hDelete.keys.deletedIDs.contains(delLeaf.id))
            let removedDomains = Set(hDelete.trust.removedDomains.map { $0.1 })
            checkEqual("删除 CA 移除两域信任", Set([CertificateTrustDomain.admin, .user]), removedDomains)
            checkEqual("删除 CA 清空服务 lastError", nil, deleteService.lastError)
        } catch {
            check("删除 CA 连带清理", false, "\(error)")
        }

        // 删除时信任清理失败仍删记录，但报告错误
        let hDelFail = ServiceHarness()
        let delFailService = hDelFail.make()
        do {
            let ca = try await delFailService.createAuthority(name: "Del Fail CA", subject: subject("Del Fail"),
                                                               keyAlgorithm: .rsa2048, validityDays: 30,
                                                               renewBeforeDays: 5, autoRenew: false)
            hDelFail.trust.failDomain = .admin
            await delFailService.deleteAuthority(id: ca.id)
            checkEqual("删除信任失败仍删除记录", 0, delFailService.authorities.count)
            check("删除信任失败写入 lastError", delFailService.lastError?.contains("清理项失败") == true,
                  delFailService.lastError ?? "nil")
        } catch {
            check("删除信任失败场景", false, "\(error)")
        }

        // MARK: 启动/停止
        let hLoop = ServiceHarness()
        let loopService = hLoop.make()
        loopService.start()
        check("start 后运行中", loopService.isRunning)
        loopService.stop()
        check("stop 后停止", !loopService.isRunning)

        // MARK: CA 自动续期失败：不增加续期次数，错误写到 CA
        let hRenewFail = ServiceHarness()
        let renewFailService = hRenewFail.make()
        do {
            let ca = try await renewFailService.createAuthority(name: "Renew Fail CA",
                                                                 subject: subject("Renew Fail"),
                                                                 keyAlgorithm: .rsa2048, validityDays: 30,
                                                                 renewBeforeDays: 10, autoRenew: true)
            hRenewFail.engine.renewError = CertificateError.cryptoFailed("renew backend down")
            hRenewFail.clock.advance(days: 25)
            let count = await renewFailService.runRenewalCheck()
            checkEqual("CA 续期失败返回 0", 0, count)
            let after = renewFailService.authorities.first(where: { $0.id == ca.id })
            checkEqual("CA 续期失败不增加次数", 0, after?.renewalCount ?? -1)
            check("CA 续期失败写入 lastError", after?.lastError?.contains("renew backend down") == true,
                  after?.lastError ?? "nil")
            check("服务 lastError 同步", renewFailService.lastError != nil)
        } catch {
            check("CA 续期失败场景", false, "\(error)")
        }

        print("")
        print(failed == 0 ? "测试结论: 全部通过" : "测试结论: \(failed) 项失败")
        exit(failed == 0 ? 0 : 1)
    }

    @MainActor
    private static func authFor(_ service: CertificateService, id: UUID) -> CertificateAuthority? {
        service.authorities.first(where: { $0.id == id })
    }

    private static func restoredTrustPEM(_ authority: CertificateAuthority?) -> String {
        // CertificateMemoryTrustManager 内部按 PEM trim 后做 key；这里匹配 find 结果。
        return authority?.certificatePEM.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private static func iCheckEmpty(_ authorities: [CertificateAuthority], _ name: String) {
        check(name, authorities.isEmpty)
    }
}
