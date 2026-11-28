//
//  test-plist-document.swift
//  DeepSleep 自测
//
//  验证 plist 的读取、树形建模、编辑、写回与备份恢复。
//
//  跑：
//    swiftc -parse-as-library \
//      Shared/PlistDocument.swift Shared/PlistKnowledge.swift \
//      scripts/test-plist-document.swift -o /tmp/t_plist && /tmp/t_plist
//
//  **不碰用户真实的 plist**：所有写入都在临时目录里做。
//

import Foundation

private var passed = 0
private var failed = 0

private func check(_ condition: Bool, _ name: String) {
    if condition {
        passed += 1
        print("[通过] \(name)")
    } else {
        failed += 1
        print("[失败] \(name)")
    }
}

/// 一个临时目录。每个用例用独立的，避免互相干扰。
private func makeTempDir() -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("deepsleep-plist-test-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// 写一个 xml 格式的 plist 到临时目录。
private func writePlist(_ dict: [String: Any], to url: URL) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: dict,
                                                  format: .xml,
                                                  options: 0)
    try data.write(to: url)
}

// MARK: - 类型判定

private func testKindDetection() {
    let info = URL(fileURLWithPath: "/Applications/Foo.app/Contents/Info.plist")
    check(PlistService.kind(for: info) == .appInfo,
          "类型判定：.app 里的 Info.plist 认成应用 Info.plist")

    let daemon = URL(fileURLWithPath: "/Library/LaunchDaemons/com.example.d.plist")
    check(PlistService.kind(for: daemon) == .launchd,
          "类型判定：LaunchDaemons 目录下的认成 launchd 作业")

    let agent = URL(fileURLWithPath: "/Users/me/Library/LaunchAgents/com.example.a.plist")
    check(PlistService.kind(for: agent) == .launchd,
          "类型判定：LaunchAgents 目录下的认成 launchd 作业")

    let other = URL(fileURLWithPath: "/Users/me/Desktop/whatever.plist")
    check(PlistService.kind(for: other) == .generic,
          "类型判定：其它位置认成普通属性列表")
}

// MARK: - 读取

private func testRead() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("test.plist")
    try writePlist([
        "CFBundleIdentifier": "com.example.app",
        "CFBundleShortVersionString": "1.2.3",
        "LSUIElement": true,
        "LSMinimumSystemVersion": "26.0"
    ], to: url)

    let doc = try PlistService.read(at: url)
    check(doc.root["CFBundleIdentifier"] as? String == "com.example.app",
          "读取：顶层字典读对")
    check(doc.root["LSUIElement"] as? Bool == true,
          "读取：布尔值读对")
    check(doc.fileName == "test.plist", "读取：文件名取对")
    check(doc.root.count == 4, "读取：顶层键数正确")
}

private func testReadErrors() {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    // 不存在的文件。
    var threw = false
    do {
        _ = try PlistService.read(at: dir.appendingPathComponent("nope.plist"))
    } catch {
        threw = true
    }
    check(threw, "读取：文件不存在时报错")

    // 不是 plist 的内容。
    let bad = dir.appendingPathComponent("bad.plist")
    try? Data("this is not a plist at all".utf8).write(to: bad)
    threw = false
    do {
        _ = try PlistService.read(at: bad)
    } catch {
        threw = true
    }
    check(threw, "读取：不是 plist 的文件报错")

    // 顶层不是字典。
    let arrayPlist = dir.appendingPathComponent("array.plist")
    let data = try? PropertyListSerialization.data(fromPropertyList: ["a", "b"],
                                                   format: .xml, options: 0)
    try? data?.write(to: arrayPlist)
    threw = false
    do {
        _ = try PlistService.read(at: arrayPlist)
    } catch {
        threw = true
    }
    check(threw, "读取：顶层不是字典时报错")
}

// MARK: - 树形建模

private func testTree() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("tree.plist")
    try writePlist([
        "CFBundleURLTypes": [
            ["CFBundleURLName": "My Scheme", "CFBundleURLSchemes": ["myapp"]]
        ],
        "CFBundleIdentifier": "com.example.app"
    ], to: url)

    let doc = try PlistService.read(at: url)
    let tree = doc.tree

    check(tree.children.count == 2, "树：顶层有两个子节点")
    check(tree.children.first { $0.key == "CFBundleIdentifier" }?.isLeaf == true,
          "树：字符串是叶子")
    check(tree.children.first { $0.key == "CFBundleURLTypes" }?.isLeaf == false,
          "树：数组不是叶子")

    let urlTypes = tree.children.first { $0.key == "CFBundleURLTypes" }!
    check(urlTypes.children.count == 1, "树：数组有一个元素")
    check(urlTypes.children[0].path == "CFBundleURLTypes.0", "树：数组元素路径正确")
    check(urlTypes.children[0].children.count == 2, "树：数组元素里还有两个键")

    let schemes = urlTypes.children[0].children.first { $0.key == "CFBundleURLSchemes" }
    check(schemes?.path == "CFBundleURLTypes.0.CFBundleURLSchemes",
          "树：嵌套路径正确")
}

