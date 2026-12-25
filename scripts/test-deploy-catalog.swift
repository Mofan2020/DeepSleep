//
//  test-deploy-catalog.swift
//  Deep Sleep 回归测试
//
//  部署目录的纯逻辑：卡片数量与唯一性、需求/下载来源、域名去重、GitHub 资产名筛选。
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
struct DeployCatalogTests {
    static func main() {
        let apps = DeployCatalog.apps
        check("部署目录至少有 10 张卡片", apps.count >= 10, "实际 \(apps.count)")
        check("id 唯一", Set(apps.map(\.id)).count == apps.count)
        check("默认域名基础名唯一", Set(apps.map(\.defaultDomainBase)).count == apps.count)
        check("名称唯一", Set(apps.map(\.name)).count == apps.count)
        check("卡片都有说明与提示", apps.allSatisfy { !$0.description.isEmpty && !$0.setupHint.isEmpty && !$0.tagline.isEmpty })
        check("卡片符号都不为空", apps.allSatisfy { !$0.symbol.isEmpty })
        check("每个需求都能判定", apps.allSatisfy { app in
            app.requirements.allSatisfy { DeployRequirement.allCases.contains($0) }
        })

        let byID = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0) })
        check("包含 WordPress", byID["wordpress"]?.installKind == .wordpress)
        check("包含 Typecho", byID["typecho"]?.installKind == .typecho)
        check("包含 phpMyAdmin", byID["phpmyadmin"]?.installKind == .phpMyAdmin)
        check("包含 DokuWiki", byID["dokuwiki"]?.installKind == .dokuWiki)
        check("包含 Grav", byID["grav"]?.installKind == .grav)
        check("包含 Pico", byID["pico"]?.installKind == .pico)
        check("包含 Drupal", byID["drupal"]?.installKind == .drupal)
        check("包含 Nextcloud", byID["nextcloud"]?.installKind == .nextcloud)
        check("包含自定义 PHP 站点", byID["custom-php"]?.installKind == .customPHP)
        check("包含 Hexo", byID["hexo"]?.installKind == .hexo)

        check("WordPress 自动建库",
              byID["wordpress"]?.needsDatabase == true && byID["wordpress"]?.requiresMySQL == true)
        check("Typecho 不强制 MySQL", byID["typecho"]?.requiresMySQL == false && byID["typecho"]?.needsDatabase == false)
        check("phpMyAdmin 需要 MySQL 但不建库",
              byID["phpmyadmin"]?.requiresMySQL == true && byID["phpmyadmin"]?.needsDatabase == false)
        check("Nextcloud 需要自动建库",
              byID["nextcloud"]?.needsDatabase == true && byID["nextcloud"]?.requiresMySQL == true)
        check("自定义站点不需要下载", byID["custom-php"]?.source == DeploySource.none)
        check("Hexo 不需要下载安装包", byID["hexo"]?.source == DeploySource.none)
        check("WordPress 有安装入口", byID["wordpress"]?.adminPath == "/wp-admin/install.php")
        check("Grav 后台是 /admin", byID["grav"]?.adminPath == "/admin")
        check("phpMyAdmin 无安装入口", byID["phpmyadmin"]?.adminPath == nil)

        check("有卡片的 marker 为空（自定义站点）", byID["custom-php"]?.markerPaths.isEmpty == true)
        check("下载型应用都有 marker", apps.filter { app in
            switch app.source {
            case .none: return false
            default: return true
            }
        }.allSatisfy { !$0.markerPaths.isEmpty })
        check("直接下载地址都是 HTTPS",
              apps.compactMap { app -> String? in
                  if case .direct(let url, _) = app.source { return url }
                  return nil
              }.allSatisfy { $0.hasPrefix("https://") })
        check("GitHub 来源都有仓库名",
              apps.compactMap { app -> String? in
                  if case .githubLatestAsset(let repo, _, _, _) = app.source { return repo }
                  return nil
              }.allSatisfy { $0.contains("/") })

        // 域名去重
        check("基础域名没被占用时用第一个", DeployCatalog.uniqueDomain(base: "wordpress", existing: []) == "wordpress.test")
        check("被占用时追加 -2",
              DeployCatalog.uniqueDomain(base: "wordpress", existing: ["wordpress.test"]) == "wordpress-2.test")
        check("多个占用时跳过已用的",
              DeployCatalog.uniqueDomain(base: "blog", existing: ["blog.test", "blog-2.test", "blog-3.test"]) == "blog-4.test")
        check("大小写不影响判重",
              DeployCatalog.uniqueDomain(base: "WordPress", existing: ["wordpress.test"]) == "wordpress-2.test")

        // GitHub 资产筛选
        let names = ["grav-admin-v2.2.48.zip", "grav-update-v2.2.48.zip", "grav-v2.2.48.zip", "checksums.txt"]
        check("挑中 admin 资产", DeploySource.resolveAssetName(names, prefix: "grav-admin-", suffix: ".zip") == "grav-admin-v2.2.48.zip")
        check("没有匹配返回 nil", DeploySource.resolveAssetName(names, prefix: "ghost-", suffix: ".zip") == nil)
        check("更新包不会被选中", DeploySource.resolveAssetName(names, prefix: "grav-update-", suffix: ".zip") == "grav-update-v2.2.48.zip")
        check("zip 是压缩包", DeploySource.isArchiveName("pico-release-v2.1.4.zip"))
        check("tar.gz 是压缩包", DeploySource.isArchiveName("dokuwiki-stable.tgz") && DeploySource.isArchiveName("drupal.tar.gz"))
        check("签名文件不是压缩包", !DeploySource.isArchiveName("grav-admin.zip.sig"))
        check("校验和文件不是压缩包", !DeploySource.isArchiveName("DeepSleep.zip.sha256"))

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
