//
//  test-devtools-files.swift
//  DeepSleep 回归测试
//
//  站点目录文件浏览与管理：列目录、读取/写入文本、新建、重命名、导入、删除，
//  以及越界路径与指向目录外的符号链接拦截。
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
struct DevToolsFilesTests {
    static func main() {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: "/tmp/ds_test_files_\(UUID().uuidString.prefix(6))", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let root = base.appendingPathComponent("site", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        try? fm.createDirectory(at: root.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: root.appendingPathComponent("zeta"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try? "hello world".write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try? "body{}".write(to: root.appendingPathComponent("assets/style.css"), atomically: true, encoding: .utf8)
        try? Data([0x00, 0x01, 0x02, 0xff]).write(to: root.appendingPathComponent("binary.bin"))
        try? "secret".write(to: outside.appendingPathComponent("secret.txt"), atomically: true, encoding: .utf8)
        try? "外部文件".write(to: base.appendingPathComponent("import.txt"), atomically: true, encoding: .utf8)

        let browser = DevSiteFileBrowser(rootURL: root, textLimit: 20)
        let small = DevSiteFileBrowser(rootURL: root, textLimit: 4)

        // 列目录
        if let entries = try? browser.list() {
            let names = entries.map { $0.name }
            checkEqual("根目录条目数", 4, entries.count)
            checkEqual("文件夹排在文件前面", ["assets", "zeta", "binary.bin", "index.html"], names)
            check("文件夹条目不报大小", entries.filter { $0.isDirectory }.allSatisfy { $0.sizeBytes == nil })
            let index = entries.first { $0.name == "index.html" }
            check("文件条目带大小", index?.sizeBytes == 11)
            check("文件条目带修改时间", index?.modifiedAt != nil)
            check("相对路径用 / 分隔", entries.first { $0.name == "assets" }?.relativePath == "assets")
        } else {
            check("列出根目录", false)
        }
        check("列出子目录", (try? browser.list("assets"))?.map { $0.name } == ["style.css"])
        check("列出不存在的目录抛 notFound", throwsError({ try browser.list("nope") }, .notFound("nope")))
        check("对文件调用列目录抛 notDirectory", throwsError({ try browser.list("index.html") }, .notDirectory("index.html")))

        // 路径越界
        check("拒绝 .. 路径", throwsError({ _ = try browser.resolve("../outside/secret.txt") }, .invalidPath))
        check("拒绝嵌套 .. 路径", throwsError({ _ = try browser.resolve("assets/../../outside") }, .invalidPath))
        check("拒绝绝对路径", throwsError({ _ = try browser.resolve("/etc/passwd") }, .invalidPath))

        // 符号链接
        try? fm.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)
        try? fm.createSymbolicLink(at: root.appendingPathComponent("link-assets"), withDestinationURL: root.appendingPathComponent("assets"))
        let withLinks = try? browser.list()
        check("目录列表隐藏指向外部的符号链接", withLinks?.contains { $0.name == "escape" } == false)
        check("目录列表保留指向内部的符号链接", withLinks?.contains { $0.name == "link-assets" } == true)
        check("经外部符号链接读文件被拦截", throwsError({ _ = try browser.readText("escape/secret.txt") }, .outsideRoot))
        check("经内部符号链接读文件可用", (try? browser.readText("link-assets/style.css")) == "body{}")

        // 读写
        checkEqual("读取文本文件", "hello world", (try? browser.readText("index.html")) ?? "")
        check("超过大小上限抛 tooLarge", throwsError({ _ = try small.readText("index.html") }, .tooLarge("index.html", 4)))
        check("读取二进制文件抛 binaryFile", throwsError({ _ = try browser.readText("binary.bin") }, .binaryFile("binary.bin")))
        check("读取目录抛 isDirectory", throwsError({ _ = try browser.readText("assets") }, .isDirectory("assets")))
        check("读取不存在的文件抛 notFound", throwsError({ _ = try browser.readText("missing.txt") }, .notFound("missing.txt")))
        try? browser.writeText("index.html", content: "updated")
        checkEqual("写入文本文件", "updated", (try? browser.readText("index.html")) ?? "")
        check("写入不存在的文件抛 notFound", throwsError({ try browser.writeText("missing.txt", content: "x") }, .notFound("missing.txt")))
        check("写入目录抛 isDirectory", throwsError({ try browser.writeText("assets", content: "x") }, .isDirectory("assets")))

        // 新建
        checkEqual("新建文件夹成功", "newdir", (try? browser.createDirectory("newdir")) ?? "")
        check("新建同名文件夹抛 alreadyExists", throwsError({ try browser.createDirectory("newdir") }, .alreadyExists("newdir")))
        var isDir: ObjCBool = false
        check("新建的文件夹真的存在", fm.fileExists(atPath: root.appendingPathComponent("newdir").path, isDirectory: &isDir) && isDir.boolValue)
        checkEqual("新建文件成功", "newdir/hello.php", (try? browser.createFile("newdir/hello.php", content: "<?php")) ?? "")
        checkEqual("新建文件写入初始内容", "<?php", (try? browser.readText("newdir/hello.php")) ?? "")
        check("新建同名文件抛 alreadyExists", throwsError({ try browser.createFile("newdir/hello.php") }, .alreadyExists("newdir/hello.php")))
        check("新建文件时父目录不存在抛 notDirectory", throwsError({ try browser.createFile("ghost/a.txt") }, .notDirectory(root.appendingPathComponent("ghost").path)))
        check("空路径新建抛 invalidPath", throwsError({ try browser.createDirectory("") }, .invalidPath))
        check("绝对路径新建抛 invalidPath", throwsError({ try browser.createFile("/tmp/x") }, .invalidPath))

        // 重命名
        checkEqual("重命名文件成功", "newdir/renamed.php", (try? browser.rename("newdir/hello.php", to: "newdir/renamed.php")) ?? "")
        check("重命名后旧路径不存在", !fm.fileExists(atPath: root.appendingPathComponent("newdir/hello.php").path))
        check("重命名到已存在目标抛 alreadyExists", throwsError({ try browser.rename("newdir/renamed.php", to: "index.html") }, .alreadyExists("index.html")))
        check("重命名不存在文件抛 notFound", throwsError({ try browser.rename("nope.txt", to: "x.txt") }, .notFound("nope.txt")))
        check("重命名根目录抛 invalidPath", throwsError({ try browser.rename("", to: "x") }, .invalidPath))
        check("重命名目标越界抛 invalidPath", throwsError({ try browser.rename("newdir/renamed.php", to: "../escape.php") }, .invalidPath))

        // 导入
        let imported = try? browser.importFile(from: base.appendingPathComponent("import.txt"), intoDirectory: "newdir")
        checkEqual("导入外部文件返回相对路径", "newdir/import.txt", imported ?? "")
        checkEqual("导入后内容一致", "外部文件", (try? browser.readText("newdir/import.txt")) ?? "")
        check("重复导入抛 alreadyExists", throwsError({ try browser.importFile(from: base.appendingPathComponent("import.txt"), intoDirectory: "newdir") }, .alreadyExists("newdir/import.txt")))
        check("导入到文件抛 notDirectory", throwsError({ try browser.importFile(from: base.appendingPathComponent("import.txt"), intoDirectory: "index.html") }, .notDirectory("index.html")))

        // 删除
        try? browser.delete("newdir/import.txt")
        check("删除后文件不在原位置", !fm.fileExists(atPath: root.appendingPathComponent("newdir/import.txt").path))
        check("删除根目录抛 invalidPath", throwsError({ try browser.delete("") }, .invalidPath))
        check("删除不存在的文件抛 notFound", throwsError({ try browser.delete("newdir/import.txt") }, .notFound("newdir/import.txt")))
        try? browser.delete("newdir")
        check("删除文件夹后不在原位置", !fm.fileExists(atPath: root.appendingPathComponent("newdir").path))

        print("\n结果：通过 \(passed) 项，失败 \(failed) 项")
        exit(failed == 0 ? 0 : 1)
    }

    private static func throwsError(_ body: () throws -> Void, _ expected: DevSiteFileError) -> Bool {
        do {
            try body()
            return false
        } catch let error as DevSiteFileError {
            return error == expected
        } catch {
            return false
        }
    }
}
