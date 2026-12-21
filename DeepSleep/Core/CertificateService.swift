//
//  CertificateService.swift
//  Deep Sleep
//
//  证书工具的服务层：自签 CA、签发叶子证书（电邮 / 文档 / 代码 / SSL）、
//  信任设置、自定义有效期与续期时间、自动续期、导出与备份、导入自签 CA。
//
//  私钥：Keychain（CertificateKeychainStore），不进 JSON 存档；测试注入内存实现。
//  信任：当前用户域直接写；系统级管理员域由带界面的应用进程直接调用 Security API，
//  系统弹出管理员授权；自动模式先尝试系统级，失败退回当前用户域并给出提示（界面显示信任范围与原因）。
//

import Foundation
import Combine

public enum CertificateFileImporter {

    public struct ImportedBundle {
        public var certificateInputs: [Data]
        public var privateKeyInputs: [Data]
        public var backupData: Data?
    }

    public static func split(_ blobs: [Data]) -> ImportedBundle {
        var certs: [Data] = []
        var keys: [Data] = []
        var backup: Data?

        for blob in blobs {
            let text = String(data: blob, encoding: .utf8) ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") && trimmed.contains(CertificateBackup.formatIdentifier) {
                backup = blob
                continue
            }
            let blocks = PEM.decode(text)
            if !blocks.isEmpty {
                for block in blocks {
                    switch block.label {
                    case "CERTIFICATE":
                        certs.append(Data(PEM.encode(block.der, label: "CERTIFICATE").utf8))
                    case "RSA PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY":
                        keys.append(Data(PEM.encode(block.der, label: block.label).utf8))
                    default:
                        break
                    }
                }
                continue
            }
            // 没有 PEM 头：可能是 DER 证书，或裸 DER 私钥。
            if let _ = try? X509CertificateEngine.normalizeCertificateInput(blob) {
                certs.append(blob)
            } else {
                keys.append(blob)
            }
        }
        return ImportedBundle(certificateInputs: certs, privateKeyInputs: keys, backupData: backup)
    }
}

@MainActor
public final class CertificateService: ObservableObject {

    public static let shared = CertificateService(
        engine: X509CertificateEngine(),
        keyStore: CertificateKeychainStore(),
        trust: CertificateTrustManager(),
        store: CertificatePersistence()
    )

    // MARK: 发布状态

    @Published public private(set) var authorities: [CertificateAuthority] = []
    @Published public private(set) var certificates: [ManagedCertificate] = []
    @Published public private(set) var trustStatuses: [UUID: CertificateTrustStatus] = [:]
    @Published public private(set) var isRunning = false
    @Published public private(set) var isBusy = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var lastTrustWarning: String?

    /// 运行日志出口，由应用层接到 SleepController；测试里不设置。
    public var onLog: ((String, Bool) -> Void)?
    /// 某张站点证书续期成功后的回调（参数是证书 ID）。
    /// 应用层用它让正在运行的 Web 服务重新拷贝证书文件，不然过期证书还会继续被使用。
    public var onCertificateRenewed: ((UUID) -> Void)?

    // MARK: 依赖

    private let engine: any CertificateEngineProtocol
    private let keyStore: any CertificateKeyStoring
    /// UI 频繁重算 CA 是否可签发，钥匙串查询结果按 id 缓存，删除 CA 或恢复备份时清掉。
    private var signingKeyAvailabilityCache: [UUID: Bool] = [:]
    private let trust: any CertificateTrustManaging
    private let store: any CertificateStoring
    private let now: @Sendable () -> Date
    private let sleeper: @Sendable (TimeInterval) async -> Void
    private let loopInterval: TimeInterval

    private var loaded = false
    private var loopTask: Task<Void, Never>?
    private var renewingIDs: Set<UUID> = []

    // MARK: 初始化

