//
//  TrustMeModels.swift
//  Deep Sleep
//
//  TrustMe 的纯逻辑：钥匙串条目命名空间判断、ACL 归属判断、目标证书筛选。
//  不依赖 Security.framework，方便回归脚本直接编译验证。
//

import Foundation

public struct TrustMeACLSummary: Equatable, Sendable {
    /// 至少一条 ACL 的受信任应用列表里包含当前应用。
    public let authorized: Bool
    /// 受信任应用列表里命中当前应用的 ACL 条数。
    public let matchedACLCount: Int
    /// 应用列表为 nil 或空的 ACL 条数（系统层面表示不限应用；仅作展示参考，不当作已授权）。
    public let openACLCount: Int
    /// ACL 总数。
    public let aclCount: Int
}

public enum TrustMePolicy {

    /// DeepSleep 全部钥匙串条目的 service 前缀。
    public static let keychainServicePrefix = "com.skyc8266.deepsleep"

    /// 条目是否属于 DeepSleep 的命名空间（`com.skyc8266.deepsleep` 或其 `.xxx` 子项）。
    /// 只按前缀加分隔点匹配，避免把 `com.skyc8266.deepsleepfoo` 误算进来。
    public static func isDeepSleepService(_ service: String) -> Bool {
        service == keychainServicePrefix || service.hasPrefix(keychainServicePrefix + ".")
    }

    /// 需要加入信任的证书：代码签名证书 CN=Skyc8266，以及 Deep Sleep 的本地自签 CA。
    public static func isDeepSleepTargetCertificate(commonName: String) -> Bool {
        let lower = commonName.lowercased()
        if lower == "skyc8266" { return true }
        if lower.contains("deep sleep local ca") { return true }
        if lower.contains("deepsleep local ca") { return true }
        return false
    }

    /// 根据每条 ACL 的「受信任应用数据列表」判断当前应用是否已获得授权。
    ///
    /// 判定口径：只有某条 ACL 的非空受信任应用列表里出现了当前应用的数据才算已授权。
    /// 应用列表为 nil/空的 ACL 单独计数，不当作「已授权」——系统默认 ACL 里常带一条
    /// 不限应用的 ACL，把它算作已授权会让「未授权」全部消失，工具就失去意义。
    public static func summarize(aclApplicationLists: [[Data]?], currentAppData: Data) -> TrustMeACLSummary {
        var matched = 0
        var open = 0
        for list in aclApplicationLists {
            guard let list, !list.isEmpty else {
                open += 1
                continue
            }
            if list.contains(currentAppData) { matched += 1 }
        }
        return TrustMeACLSummary(authorized: matched > 0,
                                 matchedACLCount: matched,
                                 openACLCount: open,
                                 aclCount: aclApplicationLists.count)
    }
}
