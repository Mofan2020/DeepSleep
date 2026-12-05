//
//  CodeSignService.swift
//  Deep Sleep
//
//  代码签名（Code Signing）的检查与执行。
//
//  为什么单独做这个工具：
//
//    - 「这个 .app 打不开 / 提示已损坏 / 被 Gatekeeper 拦下」这类问题，
//      根因常常是**签名缺失或失效**，而应用自己看不到任何签名状态 ——
//      只能靠 codesign 命令猜，猜错了用户就卡在那；
//    - 开发者要给自己的构建产物重签（换证书、加 entitlements、加固运行时），
//      手敲 codesign 参数容易漏掉顺序要求；
//    - 重签一个 .app 有个必踩的坑：**bundle 里的 helper / XPC / framework
//      必须先签**。外层签完再签内层，内层的签名会被外层的封印盖掉，
//      结果就是「验不过」或者运行时找不到嵌套代码。
//
//  两条实现约定（都写在这里，免得以后有人改回去）：
//
//    1. **验证走 Security.framework，不解析 codesign 的输出。**
//       codesign 的人读输出格式不是稳定接口，解析它迟早会错；
//       SecStaticCode / SecTrust 这套 API 才是系统自己的答案。
//    2. **执行走 /usr/bin/codesign。**
//       真正写签名只有 codesign 能做（要生成 _CodeSignature、要算 cdhash、
//       要封资源），没有等价 API 可用。
//       命令输出**只用来在失败时把错误原文摆给用户看**，
//       绝不拿它推导签名状态 —— 状态一律用 inspect() 重新问一遍系统。
//
//

import Foundation
import Security
import CryptoKit

// MARK: - 身份

/// 钥匙串里的一张代码签名身份。
///
/// `id` 用证书的 SHA-1 指纹（40 位十六进制），因为它是唯一且稳定的：
/// Common Name 可能重复（同一张开发者证书在不同机器上 CN 相同），
/// 指纹不会。
struct CodeSignIdentity: Identifiable, Equatable {

    /// 证书的 SHA-1 指纹，40 位十六进制（大写）。
    let id: String

    /// 证书的 Common Name（`SecCertificateCopySubjectSummary`）。
    let commonName: String

    /// 钥匙串里这张身份**是否带私钥**。
    ///
    /// 不带私钥的身份签不了东西 —— 它只能被列出来说明「这台机器上有这张证书」，
    /// 不能进可选身份列表。
    let hasPrivateKey: Bool

    /// 这张证书链在「代码签名」策略下是否有效（未被吊销、能链到可信根、用途对）。
    ///
    /// 注意：自签 / 中间 CA 签发的证书在这一项上通常是 **false**，
    /// 但 codesign 照样能用它签名（`scripts/sign-app.sh` 里记过这件事）。
    /// 所以这一项只用于「如实告诉用户这张证书的状态」，不作为能不能签的前置条件。
    let isValidForCodeSigning: Bool

    /// 给界面用的一行摘要：CN + 指纹前 8 位。
    var displayName: String {
        let short = String(id.prefix(8))
        return commonName.isEmpty ? short : "\(commonName) · \(short)"
    }
}

// MARK: - 报告

/// 一次签名检查的结果。
///
/// 字段都是「事实 + 人话描述」两套：字段给程序用，
/// `statusDescription` 给界面直接显示（已经是中文，不用界面再拼）。
struct CodeSignReport {

    /// 被检查的路径。
    let path: String

    /// 是否**已签名**。未签名不是错误，只是一个状态。
    let isSigned: Bool

    /// 签名是否**有效**（校验通过）。
    let isValid: Bool

    /// 签名里的标识符，例如 `com.apple.finder`。未签名时为 nil。
    let identifier: String?

    /// 团队标识符，例如 `TEAMID`。系统二进制 / ad-hoc 签名为 nil。
    let teamIdentifier: String?

    /// 证书链上每张证书的 Common Name，按叶证书 → 根证书顺序。
    /// ad-hoc 签名没有证书链（空数组）。
    let certificateChain: [String]