// MARK: - 编辑

private func testSetValue() throws {
    let root: [String: Any] = [
        "A": "old",
        "Nested": ["Inner": "x", "Keep": "y"]
    ]

    let updated = try PlistService.settingValue(at: "A", to: "new", in: root)
    check(updated["A"] as? String == "new", "编辑：改顶层字符串")

    let nested = try PlistService.settingValue(at: "Nested.Inner", to: "z", in: root)
    check((nested["Nested"] as? [String: Any])?["Inner"] as? String == "z",
          "编辑：改嵌套字典里的值")
    check((nested["Nested"] as? [String: Any])?["Keep"] as? String == "y",
          "编辑：改嵌套值不影响同级其它键")
    check(nested["A"] as? String == "old", "编辑：改嵌套值不影响顶层其它键")
}

private func testSetValueInArray() throws {
    let root: [String: Any] = [
        "List": [["Name": "first"], ["Name": "second"]]
    ]

    let updated = try PlistService.settingValue(at: "List.1.Name", to: "changed", in: root)
    let list = updated["List"] as? [[String: Any]]
    check(list?.count == 2, "编辑：数组长度不变")
    check(list?[0]["Name"] as? String == "first", "编辑：数组第一个元素不受影响")
    check(list?[1]["Name"] as? String == "changed", "编辑：数组第二个元素改对")
}

private func testSetValueErrors() {
    let root: [String: Any] = ["A": "old"]

    var threw = false
    do {
        _ = try PlistService.settingValue(at: "NotThere", to: "x", in: root)
    } catch {
        threw = true
    }
    check(threw, "编辑：不存在的路径报错")

    threw = false
    do {
        _ = try PlistService.settingValue(at: "", to: "x", in: root)
    } catch {
        threw = true
    }
    check(threw, "编辑：空路径报错")
}

private func testTopLevelKeyOps() {
    let root: [String: Any] = ["A": "1"]

    let added = PlistService.settingTopLevelKey("B", to: "2", in: root)
    check(added["B"] as? String == "2", "编辑：新增顶层键")
    check(added.count == 2, "编辑：新增后键数正确")

    let removed = PlistService.settingTopLevelKey("A", to: nil, in: added)
    check(removed["A"] == nil, "编辑：删除顶层键")
    check(removed.count == 1, "编辑：删除后键数正确")
}

// MARK: - 写回与备份

private func testWriteAndBackup() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("write.plist")
    try writePlist(["A": "original"], to: url)

    let doc = try PlistService.read(at: url)
    let updated = PlistService.settingTopLevelKey("B", to: "added", in: doc.root)
    try PlistService.write(updated, to: doc)

    // 写回的内容对。
    let reread = try PlistService.read(at: url)
    check(reread.root["B"] as? String == "added", "写回：新键写进去了")
    check(reread.root["A"] as? String == "original", "写回：旧键还在")

    // 备份存在且内容是改之前的。
    check(PlistService.hasBackup(for: url), "写回：备份文件生成了")
    let backupURL = PlistService.backupURL(for: url)
    let backupDoc = try PlistService.read(at: backupURL)
    check(backupDoc.root["B"] == nil, "写回：备份里是改之前的内容")
    check(backupDoc.root["A"] as? String == "original", "写回：备份保留了原值")
}

private func testRestoreBackup() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("restore.plist")
    try writePlist(["A": "original"], to: url)

    let doc = try PlistService.read(at: url)
    try PlistService.write(PlistService.settingTopLevelKey("A", to: "changed", in: doc.root), to: doc)
    check((try PlistService.read(at: url)).root["A"] as? String == "changed",
          "恢复：改完之后内容确实是新的")

    try PlistService.restoreBackup(for: doc)
    check((try PlistService.read(at: url)).root["A"] as? String == "original",
          "恢复：备份恢复回原值")

    // 备份本身还在（可以反复恢复）。
    check(PlistService.hasBackup(for: url), "恢复：备份本身保持不变")
}

private func testRestoreWithoutBackup() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("nobackup.plist")
    try writePlist(["A": "x"], to: url)
    let doc = try PlistService.read(at: url)

    var threw = false
    do {
        try PlistService.restoreBackup(for: doc)
    } catch {
        threw = true
    }
    check(threw, "恢复：没有备份时报错")
}