    public init(engine: any CertificateEngineProtocol = X509CertificateEngine(),
                keyStore: any CertificateKeyStoring = CertificateKeychainStore(),
                trust: any CertificateTrustManaging = CertificateTrustManager(),
                store: any CertificateStoring = CertificatePersistence(),
                now: @escaping @Sendable () -> Date = { Date() },
                sleeper: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
                    try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
                },
                loopInterval: TimeInterval = 300) {
        self.engine = engine
        self.keyStore = keyStore
        self.trust = trust
        self.store = store
        self.now = now
        self.sleeper = sleeper
        self.loopInterval = loopInterval
    }

    deinit {
        loopTask?.cancel()
    }

    // MARK: 加载与循环

    public func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        guard let archive = store.load() else {
            refreshTrustStatuses()
            return
        }
        authorities = archive.authorities
        certificates = archive.certificates
        refreshTrustStatuses()
    }

    public func start() {
        loadIfNeeded()
        guard loopTask == nil else { return }
        isRunning = true
        loopTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.runRenewalCheck()
                await self.sleeper(self.loopInterval)
            }
        }
    }

    public func stop() {
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
    }

    public func refreshTrustStatuses() {
        var statuses: [UUID: CertificateTrustStatus] = [:]
        for authority in authorities {
            statuses[authority.id] = mergedStatus(for: authority)
        }
        trustStatuses = statuses
    }

    public func trustStatus(for id: UUID) -> CertificateTrustStatus {
        guard let authority = authorities.first(where: { $0.id == id }) else {
            return trustStatuses[id] ?? .untrusted
        }
        return mergedStatus(for: authority)
    }

    /// 系统读数与「本工具写过的记录」取并集。
    ///
    /// 非 root 进程读不到系统级（admin）信任域，只看系统读数会把
    /// 已经写入系统信任的 CA 显示成「未信任」；反之，用户在系统设置里
    /// 手动移除后，工具自己的记录可能过期 —— 这时以系统读数为准，
    /// 两个来源都有信号时取并集。
    private func mergedStatus(for authority: CertificateAuthority) -> CertificateTrustStatus {
        let system = trust.status(for: authority.certificatePEM)
        return CertificateTrustStatus(
            userTrusted: system.userTrusted || authority.trustUserDomain,
            adminTrusted: system.adminTrusted || authority.trustAdminDomain
        )
    }

    /// 记下「本工具往哪个域写过这张 CA」。
    private func recordTrustWrite(authorityID: UUID, domain: CertificateTrustDomain, trusted: Bool) {
        guard let index = authorities.firstIndex(where: { $0.id == authorityID }) else { return }
        switch domain {
        case .user:  authorities[index].trustUserDomain = trusted
        case .admin: authorities[index].trustAdminDomain = trusted
        }
        _ = persist()
    }

    @discardableResult
    private func persist() -> Bool {
        let archive = CertificateArchive(savedAt: now(),
                                          authorities: authorities,
                                          certificates: certificates)
        let saved = store.save(archive)
        if !saved {
            let message = L10n.t("证书配置保存失败")
            if lastError != message {
                onLog?("证书中心：\(message)", true)
            }
            lastError = message
        }
        return saved
    }

    private func report(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        lastError = message
        onLog?("证书中心：\(message)", true)
    }

    private func finalName(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    // MARK: - CA 管理

    @discardableResult
    public func createAuthority(name: String,
                                subject rawSubject: CertificateSubject,
                                keyAlgorithm: CertificateKeyAlgorithm,
                                validityDays: Int,
                                renewBeforeDays: Int,
                                autoRenew: Bool,
                                trustScope: CertificateTrustScope = .automatic) async throws -> CertificateAuthority {
        loadIfNeeded()
        let subject = rawSubject.sanitized
        let issues = CertificateValidator.issues(subject: subject,
                                                  displayName: name,
                                                  validityDays: validityDays,
                                                  renewBeforeDays: renewBeforeDays,
                                                  autoRenew: autoRenew)
        guard issues.isEmpty else { throw CertificateError.validation(issues) }

        let nowDate = now()
        let material: IssuedCertificateMaterial
        do {
            material = try engine.generateAuthority(subject: subject,
                                                     algorithm: keyAlgorithm,
                                                     validityDays: validityDays,
                                                     now: nowDate)
        } catch {
            report(error)
            throw error
        }

        let record = CertificateAuthority(
            name: finalName(name, fallback: subject.displayName),
            subject: subject,
            keyAlgorithm: keyAlgorithm,
            validityDays: validityDays,
            renewBeforeDays: renewBeforeDays,
            autoRenew: autoRenew,
            certificatePEM: material.certificatePEM,
            serialHex: material.serialHex,
            subjectKeyIdentifierHex: material.subjectKeyIdentifierHex,
            createdAt: nowDate,
            notBefore: material.notBefore,
            notAfter: material.notAfter
        )
        do {
            try keyStore.saveKey(material.privateKeyPKCS1, id: record.id)
        } catch {
            report(error)
            throw error
        }
        authorities.append(record)
        guard persist() else {
            authorities.removeAll { $0.id == record.id }
            try? keyStore.deleteKey(id: record.id)
            throw CertificateError.persistenceFailed
        }
        lastTrustWarning = nil
        do {
            try await applyTrust(for: record, scope: trustScope)
        } catch {
            report(error)
            refreshTrustStatuses()
            throw error
        }
        lastError = nil
        return authorities.first(where: { $0.id == record.id }) ?? record
    }

    public func updateAuthoritySettings(id: UUID,
                                        name: String,
                                        validityDays: Int,
                                        renewBeforeDays: Int,
                                        autoRenew: Bool) throws -> CertificateAuthority {
        loadIfNeeded()
        guard let index = authorities.firstIndex(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("CA 证书"))
        }
        let existing = authorities[index]
        let issues = CertificateValidator.issues(subject: existing.subject,
                                                  displayName: name,
                                                  validityDays: validityDays,
                                                  renewBeforeDays: renewBeforeDays,
                                                  autoRenew: autoRenew)
        guard issues.isEmpty else { throw CertificateError.validation(issues) }
        var updated = existing
        updated.name = finalName(name, fallback: existing.subject.displayName)
        updated.validityDays = validityDays
        updated.renewBeforeDays = renewBeforeDays
        updated.autoRenew = autoRenew
        authorities[index] = updated
        guard persist() else { throw CertificateError.persistenceFailed }
        return updated
    }

    @discardableResult
    public func renewAuthority(id: UUID) async throws -> CertificateAuthority {
        loadIfNeeded()
        guard let index = authorities.firstIndex(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("CA 证书"))
        }
        guard renewingIDs.insert(id).inserted else {
            throw CertificateError.cryptoFailed(L10n.t("正在续期，请稍候"))
        }
        defer { renewingIDs.remove(id) }

        let old = authorities[index]
        guard let privateKey = keyStore.loadKey(id: id) else {
            let error = CertificateError.missingPrivateKey(old.displayName)
            report(error)
            throw error
        }
        let previousStatus = trust.status(for: old.certificatePEM)
        let nowDate = now()
        let material: IssuedCertificateMaterial
        do {
            material = try engine.renewAuthority(authority: old,
                                                  privateKeyPKCS1: privateKey,
                                                  validityDays: old.validityDays,
                                                  now: nowDate)
        } catch {
            markAuthorityError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        let updated = old.renewed(certificatePEM: material.certificatePEM,
                                  serialHex: material.serialHex,
                                  subjectKeyIdentifierHex: material.subjectKeyIdentifierHex,
                                  notBefore: material.notBefore,
                                  notAfter: material.notAfter,
                                  at: nowDate)
        authorities[index] = updated
        guard persist() else { throw CertificateError.persistenceFailed }

        // 原来信任这张 CA 的，换成新证书后要重新写入信任设置。
        if previousStatus.isTrusted {
            var trustError: String?
            if previousStatus.adminTrusted {
                do {
                    try await trust.add(certificatePEM: updated.certificatePEM, domain: .admin)
                } catch {
                    trustError = error.localizedDescription
                    do {
                        try await trust.add(certificatePEM: updated.certificatePEM, domain: .user)
                        lastTrustWarning = L10n.f("系统级信任未生效，已加入当前用户信任：{0}",
                                                  error.localizedDescription)
                    } catch {
                        let combined = "\(trustError ?? ""); \(error.localizedDescription)"
                        markAuthorityError(id: id, message: L10n.f("续期后更新信任失败：{0}", combined))
                        refreshTrustStatuses()
                        let trustFailure = CertificateError.trustFailed(combined)
                        report(trustFailure)
                        throw trustFailure
                    }
                }
            } else if previousStatus.userTrusted {
                do {
                    try await trust.add(certificatePEM: updated.certificatePEM, domain: .user)
                } catch {
                    markAuthorityError(id: id, message: L10n.f("续期后更新信任失败：{0}", error.localizedDescription))
                    refreshTrustStatuses()
                    report(error)
                    throw CertificateError.trustFailed(error.localizedDescription)
                }
            }
            if let trustError, !trustError.isEmpty {
                lastTrustWarning = L10n.f("系统级信任未生效，已加入当前用户信任：{0}", trustError)
            }
        }
        refreshTrustStatuses()
        lastError = nil
        let renewedAuthority = authorities.first(where: { $0.id == id }) ?? updated
        onLog?("证书中心：CA \(renewedAuthority.displayName) 已续期", false)
        return renewedAuthority
    }

    public func deleteAuthority(id: UUID) async {
        loadIfNeeded()
        guard let index = authorities.firstIndex(where: { $0.id == id }) else { return }
        let authority = authorities[index]
        let childIDs = certificates.filter { $0.caID == id }.map(\.id)
        let status = trust.status(for: authority.certificatePEM)
        var trustProblems: [String] = []
        if status.userTrusted {
            do { try await trust.remove(certificatePEM: authority.certificatePEM, domain: .user) }
            catch { trustProblems.append(error.localizedDescription) }
        }
        if status.adminTrusted {
            do { try await trust.remove(certificatePEM: authority.certificatePEM, domain: .admin) }
            catch { trustProblems.append(error.localizedDescription) }
        }
        authorities.remove(at: index)
        certificates.removeAll { $0.caID == id }
        signingKeyAvailabilityCache.removeValue(forKey: id)
        do {
            try keyStore.deleteKey(id: id)
            for childID in childIDs { try keyStore.deleteKey(id: childID) }
        } catch {
            trustProblems.append(error.localizedDescription)
        }
        guard persist() else {
            lastError = L10n.t("证书配置保存失败")
            return
        }
        refreshTrustStatuses()
        if trustProblems.isEmpty {
            lastError = nil
        } else {
            let warning = L10n.f("已删除记录，但有清理项失败：{0}", trustProblems.joined(separator: "；"))
            lastError = warning
        }
    }

    // MARK: - 签发证书

    /// 这张 CA 现在能不能用来签发新证书；返回 nil 表示可以，否则是原因。
    /// 判据：在有效期内（未过期、已生效）且钥匙串里还有它的私钥。
    public func signingUnavailableReason(for authority: CertificateAuthority, at date: Date? = nil) -> String? {
        let nowDate = date ?? now()
        if authority.notAfter <= nowDate {
            return L10n.t("签发证书的 CA 已过期，请先续期 CA")
        }
        if authority.notBefore > nowDate {
            return L10n.t("签发证书的 CA 尚未生效")
        }
        if !signingKeyAvailable(id: authority.id) {
            return L10n.t("找不到 CA 的私钥，无法签发")
        }
        return nil
    }

    private func signingKeyAvailable(id: UUID) -> Bool {
        if let cached = signingKeyAvailabilityCache[id] { return cached }
        let available = keyStore.loadKey(id: id) != nil
        signingKeyAvailabilityCache[id] = available
        return available
    }

    public func isSigningAvailable(_ authority: CertificateAuthority, at date: Date? = nil) -> Bool {
        signingUnavailableReason(for: authority, at: date) == nil
    }

    @discardableResult
    public func issueCertificate(caID: UUID,
                                 name: String,
                                 purpose: CertificatePurpose,
                                 subject rawSubject: CertificateSubject,
                                 sanDNS rawDNS: [String],
                                 sanIP rawIP: [String],
                                 sanEmails rawEmails: [String],
                                 validityDays: Int,
                                 renewBeforeDays: Int,
                                 autoRenew: Bool) async throws -> ManagedCertificate {
        loadIfNeeded()
        guard let authority = authorities.first(where: { $0.id == caID }) else {
            let error = CertificateError.notFound(L10n.t("CA 证书"))
            report(error)
            throw error
        }
        let subject = rawSubject.sanitized
        let dns = purpose == .tlsServer
            ? CertificateValidator.normalizedList(rawDNS).map { $0.lowercased() }
            : []
        let ips = purpose == .tlsServer ? CertificateValidator.normalizedList(rawIP) : []
        var emails = purpose == .email
            ? CertificateValidator.normalizedList(rawEmails).map { $0.lowercased() }
            : []
        if purpose == .email, !subject.emailAddress.isEmpty,
           !emails.contains(where: { $0 == subject.emailAddress.lowercased() }) {
            emails.append(subject.emailAddress.lowercased())
        }
        let nowDate = now()
        let issues = CertificateValidator.issues(forCertificatePurpose: purpose,
                                                  subject: subject,
                                                  displayName: name,
                                                  sanDNS: dns,
                                                  sanIP: ips,
                                                  sanEmails: emails,
                                                  validityDays: validityDays,
                                                  renewBeforeDays: renewBeforeDays,
                                                  autoRenew: autoRenew,
                                                  issuer: authority,
                                                  now: nowDate)
        guard issues.isEmpty else {
            let error = CertificateError.validation(issues)
            report(error)
            throw error
        }
        guard let caKey = keyStore.loadKey(id: authority.id) else {
            let error = CertificateError.missingPrivateKey(authority.displayName)
            report(error)
            throw error
        }
        let material: IssuedCertificateMaterial
        do {
            material = try engine.issueCertificate(authority: authority,
                                                    authorityPrivateKeyPKCS1: caKey,
                                                    subject: subject,
                                                    purpose: purpose,
                                                    sanDNS: dns,
                                                    sanIP: ips,
                                                    sanEmails: emails,
                                                    validityDays: validityDays,
                                                    now: nowDate)
        } catch {
            report(error)
            throw error
        }
        let record = ManagedCertificate(
            caID: caID,
            name: finalName(name, fallback: subject.displayName),
            purpose: purpose,
            subject: subject,
            sanDNS: dns,
            sanIP: ips,
            sanEmails: emails,
            validityDays: validityDays,
            renewBeforeDays: renewBeforeDays,
            autoRenew: autoRenew,
            certificatePEM: material.certificatePEM,
            serialHex: material.serialHex,
            subjectKeyIdentifierHex: material.subjectKeyIdentifierHex,
            createdAt: nowDate,
            notBefore: material.notBefore,
            notAfter: material.notAfter
        )
        do {
            try keyStore.saveKey(material.privateKeyPKCS1, id: record.id)
        } catch {
            report(error)
            throw error
        }
        certificates.append(record)
        guard persist() else {
            certificates.removeAll { $0.id == record.id }
            try? keyStore.deleteKey(id: record.id)
            throw CertificateError.persistenceFailed
        }
        lastError = nil
        return certificates.first(where: { $0.id == record.id }) ?? record
    }

    public func updateCertificateSettings(id: UUID,
                                          name: String,
                                          validityDays: Int,
                                          renewBeforeDays: Int,
                                          autoRenew: Bool) throws -> ManagedCertificate {
        loadIfNeeded()
        guard let index = certificates.firstIndex(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("证书"))
        }
        let existing = certificates[index]
        let issuer = authorities.first(where: { $0.id == existing.caID })
        let issues = CertificateValidator.issues(forCertificatePurpose: existing.purpose,
                                                  subject: existing.subject,
                                                  displayName: name,
                                                  sanDNS: existing.sanDNS,
                                                  sanIP: existing.sanIP,
                                                  sanEmails: existing.sanEmails,
                                                  validityDays: validityDays,
                                                  renewBeforeDays: renewBeforeDays,
                                                  autoRenew: autoRenew,
                                                  issuer: issuer,
                                                  now: now())
        guard issues.isEmpty else { throw CertificateError.validation(issues) }
        var updated = existing
        updated.name = finalName(name, fallback: existing.subject.displayName)
        updated.validityDays = validityDays
        updated.renewBeforeDays = renewBeforeDays
        updated.autoRenew = autoRenew
        certificates[index] = updated
        guard persist() else { throw CertificateError.persistenceFailed }
        return updated
    }

    @discardableResult
    public func renewCertificate(id: UUID) async throws -> ManagedCertificate {
        loadIfNeeded()
        guard let index = certificates.firstIndex(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("证书"))
        }
        guard renewingIDs.insert(id).inserted else {
            throw CertificateError.cryptoFailed(L10n.t("正在续期，请稍候"))
        }
        defer { renewingIDs.remove(id) }

        let old = certificates[index]
        guard let caIndex = authorities.firstIndex(where: { $0.id == old.caID }) else {
            let error = CertificateError.notFound(L10n.t("CA 证书"))
            markCertificateError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        let authority = authorities[caIndex]
        let nowDate = now()
        let remainingSeconds = authority.notAfter.timeIntervalSince(nowDate)
        guard remainingSeconds > 0 else {
            let error = CertificateError.authorityExpired
            markCertificateError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        let remainingDays = Int(floor(remainingSeconds / 86_400))
        guard remainingDays >= 1 else {
            let error = CertificateError.authorityExpiresTooSoon(remainingDays: remainingDays)
            markCertificateError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        guard let caKey = keyStore.loadKey(id: authority.id) else {
            let error = CertificateError.missingPrivateKey(authority.displayName)
            markCertificateError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        let effectiveDays = min(old.validityDays, remainingDays)
        let material: IssuedCertificateMaterial
        do {
            material = try engine.issueCertificate(authority: authority,
                                                    authorityPrivateKeyPKCS1: caKey,
                                                    subject: old.subject,
                                                    purpose: old.purpose,
                                                    sanDNS: old.sanDNS,
                                                    sanIP: old.sanIP,
                                                    sanEmails: old.sanEmails,
                                                    validityDays: effectiveDays,
                                                    now: nowDate)
        } catch {
            markCertificateError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        do {
            try keyStore.saveKey(material.privateKeyPKCS1, id: id)
        } catch {
            markCertificateError(id: id, message: error.localizedDescription)
            report(error)
            throw error
        }
        let updated = old.renewed(certificatePEM: material.certificatePEM,
                                  serialHex: material.serialHex,
                                  subjectKeyIdentifierHex: material.subjectKeyIdentifierHex,
                                  notBefore: material.notBefore,
                                  notAfter: material.notAfter,
                                  at: nowDate)
        certificates[index] = updated
        guard persist() else { throw CertificateError.persistenceFailed }
        lastError = nil
        onLog?("证书中心：证书 \(updated.displayName) 已续期", false)
        // 让正在运行的 Web 服务把新证书拷过去并重启，否则它会继续用旧证书。
        onCertificateRenewed?(id)
        return updated
    }

    public func deleteCertificate(id: UUID) throws {
        loadIfNeeded()
        guard let index = certificates.firstIndex(where: { $0.id == id }) else { return }
        certificates.remove(at: index)
        do {
            try keyStore.deleteKey(id: id)
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        guard persist() else { throw CertificateError.persistenceFailed }
    }

    // MARK: - 自动续期

    /// 检查并续期所有到期的自动续期项。可由定时循环调用，也供测试直接调用。
    @discardableResult
    public func runRenewalCheck() async -> Int {
        loadIfNeeded()
        let nowDate = now()
        var renewed = 0

        let dueAuthorities = authorities.filter { authority in
            guard authority.autoRenew else { return false }
            return authority.notAfter.timeIntervalSince(nowDate) <= Double(authority.renewBeforeDays) * 86_400
        }
        for authority in dueAuthorities {
            if Task.isCancelled { break }
            do {
                _ = try await renewAuthority(id: authority.id)
                renewed += 1
            } catch {
                markAuthorityError(id: authority.id, message: error.localizedDescription)
                report(error)
            }
        }

        let dueCertificates = certificates.filter { certificate in
            guard certificate.autoRenew else { return false }
            return certificate.notAfter.timeIntervalSince(nowDate) <= Double(certificate.renewBeforeDays) * 86_400
        }
        for certificate in dueCertificates {
            if Task.isCancelled { break }
            do {
                _ = try await renewCertificate(id: certificate.id)
                renewed += 1
            } catch {
                markCertificateError(id: certificate.id, message: error.localizedDescription)
                report(error)
            }
        }
        return renewed
    }

    // MARK: - 信任

    @discardableResult
    public func addTrust(id: UUID, domain: CertificateTrustDomain) async throws -> CertificateTrustStatus {
        loadIfNeeded()
        guard let index = authorities.firstIndex(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("CA 证书"))
        }
        let authority = authorities[index]
        do {
            try await trust.add(certificatePEM: authority.certificatePEM, domain: domain)
        } catch {
            report(error)
            refreshTrustStatuses()
            throw error
        }
        recordTrustWrite(authorityID: id, domain: domain, trusted: true)
        let status = mergedStatus(for: authorities[index])
        trustStatuses[id] = status
        authorities[index].lastError = nil
        _ = persist()
        lastError = nil
        if domain == .admin && status.adminTrusted { lastTrustWarning = nil }
        return status
    }

    @discardableResult
    public func removeTrust(id: UUID, domain: CertificateTrustDomain) async throws -> CertificateTrustStatus {
        loadIfNeeded()
        guard let index = authorities.firstIndex(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("CA 证书"))
        }
        let authority = authorities[index]
        do {
            try await trust.remove(certificatePEM: authority.certificatePEM, domain: domain)
        } catch {
            report(error)
            refreshTrustStatuses()
            throw error
        }
        recordTrustWrite(authorityID: id, domain: domain, trusted: false)
        let status = mergedStatus(for: authorities[index])
        trustStatuses[id] = status
        _ = persist()
        return status
    }

    private func applyTrust(for authority: CertificateAuthority,
                            scope: CertificateTrustScope) async throws {
        defer { trustStatuses[authority.id] = trust.status(for: authority.certificatePEM) }
        switch scope {
        case .userOnly:
            try await trust.add(certificatePEM: authority.certificatePEM, domain: .user)
            recordTrustWrite(authorityID: authority.id, domain: .user, trusted: true)
            lastTrustWarning = nil
        case .systemOnly:
            try await trust.add(certificatePEM: authority.certificatePEM, domain: .admin)
            recordTrustWrite(authorityID: authority.id, domain: .admin, trusted: true)
            lastTrustWarning = nil
        case .automatic:
            do {
                try await trust.add(certificatePEM: authority.certificatePEM, domain: .admin)
                recordTrustWrite(authorityID: authority.id, domain: .admin, trusted: true)
                lastTrustWarning = nil
            } catch {
                let adminFailure = error.localizedDescription
                do {
                    try await trust.add(certificatePEM: authority.certificatePEM, domain: .user)
                    recordTrustWrite(authorityID: authority.id, domain: .user, trusted: true)
                    lastTrustWarning = L10n.f("系统级信任未生效，已加入当前用户信任：{0}", adminFailure)
                } catch {
                    let combined = "\(adminFailure)；\(error.localizedDescription)"
                    throw CertificateError.trustFailed(combined)
                }
            }
        }
    }

    // MARK: - 导出

    /// 导出一个 ZIP 压缩包：私钥、CA 证书，以及（签发证书时）证书本身。
    /// CA 导出只有私钥与 ca.pem，不再单独放一份重复的证书。
    public func exportAuthorityZip(id: UUID) throws -> Data {
        loadIfNeeded()
        guard let authority = authorities.first(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("CA 证书"))
        }
        guard let key = keyStore.loadKey(id: id) else {
            throw CertificateError.missingPrivateKey(authority.displayName)
        }
        return CertificateZipWriter.archive(entries: [
            (name: "private-key.pem", data: Data(CertificateKeyTools.pkcs8PEM(fromPKCS1: key).utf8)),
            (name: "ca.pem", data: Data(authority.certificatePEM.utf8)),
        ])
    }

    /// 签发证书导出：私钥、签发它的 CA 证书、证书本体。
    public func exportCertificateZip(id: UUID) throws -> Data {
        loadIfNeeded()
        guard let certificate = certificates.first(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("证书"))
        }
        guard let key = keyStore.loadKey(id: id) else {
            throw CertificateError.missingPrivateKey(certificate.displayName)
        }
        guard let authority = authorities.first(where: { $0.id == certificate.caID }) else {
            throw CertificateError.exportFailed(L10n.t("找不到签发该证书的 CA"))
        }
        return CertificateZipWriter.archive(entries: [
            (name: "private-key.pem", data: Data(CertificateKeyTools.pkcs8PEM(fromPKCS1: key).utf8)),
            (name: "ca.pem", data: Data(authority.certificatePEM.utf8)),
            (name: "cert.pem", data: Data(certificate.certificatePEM.utf8)),
        ])
    }

    public func exportAuthorityPEM(id: UUID, includePrivateKey: Bool) throws -> String {
        loadIfNeeded()
        guard let authority = authorities.first(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("CA 证书"))
        }
        guard includePrivateKey else { return authority.certificatePEM }
        guard let key = keyStore.loadKey(id: id) else {
            throw CertificateError.missingPrivateKey(authority.displayName)
        }
        return authority.certificatePEM + "\n" + CertificateKeyTools.pkcs8PEM(fromPKCS1: key)
    }

    public func exportCertificatePEM(id: UUID, includePrivateKey: Bool) throws -> String {
        loadIfNeeded()
        guard let certificate = certificates.first(where: { $0.id == id }) else {
            throw CertificateError.notFound(L10n.t("证书"))
        }
        guard includePrivateKey else { return certificate.certificatePEM }
        guard let key = keyStore.loadKey(id: id) else {
            throw CertificateError.missingPrivateKey(certificate.displayName)
        }
        return certificate.certificatePEM + "\n" + CertificateKeyTools.pkcs8PEM(fromPKCS1: key)
    }

    /// 备份文件包含所有 CA、证书、私钥（PEM）。**含未加密私钥**，界面保存时要提醒。
    public func exportBackup() throws -> Data {
        loadIfNeeded()
        var backupAuthorities: [CertificateAuthorityBackup] = []
        for authority in authorities {
            guard let key = keyStore.loadKey(id: authority.id) else {
                throw CertificateError.exportFailed(L10n.f("找不到「{0}」的私钥", authority.displayName))
            }
            backupAuthorities.append(
                CertificateAuthorityBackup(authority: authority,
                                           privateKeyPEM: CertificateKeyTools.pkcs8PEM(fromPKCS1: key))
            )
        }
        var backupCertificates: [ManagedCertificateBackup] = []
        for certificate in certificates {
            guard let key = keyStore.loadKey(id: certificate.id) else {
                throw CertificateError.exportFailed(L10n.f("找不到「{0}」的私钥", certificate.displayName))
            }
            backupCertificates.append(
                ManagedCertificateBackup(certificate: certificate,
                                         privateKeyPEM: CertificateKeyTools.pkcs8PEM(fromPKCS1: key))
            )
        }
        let backup = CertificateBackup(exportedAt: now(),
                                       authorities: backupAuthorities,
                                       certificates: backupCertificates)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            return try encoder.encode(backup)
        } catch {
            throw CertificateError.exportFailed(error.localizedDescription)
        }
    }

    // MARK: - 导入

    @discardableResult
    public func importAuthority(certificateData: Data,
                                privateKeyData: Data,
                                name: String? = nil) async throws -> CertificateAuthority {
        loadIfNeeded()
        let inspected: ImportedAuthorityMaterial
        do {
            inspected = try engine.inspectAuthority(certificateData: certificateData,
                                                     privateKeyData: privateKeyData)
        } catch {
            report(error)
            throw error
        }
        if authorities.contains(where: { $0.serialHex == inspected.serialHex
            && $0.subjectKeyIdentifierHex == inspected.subjectKeyIdentifierHex }) {
            let error = CertificateError.importFailed(L10n.t("这张 CA 证书已经导入过"))
            report(error)
            throw error
        }
        let nowDate = now()
        let originalDays = max(1, Int((inspected.notAfter.timeIntervalSince(inspected.notBefore) / 86_400).rounded()))
        let record = CertificateAuthority(
            name: finalName(name ?? "", fallback: inspected.subject.displayName),
            subject: inspected.subject,
            keyAlgorithm: inspected.keyAlgorithm,
            validityDays: min(max(originalDays, 1), CertificateValidator.maxValidityDays),
            renewBeforeDays: 30,
            autoRenew: false,
            certificatePEM: inspected.certificatePEM,
            serialHex: inspected.serialHex,
            subjectKeyIdentifierHex: inspected.subjectKeyIdentifierHex,
            createdAt: nowDate,
            notBefore: inspected.notBefore,
            notAfter: inspected.notAfter,
            isImported: true
        )
        do {
            try keyStore.saveKey(inspected.privateKeyPKCS1, id: record.id)
        } catch {
            report(error)
            throw error
        }
        authorities.append(record)
        guard persist() else {
            authorities.removeAll { $0.id == record.id }
            try? keyStore.deleteKey(id: record.id)
            throw CertificateError.persistenceFailed
        }
        refreshTrustStatuses()
        lastError = nil
        return record
    }

    /// 导入界面选择的若干文件：完整备份，或证书 + 私钥（可分别选择，也可放同一个 PEM）。
    public func importFiles(_ blobs: [Data]) async throws -> String {
        loadIfNeeded()
        let bundle = CertificateFileImporter.split(blobs)
        if let backupData = bundle.backupData {
            let count = try importBackup(data: backupData)
            return L10n.f("已从备份恢复 {0} 个 CA 与证书", count)
        }
        guard !bundle.certificateInputs.isEmpty else {
            let error = CertificateError.importFailed(L10n.t("没有找到证书文件，请选择 PEM 或 DER 证书"))
            report(error)
            throw error
        }
        guard !bundle.privateKeyInputs.isEmpty else {
            let error = CertificateError.importFailed(L10n.t("还需要选择对应的私钥文件（PEM）"))
            report(error)
            throw error
        }
        var lastFailure: Error?
        for certInput in bundle.certificateInputs {
            for keyInput in bundle.privateKeyInputs {
                do {
                    let imported = try await importAuthority(certificateData: certInput,
                                                             privateKeyData: keyInput)
                    return L10n.f("已导入 CA「{0}」", imported.displayName)
                } catch {
                    lastFailure = error
                }
            }
        }
        let message = lastFailure?.localizedDescription ?? L10n.t("证书与私钥不匹配，或不是自签 CA 证书")
        let error = CertificateError.importFailed(message)
        report(error)
        throw error
    }

    @discardableResult
    public func importBackup(data: Data) throws -> Int {
        loadIfNeeded()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup: CertificateBackup
        do {
            backup = try decoder.decode(CertificateBackup.self, from: data)
        } catch {
            let wrapped = CertificateError.importFailed(L10n.f("备份文件格式不正确：{0}", error.localizedDescription))
            report(wrapped)
            throw wrapped
        }
        guard backup.format == CertificateBackup.formatIdentifier else {
            let error = CertificateError.importFailed(L10n.t("不是 Deep Sleep 证书备份文件"))
            report(error)
            throw error
        }
        // 先验证全部私钥再写，避免导到一半留下缺钥匙的记录。
        var stagedAuthorities: [(CertificateAuthority, Data)] = []
        var stagedCerts: [(ManagedCertificate, Data)] = []
        do {
            for item in backup.authorities {
                guard !authorities.contains(where: { $0.id == item.authority.id }) else { continue }
                let keyData = try engine.normalizePrivateKey(Data(item.privateKeyPEM.utf8)).pkcs1
                // 备份里的信任记录只是「当初写过」的历史事实：恢复并不等于
                // 重新写入信任设置，所以恢复出来的 CA 一律按「未信任」处理，
                // 由用户在界面里重新加入信任。
                var authority = item.authority
                authority.trustUserDomain = false
                authority.trustAdminDomain = false
                stagedAuthorities.append((authority, keyData))
            }
            for item in backup.certificates {
                guard !certificates.contains(where: { $0.id == item.certificate.id }) else { continue }
                let keyData = try engine.normalizePrivateKey(Data(item.privateKeyPEM.utf8)).pkcs1
                stagedCerts.append((item.certificate, keyData))
            }
        } catch {
            let wrapped = CertificateError.importFailed(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
            report(wrapped)
            throw wrapped
        }
        var savedIDs: [UUID] = []
        do {
            for (record, keyData) in stagedAuthorities {
                try keyStore.saveKey(keyData, id: record.id)
                signingKeyAvailabilityCache[record.id] = true
                savedIDs.append(record.id)
                authorities.append(record)
            }
            for (record, keyData) in stagedCerts {
                try keyStore.saveKey(keyData, id: record.id)
                signingKeyAvailabilityCache[record.id] = true
                savedIDs.append(record.id)
                certificates.append(record)
            }
        } catch {
            for id in savedIDs {
                try? keyStore.deleteKey(id: id)
                signingKeyAvailabilityCache.removeValue(forKey: id)
            }
            authorities.removeAll { savedIDs.contains($0.id) }
            certificates.removeAll { savedIDs.contains($0.id) }
            report(error)
            throw error
        }
        guard persist() else { throw CertificateError.persistenceFailed }
        refreshTrustStatuses()
        lastError = nil
        return stagedAuthorities.count + stagedCerts.count
    }

    // MARK: - 错误记录

    private func markAuthorityError(id: UUID, message: String) {
        guard let index = authorities.firstIndex(where: { $0.id == id }) else { return }
        authorities[index].lastError = message
        _ = persist()
    }

    private func markCertificateError(id: UUID, message: String) {
        guard let index = certificates.firstIndex(where: { $0.id == id }) else { return }
        certificates[index].lastError = message
        _ = persist()
    }

    public func clearLastError() {
        lastError = nil
        lastTrustWarning = nil
    }
}