    /// 签名里嵌的 entitlements（键值都转成文本）。
    let entitlements: [String: String]

    /// designated requirement 的文本形式。
    let designatedRequirement: String

    /// 人话描述，例如「未签名」「已签名，签名有效」。
    let statusDescription: String

    /// 出错时的原文（系统错误信息 / codesign 的输出）。
    /// 不是错误时为 nil。
    let errorMessage: String?
}

// MARK: - 签名选项

/// 一次签名要带哪些参数。
struct CodeSignOptions {

    /// 时间戳三态。
    ///
    /// - `none`：不传 `--timestamp`（codesign 自己的默认行为）。
    /// - `secure`：传 `--timestamp`，要求加**安全**时间戳（走 Apple 的时间戳服务器，
    ///   签名在证书过期后依然有效 —— 公证过的产物必须用这个）。
    /// - `noneExplicit`：传 `--timestamp=none`，明确**不要**时间戳。
    ///
    /// 为什么要三态而不是布尔：`none` 与 `noneExplicit` 在结果上通常一样，
    /// 但在「证书还没过期、只想快速签一次」和「显式声明不带时间戳」
    /// 这两种意图上是不同的，写成一个开关会把用户的意图抹掉。
    enum TimestampMode: String, CaseIterable, Identifiable {
        case none
        case secure
        case noneExplicit

        var id: String { rawValue }

        /// 传给 codesign 的参数。
        var argument: String? {
            switch self {
            case .none:         return nil
            case .secure:      return "--timestamp"
            case .noneExplicit: return "--timestamp=none"
            }
        }
    }

    /// `--force`：覆盖已有签名。
    var force: Bool = false

    /// `--deep`：递归签 bundle 里的嵌套代码。
    ///
    /// 注意：本工具**不依赖**它来保证顺序 —— 嵌套代码由
    /// `nestedCodeTargets(in:)` 显式地从里往外签，见该函数的说明。
    var deep: Bool = false

    /// `--options runtime`：加固运行时（Hardened Runtime）。
    var hardenedRuntime: Bool = false

    /// 时间戳策略。
    var timestamp: TimestampMode = .none

    /// `--entitlements <路径>`：要嵌进去的权限文件。
    var entitlementsPath: String? = nil

    /// `--requirements <路径>`：指定 designated requirement。
    var requirementsPath: String? = nil

    /// `--preserve-metadata=list`：保留原有元数据（identifier / entitlements / flags）。
    var preserveMetadata: Bool = false

    /// `--generate-entitlement-der`：同时生成 DER 形式的 entitlements。
    var generateEntitlementDer: Bool = false

    /// ad-hoc 签名：身份写成 `-`，不绑定任何证书。
    var adHoc: Bool = false
}

// MARK: - 服务

/// 代码签名的检查与执行。
///
/// 全部是静态方法 —— 这个服务不持有任何状态，
/// 任何线程都能直接调（界面里从后台任务调也不会有隔离问题）。
enum CodeSignService {

    /// codesign 的绝对路径。写死绝对路径是刻意的：
    /// 不走 PATH，避免 PATH 里被塞进别的东西。
    static let codesignPath = "/usr/bin/codesign"

    /// 已知「这个文件肯定没签名」的判定码（errSecCSUnsigned）。
    ///
    /// 未签名不是错误 —— 它是一种状态，报告里要如实写「未签名」，
    /// 不能当成异常抛出去。
    private static let errSecCSUnsignedValue = -67062

    // MARK: - 身份

