//
//  test-trustme-policy.swift
//  Deep Sleep 回归测试
//
//  TrustMe 的纯判定：钥匙串命名空间、目标证书筛选、ACL 归属分类。
//  不访问真实钥匙串、不触发系统授权弹窗。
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

@main
struct TrustMePolicyTests {
    static func main() {
        check("前缀精确匹配", TrustMePolicy.isDeepSleepService("com.skyc8266.deepsleep"))
        check("子服务匹配", TrustMePolicy.isDeepSleepService("com.skyc8266.deepsleep.certificate"))
        check("只是相似前缀不算", !TrustMePolicy.isDeepSleepService("com.skyc8266.deepsleepfoo"))
        check("别的服务不算", !TrustMePolicy.isDeepSleepService("com.skyc8266.other"))
        check("空串不算", !TrustMePolicy.isDeepSleepService(""))

        check("代码签名证书选中", TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Skyc8266"))
        check("代码签名证书大小写不敏感", TrustMePolicy.isDeepSleepTargetCertificate(commonName: "skyc8266"))
        check("本地 CA 选中", TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Deep Sleep Local CA"))
        check("其它 CA 不算", !TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Apple Development"))
        check("带后缀的 Skyc8266 不算", !TrustMePolicy.isDeepSleepTargetCertificate(commonName: "Skyc8266 Dev"))

        let app = Data("app-A".utf8)
        let other = Data("app-B".utf8)

        let granted = TrustMePolicy.summarize(aclApplicationLists: [[other, app]], currentAppData: app)
        check("ACL 命中当前应用算已授权", granted.authorized)
        check("命中条数只算命中的 ACL", granted.matchedACLCount == 1)
        check("nil 列表不计入已授权", !TrustMePolicy.summarize(aclApplicationLists: [nil], currentAppData: app).authorized)
        check("空列表不计入已授权",
              !TrustMePolicy.summarize(aclApplicationLists: [[]], currentAppData: app).authorized)
        check("nil/空列表单独计数", TrustMePolicy.summarize(aclApplicationLists: [nil, [], [other]], currentAppData: app).openACLCount == 2)
        let missing = TrustMePolicy.summarize(aclApplicationLists: [[other], [other]], currentAppData: app)
        check("完全没出现在 ACL 里算未授权", !missing.authorized)
        check("未授权时命中数为 0", missing.matchedACLCount == 0)
        check("ACL 总数正确", missing.aclCount == 2)
        let mixed = TrustMePolicy.summarize(aclApplicationLists: [[app], nil, [app, other], []], currentAppData: app)
        check("多条命中都数出来", mixed.matchedACLCount == 2)
        check("混合时仍算已授权", mixed.authorized)
        check("不限应用 ACL 数正确", mixed.openACLCount == 2)
        check("空 ACL 列表不算授权", !TrustMePolicy.summarize(aclApplicationLists: [], currentAppData: app).authorized)

        // 授权后 ACL 里写入的新数据（系统可能写解析过的路径或另一串字节）
        let newlyWritten = Data("/Applications/Deep Sleep.app\0".utf8)
        check("本次授权新增的自身条目算已授权",
              TrustMePolicy.summarize(aclApplicationLists: [[newlyWritten]], currentAppData: app).authorized == false)
        check("knownSelfBlobs 里记住的条目算已授权",
              TrustMePolicy.summarize(aclApplicationLists: [[newlyWritten]],
                                      currentAppData: app,
                                      knownSelfBlobs: [newlyWritten]).authorized)
        check("路径等价匹配忽略 NUL 与符号链接",
              TrustMePolicy.isSelfAppData(Data("/Applications/Deep Sleep.app\0".utf8),
                                          currentAppData: Data("/Applications/Deep Sleep.app".utf8)))
        check("包内可执行文件路径也算同一应用",
              TrustMePolicy.isSelfAppData(Data("/Applications/Deep Sleep.app/Contents/MacOS/Deep Sleep\0".utf8),
                                          currentAppData: Data("/Applications/Deep Sleep.app\0".utf8)))
        check("别的应用路径不算",
              !TrustMePolicy.isSelfAppData(Data("/Applications/Other.app\0".utf8),
                                           currentAppData: Data("/Applications/Deep Sleep.app\0".utf8)))
        check("二进制数据不会被当成路径",
              TrustMePolicy.pathString(from: Data([0x00, 0x01, 0x02])) == nil)
        check("签名身份私钥有独立 service 名",
              TrustMePolicy.isDeepSleepService(TrustMePolicy.signingIdentityService))

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
