//
//  test-hexo-project.swift
//  Deep Sleep 回归测试
//
//  Hexo 项目识别、`_config.yml` 顶层字段解析、slug 规范化。
//  只在临时目录里创建假项目，不碰真实博客目录。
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

@main
struct HexoProjectTests {
    static func main() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ds-hexo-test-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func makeProject(name: String, packageJSON: String?, config: String?) -> URL {
            let dir = root.appendingPathComponent(name)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if let packageJSON {
                try? packageJSON.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)
            }
            if let config {
                try? config.write(to: dir.appendingPathComponent("_config.yml"), atomically: true, encoding: .utf8)
            }
            return dir
        }

        let config = """
        # 站点配置
        title: 我的博客
        subtitle:
          nested: should-ignore
        author: 星空
        language: zh-CN
        url: https://blog.example.com
        theme: butterfly
        theme_config:
          title: 嵌套里的标题不算
        """
        let good = makeProject(name: "good", packageJSON: #"{"name":"blog","dependencies":{"hexo":"^7.0.0"}}"#, config: config)
        check("识别标准 Hexo 项目", HexoProject.isHexoProject(atPath: good.path))
        let info = HexoProject.inspect(path: good.path)
        check("解析出 title", info?.title == "我的博客")
        check("解析出 theme", info?.theme == "butterfly")
        check("解析出 url", info?.url == "https://blog.example.com")
        check("不解析嵌套的 title", info?.title != "嵌套里的标题不算")
        check("没有 node_modules 标记为 false", info?.hasNodeModules == false)
        check("没有 .git 标记为 false", info?.hasGit == false)

        let onlyConfig = makeProject(name: "no-hexo-dep", packageJSON: #"{"dependencies":{"express":"4"}}"#, config: "title: x\n")
        check("package.json 不含 hexo 不算", !HexoProject.isHexoProject(atPath: onlyConfig.path))

        let onlyPkg = makeProject(name: "no-config", packageJSON: #"{"dependencies":{"hexo":"7"}}"#, config: nil)
        check("缺 _config.yml 不算", !HexoProject.isHexoProject(atPath: onlyPkg.path))

        let devDep = makeProject(name: "devdep", packageJSON: #"{"devDependencies":{"hexo":"7"}}"#, config: "title: Dev\n")
        check("devDependencies 里的 hexo 也算", HexoProject.isHexoProject(atPath: devDep.path))

        let quoted = makeProject(name: "quoted", packageJSON: #"{"dependencies":{"hexo":"7"}}"#, config: """
        title: "带引号的标题" # 行尾注释
        url: 'https://single.example.com'
        """)
        let quotedInfo = HexoProject.inspect(path: quoted.path)
        checkEqual("去掉双引号与行尾注释", "带引号的标题", quotedInfo?.title ?? "")
        checkEqual("去掉单引号", "https://single.example.com", quotedInfo?.url ?? "")

        let noTitle = makeProject(name: "my-blog", packageJSON: #"{"dependencies":{"hexo":"7"}}"#, config: "theme: land\n")
        checkEqual("没有 title 用目录名", "my-blog", HexoProject.inspect(path: noTitle.path)?.title ?? "")

        check("不存在的目录不算", !HexoProject.isHexoProject(atPath: root.appendingPathComponent("nope").path))

        checkEqual("slug 小写并连字符", "my-hexo-blog", HexoProject.slug("My Hexo Blog"))
        checkEqual("slug 保留中文以外的字母数字", "abc123", HexoProject.slug("abc123"))
        checkEqual("slug 全是符号时回退", "hexo-site", HexoProject.slug("中文标题"))
        checkEqual("slug 去掉首尾与连续连字符", "a-b", HexoProject.slug("---A---B---"))
        checkEqual("slug 超长会截断且不带尾部连字符", 40, HexoProject.slug(String(repeating: "a", count: 60)).count)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        exit(failed > 0 ? 1 : 0)
    }
}