private func testFormatPreserved() throws {
    let dir = makeTempDir()
    defer { try? FileManager.default.removeItem(at: dir) }

    let url = dir.appendingPathComponent("binary.plist")
    let data = try PropertyListSerialization.data(fromPropertyList: ["A": "x"],
                                                  format: .binary, options: 0)
    try data.write(to: url)

    let doc = try PlistService.read(at: url)
    check(doc.format == .binary, "写回：读到了 binary 格式")

    try PlistService.write(PlistService.settingTopLevelKey("B", to: "y", in: doc.root), to: doc)
    let reread = try PlistService.read(at: url)
    check(reread.format == .binary, "写回：写回后仍是 binary 格式")
    check(reread.root["B"] as? String == "y", "写回：binary 格式下内容也写对了")
}

// MARK: - 知识库

private func testKnowledge() {
    check(PlistKnowledge.explanation(for: "CFBundleIdentifier") != nil,
          "知识库：Info.plist 的常见键有解释")
    check(PlistKnowledge.explanation(for: "KeepAlive") != nil,
          "知识库：launchd 的常见键有解释")
    check(PlistKnowledge.explanation(for: "ThisKeyDoesNotExist") == nil,
          "知识库：不存在的键没有解释")

    let bundleKeys = PlistKnowledge.explanations(for: .appBundle)
    check(bundleKeys.contains { $0.key == "CFBundleIdentifier" },
          "知识库：按类型筛选能筛出 Info.plist 的键")
    check(!bundleKeys.contains { $0.key == "KeepAlive" },
          "知识库：按类型筛选不会混进 launchd 专有的键")

    let launchdKeys = PlistKnowledge.explanations(for: .launchd)
    check(launchdKeys.contains { $0.key == "KeepAlive" },
          "知识库：按类型筛选能筛出 launchd 的键")

    check(!PlistKnowledge.explanations(for: nil).isEmpty,
          "知识库：类型判不出来时返回全部")
}

private func testValueFormatter() {
    check(PlistValueFormatter.typeName(of: "x") == "字符串", "格式化：字符串类型名")
    check(PlistValueFormatter.typeName(of: true) == "布尔", "格式化：布尔类型名")
    check(PlistValueFormatter.typeName(of: [1, 2]) == "数组", "格式化：数组类型名")
    check(PlistValueFormatter.typeName(of: ["a": 1]) == "字典", "格式化：字典类型名")
    check(PlistValueFormatter.typeNameEnglish(of: "x") == "String", "格式化：英文类型名")
    check(PlistValueFormatter.summary(of: [1, 2]) == "[2 项]", "格式化：数组摘要")
    check(PlistValueFormatter.summary(of: ["a": 1]) == "{1 项}", "格式化：字典摘要")
    check(PlistValueFormatter.summary(of: true) == "true", "格式化：布尔摘要")
    check(PlistValueFormatter.summary(of: "") == "（空字符串）", "格式化：空字符串摘要")
}

// MARK: - 入口

@main
struct TestEntry {
    static func main() {
        testKindDetection()
        do {
            try testRead()
        } catch {
            print("[失败] 读取：抛出异常 \(error)")
            failed += 1
        }
        testReadErrors()
        do {
            try testTree()
        } catch {
            print("[失败] 树：抛出异常 \(error)")
            failed += 1
        }
        do {
            try testSetValue()
        } catch {
            print("[失败] 编辑：抛出异常 \(error)")
            failed += 1
        }
        do {
            try testSetValueInArray()
        } catch {
            print("[失败] 数组编辑：抛出异常 \(error)")
            failed += 1
        }
        testSetValueErrors()
        testTopLevelKeyOps()
        do {
            try testWriteAndBackup()
        } catch {
            print("[失败] 写回：抛出异常 \(error)")
            failed += 1
        }
        do {
            try testRestoreBackup()
        } catch {
            print("[失败] 恢复：抛出异常 \(error)")
            failed += 1
        }
        do {
            try testRestoreWithoutBackup()
        } catch {
            print("[失败] 无备份恢复：抛出异常 \(error)")
            failed += 1
        }
        do {
            try testFormatPreserved()
        } catch {
            print("[失败] 格式保持：抛出异常 \(error)")
            failed += 1
        }
        testKnowledge()
        testValueFormatter()

        print("")
        if failed == 0 {
            print("OK: \(passed) 项断言全部通过")
            exit(0)
        } else {
            print("FAIL: \(failed) 项失败 / 共 \(passed + failed) 项")
            exit(1)
        }
    }
}
