//
//  ControlCertificateHandlers.swift
//  Deep Sleep
//
//  控制接口：证书中心、签名管理、TrustMe。
//  对应界面：证书中心 / 签名管理 / TrustMe。
//

import Foundation

extension ControlRouter {

    func registerCertificateHandlers() {

        // MARK: 证书中心

        register("certificates_list") { _ in
            let service = CertificateService.shared
            service.loadIfNeeded()
            return .object([
                "authorities": .array(service.authorities.map { ControlJSON.encode($0) }),
                "certificates": .array(service.certificates.map { ControlJSON.encode($0) }),
                "trust_statuses": .object(service.trustStatuses.reduce(into: [String: JSONValue]()) { result, pair in
                    result[pair.key.uuidString] = .object([
                        "user_trusted": .bool(pair.value.userTrusted),
                        "admin_trusted": .bool(pair.value.adminTrusted)
                    ])
                }),
                "is_busy": .bool(service.isBusy),
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "last_trust_warning": service.lastTrustWarning.map { .string($0) } ?? .null
            ])
        }

        register("certificate_create_authority") { params in
            let name = try params.reqString("name")
            let commonName = params.optString("common_name") ?? name
            let subject = CertificateSubject(
                commonName: commonName,
                organization: params.optString("organization") ?? "Deep Sleep",
                organizationalUnit: params.optString("organizational_unit") ?? "Certificates",
                country: params.optString("country") ?? "CN",
                emailAddress: params.optString("email") ?? "")
            let keyAlgorithm = try controlKeyAlgorithm(params.optString("key_algorithm") ?? CertificateKeyAlgorithm.rsa2048.rawValue)
            let trustScope = try controlTrustScope(params.optString("trust_scope") ?? CertificateTrustScope.automatic.rawValue)
            do {
                let authority = try await CertificateService.shared.createAuthority(
                    name: name,
                    subject: subject,
                    keyAlgorithm: keyAlgorithm,
                    validityDays: params.optInt("validity_days") ?? 3650,
                    renewBeforeDays: params.optInt("renew_before_days") ?? 30,
                    autoRenew: params.boolValue("auto_renew", default: true),
                    trustScope: trustScope)
                return ControlJSON.encode(authority)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_issue") { params in
            guard let caID = UUID(uuidString: try params.reqString("ca_id")) else {
                throw ControlError.invalidParams("ca_id 不是合法的 UUID")
            }
            let name = try params.reqString("name")
            let purposeRaw = params.optString("purpose") ?? CertificatePurpose.tlsServer.rawValue
            guard let purpose = CertificatePurpose(rawValue: purposeRaw) else {
                throw ControlError.invalidParams("purpose 只能是 \(CertificatePurpose.allCases.map(\.rawValue).joined(separator: " / "))")
            }
            let subject = CertificateSubject(
                commonName: params.optString("common_name") ?? name,
                organization: params.optString("organization") ?? "Deep Sleep",
                organizationalUnit: params.optString("organizational_unit") ?? "",
                country: params.optString("country") ?? "CN",
                emailAddress: params.optString("email") ?? "")
            do {
                let certificate = try await CertificateService.shared.issueCertificate(
                    caID: caID,
                    name: name,
                    purpose: purpose,
                    subject: subject,
                    sanDNS: params.optStringArray("san_dns") ?? [],
                    sanIP: params.optStringArray("san_ip") ?? [],
                    sanEmails: params.optStringArray("san_emails") ?? [],
                    validityDays: params.optInt("validity_days") ?? 825,
                    renewBeforeDays: params.optInt("renew_before_days") ?? 30,
                    autoRenew: params.boolValue("auto_renew", default: true))
                return ControlJSON.encode(certificate)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_update_authority") { params in
            let id = try controlUUID(params, key: "id")
            let service = CertificateService.shared
            guard let existing = service.authorities.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到 CA \(id.uuidString)")
            }
            do {
                let authority = try service.updateAuthoritySettings(
                    id: id,
                    name: params.optString("name") ?? existing.name,
                    validityDays: params.optInt("validity_days") ?? existing.validityDays,
                    renewBeforeDays: params.optInt("renew_before_days") ?? existing.renewBeforeDays,
                    autoRenew: params["auto_renew"]?.boolValue ?? existing.autoRenew)
                return ControlJSON.encode(authority)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_update") { params in
            let id = try controlUUID(params, key: "id")
            let service = CertificateService.shared
            guard let existing = service.certificates.first(where: { $0.id == id }) else {
                throw ControlError.failed("找不到证书 \(id.uuidString)")
            }
            do {
                let certificate = try service.updateCertificateSettings(
                    id: id,
                    name: params.optString("name") ?? existing.name,
                    validityDays: params.optInt("validity_days") ?? existing.validityDays,
                    renewBeforeDays: params.optInt("renew_before_days") ?? existing.renewBeforeDays,
                    autoRenew: params["auto_renew"]?.boolValue ?? existing.autoRenew)
                return ControlJSON.encode(certificate)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_renew_authority") { params in
            let id = try controlUUID(params, key: "id")
            do {
                let authority = try await CertificateService.shared.renewAuthority(id: id)
                return ControlJSON.encode(authority)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_renew") { params in
            let id = try controlUUID(params, key: "id")
            do {
                let certificate = try await CertificateService.shared.renewCertificate(id: id)
                return ControlJSON.encode(certificate)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_delete_authority") { params in
            let id = try controlUUID(params, key: "id")
            await CertificateService.shared.deleteAuthority(id: id)
            return .object(["deleted": .string(id.uuidString)])
        }

        register("certificate_delete") { params in
            let id = try controlUUID(params, key: "id")
            do {
                try CertificateService.shared.deleteCertificate(id: id)
                return .object(["deleted": .string(id.uuidString)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_add_trust") { params in
            let id = try controlUUID(params, key: "id")
            let domain = try controlTrustDomain(try params.reqString("domain"))
            do {
                let status = try await CertificateService.shared.addTrust(id: id, domain: domain)
                return .object([
                    "user_trusted": .bool(status.userTrusted),
                    "admin_trusted": .bool(status.adminTrusted)
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_remove_trust") { params in
            let id = try controlUUID(params, key: "id")
            let domain = try controlTrustDomain(try params.reqString("domain"))
            do {
                let status = try await CertificateService.shared.removeTrust(id: id, domain: domain)
                return .object([
                    "user_trusted": .bool(status.userTrusted),
                    "admin_trusted": .bool(status.adminTrusted)
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_export") { params in
            let kind = try params.reqString("kind")
            let path = (try params.reqString("path") as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: path)
            do {
                let data: Data
                switch kind {
                case "authority":
                    guard let id = UUID(uuidString: try params.reqString("id")) else {
                        throw ControlError.invalidParams("id 不是合法的 UUID")
                    }
                    data = try CertificateService.shared.exportAuthorityZip(id: id)
                case "certificate":
                    guard let id = UUID(uuidString: try params.reqString("id")) else {
                        throw ControlError.invalidParams("id 不是合法的 UUID")
                    }
                    data = try CertificateService.shared.exportCertificateZip(id: id)
                case "backup":
                    data = try CertificateService.shared.exportBackup()
                default:
                    throw ControlError.invalidParams("kind 只能是 authority / certificate / backup")
                }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                return .object(["path": .string(url.path), "size_bytes": .number(Double(data.count))])
            } catch let error as ControlError {
                throw error
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_export_pem") { params in
            let kind = try params.reqString("kind")
            let id = try controlUUID(params, key: "id")
            let includePrivateKey = params.boolValue("include_private_key", default: false)
            do {
                let text: String
                switch kind {
                case "authority":
                    text = try CertificateService.shared.exportAuthorityPEM(id: id, includePrivateKey: includePrivateKey)
                case "certificate":
                    text = try CertificateService.shared.exportCertificatePEM(id: id, includePrivateKey: includePrivateKey)
                default:
                    throw ControlError.invalidParams("kind 只能是 authority / certificate")
                }
                return .object(["pem": .string(text)])
            } catch let error as ControlError {
                throw error
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("certificate_run_renewal_check") { _ in
            let count = await CertificateService.shared.runRenewalCheck()
            return .object(["renewed": .number(Double(count))])
        }

        register("certificate_refresh_trust") { _ in
            CertificateService.shared.refreshTrustStatuses()
            return .object(["refreshed": .bool(true)])
        }

        // MARK: 签名管理

        register("signature_status") { _ in
            let service = SignatureService.shared
            var out: [String: JSONValue] = [
                "identities": .array(service.identities.map { controlSignatureIdentityJSON($0) }),
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "status_message": service.statusMessage.map { .string($0) } ?? .null
            ]
            if let verify = service.lastVerify {
                out["last_verify"] = .object([
                    "signer_name": .string(verify.signerName),
                    "email": verify.email.map { .string($0) } ?? .null,
                    "is_valid": .bool(verify.isValid),
                    "is_trusted": .bool(verify.isTrusted),
                    "detail": .string(verify.detail)
                ])
            }
            return .object(out)
        }

        register("signature_refresh_identities") { _ in
            let service = SignatureService.shared
            service.refreshIdentities()
            return .object(["identities": .array(service.identities.map { controlSignatureIdentityJSON($0) })])
        }

        register("signature_import_p12") { params in
            let path = try params.reqString("path")
            let password = params.optString("password") ?? ""
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.invalidParams("文件不存在：\(url.path)")
            }
            do {
                let identity = try SignatureService.shared.importPKCS12(url: url, password: password)
                return controlSignatureIdentityJSON(identity)
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("signature_sign_file") { params in
            let path = try params.reqString("path")
            let identityID = try params.reqString("identity_id")
            let detached = params.boolValue("detached", default: true)
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw ControlError.invalidParams("文件不存在：\(url.path)")
            }
            do {
                let output = try SignatureService.shared.signFile(url: url, identityID: identityID, detached: detached)
                return .object(["signature_path": .string(output.path)])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("signature_sign_mail") { params in
            let body = try params.reqString("body")
            let subject = params.optString("subject") ?? ""
            let from = params.optString("from") ?? ""
            let to = params.optString("to") ?? ""
            let identityID = try params.reqString("identity_id")
            do {
                let data = try SignatureService.shared.signMail(
                    body: body, subject: subject, from: from, to: to, identityID: identityID)
                if let output = params.optString("output_path"), !output.isEmpty {
                    let url = URL(fileURLWithPath: (output as NSString).expandingTildeInPath)
                    try data.write(to: url, options: .atomic)
                    return .object(["path": .string(url.path), "size_bytes": .number(Double(data.count))])
                }
                return .object([
                    "size_bytes": .number(Double(data.count)),
                    "base64": .string(data.base64EncodedString())
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        register("signature_verify") { params in
            let signaturePath = (try params.reqString("signature_path") as NSString).expandingTildeInPath
            let contentPath = params.optString("content_path").map { ($0 as NSString).expandingTildeInPath }
            let signatureURL = URL(fileURLWithPath: signaturePath)
            guard FileManager.default.fileExists(atPath: signatureURL.path) else {
                throw ControlError.invalidParams("签名文件不存在：\(signatureURL.path)")
            }
            let contentURL = contentPath.map { URL(fileURLWithPath: $0) }
            do {
                let result = try SignatureService.shared.verify(signatureURL: signatureURL, contentURL: contentURL)
                return .object([
                    "signer_name": .string(result.signerName),
                    "email": result.email.map { .string($0) } ?? .null,
                    "is_valid": .bool(result.isValid),
                    "is_trusted": .bool(result.isTrusted),
                    "detail": .string(result.detail)
                ])
            } catch {
                throw ControlError.failed(controlErrorText(error))
            }
        }

        // MARK: TrustMe

        register("trustme_status") { _ in
            let service = TrustMeService.shared
            return .object([
                "certificates": .array(service.certificates.map { cert in
                    .object([
                        "id": .string(cert.id),
                        "title": .string(cert.title),
                        "common_name": .string(cert.commonName),
                        "kind": .string(cert.kind),
                        "user_trusted": .bool(cert.userTrusted),
                        "admin_trusted": .bool(cert.adminTrusted)
                    ])
                }),
                "keychain_items": .array(service.keychainItems.map { item in
                    .object([
                        "id": .string(item.id),
                        "service": .string(item.service),
                        "account": .string(item.account),
                        "authorized": .bool(item.authorized),
                        "note": item.note.map { .string($0) } ?? .null
                    ])
                }),
                "permissions": .array(service.permissions.map { item in
                    .object([
                        "id": .string(item.id.rawValue),
                        "state": .string("\(item.state)"),
                        "detail": .string(item.detail)
                    ])
                }),
                "needs_authorization": .bool(service.needsAuthorization),
                "is_busy": .bool(service.isBusy),
                "status_message": service.statusMessage.map { .string($0) } ?? .null,
                "last_error": service.lastError.map { .string($0) } ?? .null,
                "permissions_checked_at": ControlJSON.date(service.permissionsCheckedAt)
            ])
        }

        register("trustme_refresh") { _ in
            await TrustMeService.shared.refreshAll()
            return .object([
                "needs_authorization": .bool(TrustMeService.shared.needsAuthorization),
                "last_error": TrustMeService.shared.lastError.map { .string($0) } ?? .null
            ])
        }

        register("trustme_refresh_certificates") { _ in
            TrustMeService.shared.refreshCertificates()
            return .object(["certificates": .number(Double(TrustMeService.shared.certificates.count))])
        }

        register("trustme_add_trust") { params in
            let certificateID = try params.reqString("certificate_id")
            let domain = try controlTrustDomain(try params.reqString("domain"))
            await TrustMeService.shared.addTrust(certificateID: certificateID, domain: domain)
            if let message = TrustMeService.shared.lastError { throw ControlError.failed(message) }
            return .object(["added": .string(certificateID)])
        }

        register("trustme_remove_trust") { params in
            let certificateID = try params.reqString("certificate_id")
            let domain = try controlTrustDomain(try params.reqString("domain"))
            await TrustMeService.shared.removeTrust(certificateID: certificateID, domain: domain)
            if let message = TrustMeService.shared.lastError { throw ControlError.failed(message) }
            return .object(["removed": .string(certificateID)])
        }

        register("trustme_add_all_trust") { params in
            let domain = try controlTrustDomain(try params.reqString("domain"))
            await TrustMeService.shared.addAllTrust(domain: domain)
            if let message = TrustMeService.shared.lastError { throw ControlError.failed(message) }
            return .object(["certificates": .number(Double(TrustMeService.shared.certificates.count))])
        }

        register("trustme_authorize_all") { _ in
            throw ControlError.needsUserPresence("钥匙串授权会逐个弹出系统授权框，请在 TrustMe 页点「开始授权」完成。")
        }

        register("trustme_check_folder_permissions") { _ in
            await TrustMeService.shared.checkFolderPermissions()
            return .object([
                "permissions": .array(TrustMeService.shared.permissions.map { item in
                    .object(["id": .string(item.id.rawValue), "state": .string("\(item.state)"), "detail": .string(item.detail)])
                })
            ])
        }

        register("trustme_refresh_permissions") { _ in
            TrustMeService.shared.refreshPermissions()
            return .object(["refreshed": .bool(true)])
        }

        register("trustme_open_permission_settings") { params in
            let raw = try params.reqString("permission_id")
            guard let id = PermissionID(rawValue: raw) else {
                throw ControlError.invalidParams("未知的权限项：\(raw)")
            }
            TrustMeService.shared.openPermissionSettings(for: id)
            return .object(["opened": .bool(true)])
        }
    }
}

// MARK: - 辅助

private func controlKeyAlgorithm(_ raw: String) throws -> CertificateKeyAlgorithm {
    guard let algorithm = CertificateKeyAlgorithm(rawValue: raw) else {
        throw ControlError.invalidParams("key_algorithm 只能是 rsa2048 / rsa3072 / rsa4096")
    }
    return algorithm
}

private func controlTrustScope(_ raw: String) throws -> CertificateTrustScope {
    guard let scope = CertificateTrustScope(rawValue: raw) else {
        throw ControlError.invalidParams("trust_scope 只能是 automatic / userOnly / systemOnly")
    }
    return scope
}

private func controlTrustDomain(_ raw: String) throws -> CertificateTrustDomain {
    guard let domain = CertificateTrustDomain(rawValue: raw) else {
        throw ControlError.invalidParams("domain 只能是 user / admin")
    }
    return domain
}

private func controlSignatureIdentityJSON(_ identity: SignatureIdentity) -> JSONValue {
    .object([
        "id": .string(identity.id),
        "common_name": .string(identity.commonName),
        "email": .string(identity.email),
        "organization": .string(identity.organization),
        "not_after": ControlJSON.date(identity.notAfter)
    ])
}