/// 极简 ZIP 打包器（store 不压缩，UTF-8 文件名，0600 权限）。
/// 只用于证书导出，避免为一个小压缩包引入外部命令或第三方依赖。
enum CertificateZipWriter {
    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) == 1 ? (0xedb88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xffff_ffff
        for byte in data {
            crc = crcTable[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
        }
        return crc ^ 0xffff_ffff
    }

    private static func append16(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
    }

    private static func append32(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 24) & 0xff))
    }

    static func archive(entries: [(name: String, data: Data)]) -> Data {
        let dosTime: UInt16 = 0
        let dosDate: UInt16 = 0x0021 // 1980-01-01，固定时间戳便于排版
        let flags: UInt16 = 0x0800 // UTF-8 文件名
        var output = Data()
        var central = Data()
        var offsets: [Int] = []

        for entry in entries {
            let nameBytes = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            offsets.append(output.count)

            append32(&output, 0x0403_4b50)
            append16(&output, 20)
            append16(&output, flags)
            append16(&output, 0)
            append16(&output, dosTime)
            append16(&output, dosDate)
            append32(&output, crc)
            append32(&output, size)
            append32(&output, size)
            append16(&output, UInt16(nameBytes.count))
            append16(&output, 0)
            output.append(nameBytes)
            output.append(entry.data)

            append32(&central, 0x0201_4b50)
            append16(&central, 0x0314) // 3.0，Unix
            append16(&central, 20)
            append16(&central, flags)
            append16(&central, 0)
            append16(&central, dosTime)
            append16(&central, dosDate)
            append32(&central, crc)
            append32(&central, size)
            append32(&central, size)
            append16(&central, UInt16(nameBytes.count))
            append16(&central, 0)
            append16(&central, 0)
            append16(&central, 0)
            append16(&central, 0)
            append32(&central, UInt32(0o100600) << 16)
            append32(&central, UInt32(offsets[offsets.count - 1]))
            central.append(nameBytes)
        }

        let centralOffset = UInt32(output.count)
        let centralSize = UInt32(central.count)
        output.append(central)
        append32(&output, 0x0605_4b50)
        append16(&output, 0)
        append16(&output, 0)
        append16(&output, UInt16(entries.count))
        append16(&output, UInt16(entries.count))
        append32(&output, centralSize)
        append32(&output, centralOffset)
        append16(&output, 0)
        return output
    }
}