    /// 列出钥匙串里的代码签名身份。
    ///
    /// 没有私钥的身份**也会**被列出来（`hasPrivateKey == false`），
    /// 因为用户需要知道「这台机器上确实有这张证书，只是没有私钥」；
    /// 但它们不会进 `signingCandidates()`，因为签不了。
    static func availableIdentities() -> [CodeSignIdentity] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return [] }

        // kSecReturnRef 返回的是 SecIdentity 的数组（不是 CFData）。
        guard let identities = result as? [SecIdentity] else { return [] }

        var seen = Set<String>()
        var collected: [CodeSignIdentity] = []

        for identity in identities {
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
                  let certificate else { continue }

            // 同一张证书在钥匙串里可能挂了好几条身份记录（不同私钥副本）。
            // 它们的指纹一样 —— 也就是 id 一样。Identifiable 的 id 必须唯一，
            // 否则界面里的列表会出现两行一模一样的东西。
            // 所以这里按指纹去重，留第一条。
            let fingerprint = fingerprint(of: certificate)
            guard !seen.contains(fingerprint) else { continue }
            seen.insert(fingerprint)

            var privateKey: SecKey?
            let keyStatus = SecIdentityCopyPrivateKey(identity, &privateKey)
            let hasPrivateKey = (keyStatus == errSecSuccess) && (privateKey != nil)

            collected.append(CodeSignIdentity(
                id: fingerprint,
                commonName: SecCertificateCopySubjectSummary(certificate) as String? ?? "",
                hasPrivateKey: hasPrivateKey,
                isValidForCodeSigning: isValidForCodeSigning(certificate)
            ))
        }

        return collected.sorted {
            $0.commonName.localizedCaseInsensitiveCompare($1.commonName) == .orderedAscending
        }
    }

    /// 只返回**真的能拿去签名**的身份：必须有私钥。
    ///
    /// 「能不能用于代码签名」是另一回事（见 `isValidForCodeSigning` 的说明）：
    /// 自签证书链在信任校验上会失败，但 codesign 照样能签。
    static func signingCandidates() -> [CodeSignIdentity] {
        availableIdentities().filter { $0.hasPrivateKey }
    }

    /// 证书的 SHA-1 指纹（40 位十六进制大写）。
    ///
    /// 这是 `security find-identity` 与钥匙串里显示的那个指纹，
    /// 也是 codesign 能接受的标识之一。
    static func fingerprint(of certificate: SecCertificate) -> String {
        let data = SecCertificateCopyData(certificate) as Data
        return Insecure.SHA1.hash(data: data)
            .map { String(format: "%02X", $0) }
            .joined()
    }

    /// 这张证书链在「代码签名」策略下是否有效。
    ///
    /// 说明：macOS 的公开 SDK 里**没有** `SecPolicyCreateCodeSigningPolicy`
    /// （那是私有符号，运行时也找不到），公开可用的等价物是
    /// `SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil)` ——
    /// 它建出来的就是同一个「代码签名」策略（OID 1.2.840.113635.100.1.16），
    /// 带 code-signing 的 EKU 限制。
    static func isValidForCodeSigning(_ certificate: SecCertificate) -> Bool {
        guard let policy = SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil) else {
            return false
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, policy, &trust) == errSecSuccess,
              let trust else { return false }
        var error: CFError?
        return SecTrustEvaluateWithError(trust, &error)
    }

    /// 把 Security 框架给的失败原因变成人话。
    ///
    /// 用 `SecCopyErrorMessageString` 拿系统那句说明：未签名时它给的是
    /// 「code object is not signed at all」，正好是用户要看的。
    ///
    /// **不要改成 `(cfError as NSError?)`** —— 那个强转在 Xcode 26 的 SDK 上
    /// 编译不过（CFError? 不能直接强转成 NSError?），而本机是 Xcode 27，
    /// 本地能编过、CI 编不过。CFError 那条路给出的说明反而更笼统
    /// （「The operation couldn't be completed. (OSStatus error -67062.)」），
    /// 所以直接不用它。
    private static func describe(status: OSStatus) -> String {
        if let text = SecCopyErrorMessageString(status, nil) as String?, !text.isEmpty {
            return text
        }
        return L10n.f("校验未通过（{0}）", String(status))
    }

    // MARK: - 检查

    /// 检查一个路径的签名状态。
    ///
    /// 未签名的文件**不是错误**：报告里会写「未签名」，
    /// 调用方不该把它当成失败处理。
    static func inspect(path: String) -> CodeSignReport {

        let url = URL(fileURLWithPath: path)

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            let message = L10n.f("无法读取代码对象（{0}）", String(createStatus))
            return CodeSignReport(
                path: path,
                isSigned: false,
                isValid: false,
                identifier: nil,
                teamIdentifier: nil,
                certificateChain: [],
                entitlements: [:],
                designatedRequirement: "",
                statusDescription: L10n.t("读取失败"),
                errorMessage: message
            )
        }

        // 用不带错误出参的那个版本：只要 OSStatus，失败原因再从
        // SecCopyErrorMessageString 取。
        //
        // **为什么不用 SecStaticCodeCheckValidityWithErrors**：它的第四个参数
        // 是 `CFErrorRef *`，带「调用方负责释放」的标注，Swift 导入成
        // `Unmanaged<CFError>?`。这个导入形状在 Xcode 26 与 27 上不完全一致，
        // 而这里根本用不上那个错误对象 —— 用它的唯一好处是拿到更详细的说明，
        // 实测那条说明反而更笼统。
        //
        // 第二个参数是 SecRequirement?，这里传 nil —— 不额外指定要求，
        // 只问「这个签名本身站不站得住」。
        let validity = SecStaticCodeCheckValidity(code, [], nil)

        // 签名信息要带上 kSecCSRequirementInformation，
        // 否则 designated requirement 那一项在字典里根本不存在。
        var infoRef: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation | kSecCSRequirementInformation),
            &infoRef
        )
        let info = (infoStatus == errSecSuccess) ? (infoRef as? [String: Any]) : nil

        // 文档明确：kSecCodeInfoIdentifier 在**已签名**时必定存在，
        // **未签名**时必定不存在。这是判断「有没有签名」最省事也最准的一把钥匙。
        let identifier = info?[kSecCodeInfoIdentifier as String] as? String
        let isSigned = identifier != nil
        let isValid = (validity == errSecSuccess)

        let chain = (info?[kSecCodeInfoCertificates as String] as? [SecCertificate] ?? [])
            .compactMap { SecCertificateCopySubjectSummary($0) as String? }

        let entitlements = Self.flattenEntitlements(
            info?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        )

        var requirementText = ""
        if let requirement = info?[kSecCodeInfoDesignatedRequirement as String] {
            var text: CFString?
            if SecRequirementCopyString(requirement as! SecRequirement, [], &text) == errSecSuccess {
                requirementText = (text as String?) ?? ""
            }
        }

        let teamIdentifier = info?[kSecCodeInfoTeamIdentifier as String] as? String

        // 未签名：如实报告，不当错误。
        if validity == errSecCSUnsignedValue {
            return CodeSignReport(
                path: path,
                isSigned: false,
                isValid: false,
                identifier: nil,
                teamIdentifier: nil,
                certificateChain: [],
                entitlements: [:],
                designatedRequirement: "",
                statusDescription: L10n.t("未签名"),
                errorMessage: nil
            )
        }

        // 已签名但校验没过：把系统给的原文摆出来。
        if !isValid {
            let reason = Self.describe(status: validity)
            return CodeSignReport(
                path: path,
                isSigned: isSigned,
                isValid: false,
                identifier: identifier,
                teamIdentifier: teamIdentifier,
                certificateChain: chain,
                entitlements: entitlements,
                designatedRequirement: requirementText,
                statusDescription: L10n.f("已签名，但签名无效：{0}", reason),
                errorMessage: reason
            )
        }

        // 走到这里说明校验通过。再兜一层：万一字典里没有 identifier，
        // 说明这个「有效」的说法站不住 —— 降级成未签名，别谎报。
        guard isSigned else {
            return CodeSignReport(
                path: path,
                isSigned: false,
                isValid: false,
                identifier: nil,
                teamIdentifier: nil,
                certificateChain: [],
                entitlements: entitlements,
                designatedRequirement: requirementText,
                statusDescription: L10n.t("未签名"),
                errorMessage: nil
            )
        }

        return CodeSignReport(
            path: path,
            isSigned: true,
            isValid: true,
            identifier: identifier,
            teamIdentifier: teamIdentifier,
            certificateChain: chain,
            entitlements: entitlements,
            designatedRequirement: requirementText,
            statusDescription: L10n.t("已签名，签名有效"),
            errorMessage: nil
        )
    }

    /// entitlements 的值统一转成文本。
    ///
    /// entitlements 里不只有字符串（布尔、数组都有），
    /// 但报告这一层只给人看，所以统一成文本。
    private static func flattenEntitlements(_ raw: [String: Any]?) -> [String: String] {
        guard let raw else { return [:] }
        var result: [String: String] = [:]
        for (key, value) in raw {
            result[key] = text(for: value)
        }
        return result
    }

    /// 单个 entitlement 值的文本化。
    private static func text(for value: Any) -> String {
        let ref = value as CFTypeRef
        if CFGetTypeID(ref) == CFBooleanGetTypeID() {
            return CFBooleanGetValue((ref as! CFBoolean)) ? "true" : "false"
        }
        if let string = value as? String { return string }
        if let array = value as? [Any] {
            return array.map { text(for: $0) }.joined(separator: ", ")
        }
        if let number = value as? NSNumber {
            return number.doubleValue == number.doubleValue.rounded()
                ? String(number.intValue)
                : String(number.doubleValue)
        }
        return String(describing: value)
    }

    // MARK: - 嵌套代码

    /// 列出 bundle 里**需要单独签名**的嵌套代码，按「越深越先签」排序。
    ///
    /// 为什么必须从里往外签：
    /// codesign 签一个 bundle 时会把包内资源一起封印（seal），
    /// 封印一旦生成，内层文件再被改动，整个签名就作废。
    /// 所以顺序必须是：**最深的先签 → 逐层向外 → 最后签 bundle 本身**。
    /// 顺序反了，用户的 .app 会变成「一签就坏」的样子，而且报错很难懂。
    ///
    /// 找的范围：
    ///   - `Contents/MacOS`（主程序与同层 helper）
    ///   - `Contents/Frameworks`（含 framework 内部的 dylib）
    ///   - `Contents/XPCServices`
    ///   - `Contents/PlugIns`
    ///   - `Contents/Library/LoginItems`
    ///
    /// 软链会被跳过：framework 里的 `Versions/Current` 之类指向同一份二进制，
    /// 跟着走会重复签。
    static func nestedCodeTargets(in bundlePath: String) -> [String] {
        let fm = FileManager.default
        let containers = [
            "Contents/MacOS",
            "Contents/Frameworks",
            "Contents/XPCServices",
            "Contents/PlugIns",
            "Contents/Library/LoginItems"
        ]

        var found: [String] = []
        for container in containers {
            let dir = (bundlePath as NSString).appendingPathComponent(container)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { continue }
            found.append(contentsOf: machOFiles(in: dir))
        }

        // 越深越先签。
        //
        // 「深」指的是**相对 bundle 的嵌套层数**，不是路径字符串的长度：
        //   Contents/Frameworks/X.framework/Versions/A/X   → 5 层
        //   Contents/XPCServices/Y.xpc/Contents/MacOS/Y    → 4 层
        //   Contents/Library/LoginItems/Z                 → 3 层
        //   Contents/MacOS/Main                            → 2 层
        // 主程序在最外层，所以它排在最后 —— 事实上签 bundle 时
        // codesign 本来就会顺手把主程序签掉。
        let baseDepth = bundlePath.split(separator: "/").count
        func depth(_ path: String) -> Int {
            path.split(separator: "/").count - baseDepth
        }
        return found.sorted { lhs, rhs in
            let leftDepth = depth(lhs)
            let rightDepth = depth(rhs)
            if leftDepth != rightDepth { return leftDepth > rightDepth }
            return lhs < rhs
        }
    }

    /// 递归收集目录下的 Mach-O 文件（跳过软链）。
    private static func machOFiles(in dir: String) -> [String] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return [] }

        var result: [String] = []
        for name in names {
            let full = (dir as NSString).appendingPathComponent(name)

            // attributesOfItem 不跟随软链，能拿到链接本身的类型。
            let attributes = try? fm.attributesOfItem(atPath: full)
            if let type = attributes?[.type] as? FileAttributeType, type == .typeSymbolicLink {
                continue
            }

            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir) else { continue }

            if isDir.boolValue {
                result.append(contentsOf: machOFiles(in: full))
            } else if isMachOFile(at: full) {
                result.append(full)
            }
        }
        return result
    }

    /// 判断一个文件是不是 Mach-O。
    ///
    /// 判据是文件头 4 字节的魔数：
    ///   - `0xFEEDFACF` / `0xFEEDFACE`（Mach-O，含大小端两种写法）
    ///   - `0xCAFEBABE` / `0xBEBAFECA`（通用二进制 fat binary）
    ///
    /// 为什么不用 `file` 命令：那是子进程 + 文本解析，慢且脆；
    /// 为什么不用 `URL.resourceValues` 的 UTI 判断：扩展名能骗人
    /// （把文本文件改名成 .dylib 就骗过去了）。
    static func isMachOFile(at path: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return false
        }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4), data.count == 4 else { return false }
        return isMachOHeader(data)
    }

    /// 魔数判定（拆出来是为了能直接喂字节做测试）。
    static func isMachOHeader(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let bytes = [UInt8](data.prefix(4))

        func value(_ b: [UInt8]) -> UInt32 {
            UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
        }
        let little = value(bytes)
        let big = UInt32(bytes[3]) | (UInt32(bytes[2]) << 8) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[0]) << 24)

        let magics: Set<UInt32> = [
            0xFEEDFACF,  // MH_MAGIC_64
            0xFEEDFACE,  // MH_MAGIC（32 位）
            0xCAFEBABE,  // FAT_MAGIC
            0xBEBAFECA   // FAT_CIGAM
        ]
        return magics.contains(little) || magics.contains(big)
    }

    // MARK: - 执行

    /// 执行签名。
    ///
    /// 流程：拼参数 → 跑 /usr/bin/codesign → 再 inspect 一次拿结果。
    /// **签名状态一律来自 inspect**，codesign 的输出只用于失败时给用户看。
    static func sign(path: String,
                     identity: String?,
                     options: CodeSignOptions) async throws -> CodeSignReport {

        let arguments = arguments(path: path, identity: identity, options: options)
        let result = try await runCodesign(arguments)

        guard result.status == 0 else {
            let detail = result.output.isEmpty
                ? L10n.f("codesign 退出码 {0}", String(result.status))
                : result.output
            throw CodeSignError.commandFailed(detail)
        }

        return inspect(path: path)
    }

    /// 签一个 bundle：**先把里面的嵌套代码从里往外签完，再签外层**。
    ///
    /// 为什么不能直接签外层：
    /// codesign 签 bundle 时会把包里的资源一起封印。封印一旦生成，
    /// 里面任何文件再被改动，整个签名就作废。所以顺序必须是
    /// 「最深的先签 → 逐层向外 → 最后签 bundle 本身」。
    ///
    /// 返回值是**外层**的检查结果（用户关心的是这个 bundle 现在什么状态）；
    /// 中间哪一步失败会抛错，错误里带上是哪个文件。
    static func signBundle(path: String,
                           identity: String?,
                           options: CodeSignOptions) async throws -> CodeSignReport {

        // 这个 bundle 自己的主程序**不单独签**。
        //
        // 为什么：对 Contents/MacOS 里的主程序单独跑 codesign，codesign 会
        // 发现它处在一个 bundle 里，于是**按整个外层 bundle 来签** ——
        // 外层封印提前生成，后面再签内层就全废了（实测报
        // "nested code is modified or invalid"）。
        // 主程序由最后那次「签外层」一并处理。
        let mainExecutable = mainExecutablePath(in: path)
        let targets = nestedCodeTargets(in: path).filter { $0 != mainExecutable }

        // 嵌套目标按「越深越先签」排好了，逐个签。
        for target in targets {
            let nestedArguments = arguments(path: target, identity: identity, options: options)
            let nestedResult = try await runCodesign(nestedArguments)
            guard nestedResult.status == 0 else {
                let detail = nestedResult.output.isEmpty
                    ? L10n.f("codesign 退出码 {0}", String(nestedResult.status))
                    : nestedResult.output
                throw CodeSignError.nestedCodeFailed(path: target, detail: detail)
            }
        }

        // 内层全部签完，最后签外层。
        return try await sign(path: path, identity: identity, options: options)
    }

    /// 这个 bundle 自己的主程序路径（Contents/MacOS/<CFBundleExecutable>）。
    ///
    /// 读 Info.plist 里的 CFBundleExecutable —— 不用「MacOS 目录里唯一的
    /// 可执行文件」这种猜法：有的包在 MacOS 目录里还放着 helper，
    /// 猜会把 helper 当成主程序，主程序反而漏签。
    private static func mainExecutablePath(in bundlePath: String) -> String? {
        let infoPlist = (bundlePath as NSString)
            .appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: infoPlist)),
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, options: [], format: nil) as? [String: Any],
              let name = plist["CFBundleExecutable"] as? String,
              !name.isEmpty else { return nil }
        return (bundlePath as NSString)
            .appendingPathComponent("Contents/MacOS/\(name)")
    }

    /// 拼出 codesign 的参数数组（不过 shell）。
    ///
    /// 参数顺序遵循 codesign 惯例：开关在前，`--sign <身份>` 在后，路径最后。
    private static func arguments(path: String,
                                  identity: String?,
                                  options: CodeSignOptions) -> [String] {

        var args: [String] = []

        if options.force { args.append("--force") }
        if options.deep { args.append("--deep") }
        if options.hardenedRuntime { args.append("--options"); args.append("runtime") }
        if let timestamp = options.timestamp.argument { args.append(timestamp) }
        if options.preserveMetadata { args.append("--preserve-metadata=list") }
        if options.generateEntitlementDer { args.append("--generate-entitlement-der") }
        if let entitlements = options.entitlementsPath, !entitlements.isEmpty {
            args.append("--entitlements"); args.append(entitlements)
        }
        if let requirements = options.requirementsPath, !requirements.isEmpty {
            args.append("--requirements"); args.append(requirements)
        }

        args.append("--sign")
        // ad-hoc 用 "-" 当身份；没给身份也退回 ad-hoc，
        // 因为「没身份」时 codesign 会直接报错，用户看不懂。
        if options.adHoc || (identity?.isEmpty ?? true) {
            args.append("-")
        } else {
            args.append(identity!)
        }

        args.append(path)
        return args
    }

    /// 跑 codesign，等它结束。
    ///
    /// 用 `terminationHandler` 而不是 `waitUntilExit()`：
    /// 后者会占住一条线程，而 codesign 签大 bundle 可能要好几秒。
    private static func runCodesign(_ arguments: [String]) async throws -> (status: Int32, output: String) {
        try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: codesignPath)
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice

            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe

            do {
                try process.run()
            } catch {
                continuation.resume(throwing: CodeSignError.launchFailed(error.localizedDescription))
                return
            }

            process.terminationHandler = { finished in
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                continuation.resume(returning: (finished.terminationStatus, text))
            }
        }
    }
}

// MARK: - 错误

/// 签名过程中的错误。
enum CodeSignError: Error, CustomStringConvertible {

    /// codesign 启动不了（例如被删了）。
    case launchFailed(String)

    /// codesign 自己报了错（输出原文在 payload 里）。
    case commandFailed(String)

    /// 嵌套代码里的某一个签失败了。必须指出是**哪个文件** ——
    /// 一个 .app 里可能有几十个嵌套目标，不说清楚用户没法处理。
    case nestedCodeFailed(path: String, detail: String)

    var description: String {
        switch self {
        case .launchFailed(let message):
            return L10n.f("无法启动 codesign：{0}", message)
        case .commandFailed(let message):
            return L10n.f("签名失败：{0}", message)
        case .nestedCodeFailed(let path, let detail):
            return L10n.f("嵌套代码签名失败（{0}）：{1}", path, detail)
        }
    }
}
