//
//  test-devtools-archive.swift
//  DeepSleep 回归测试
//
//  开发者工具：目录布局、存档读写、解压与布局归一化。
//  全部在临时目录里跑，不碰用户文件、不联网。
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

private func shell(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "test", code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(executable) failed"])
    }
}

private func fileMode(_ path: String) -> UInt16 {
    let attrs = try? FileManager.default.attributesOfItem(atPath: path)
    return (attrs?[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
}

@main
struct DevToolsArchiveTests {
    static func main() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory
            .appendingPathComponent("deepsleep-devtools-archive-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }

        // MARK: 路径与工具

        let paths = DevToolsPaths(root: root.appendingPathComponent("DevTools", isDirectory: true))
        try paths.ensureDirectories()
        check("ensureDirectories 创建 bin", manager.fileExists(atPath: paths.binDirectory.path))
        checkEqual("包目录布局",
                   paths.root.path + "/packages/node/26.15.1",
                   paths.packageDirectory(kind: .node, version: "26.15.1").path)
        let inst = DevInstallation(kind: .node, version: "26.15.1", method: .prebuilt,
                                   relativePath: "packages/node/26.15.1")
        checkEqual("安装目录解析", paths.packageDirectory(kind: .node, version: "26.15.1").path,
                   paths.installationDirectory(for: inst).path)

        checkEqual("safeComponent 清理斜杠", "a-b", DevToolPathSanitizer.safeComponent("a/b"))
        checkEqual("safeComponent 保留版本中的加号", "3.13.18+20261215",
                   DevToolPathSanitizer.safeComponent("3.13.18+20261215"))
        check("域名合法", DevToolPathSanitizer.isValidDomain("app.deepsleep.host"))
        check("域名大小写混写也合法", DevToolPathSanitizer.isValidDomain("MyApp.TEST"))
        check("单标签域名拒绝", !DevToolPathSanitizer.isValidDomain("localhost"))
        check("域名非法下划线拒绝", !DevToolPathSanitizer.isValidDomain("a_b.test"))
        check("端口 0 拒绝", !DevToolPathSanitizer.isValidPort(0))
        check("端口 65535 合法", DevToolPathSanitizer.isValidPort(65535))

        // MARK: 存档读写

        let storeDir = root.appendingPathComponent("store", isDirectory: true)
        let persistence = DevToolsPersistence(directory: storeDir)
        var archive = DevToolsArchive()
        var install = DevInstallation(kind: .redis, version: "8.12.2", method: .sourceBuild,
                                      arch: .arm64, relativePath: "packages/redis/8.12.2",
                                      config: ["port": .int(6390), "bind": .string("127.0.0.1")])
        install.rawOverrides["redis.conf"] = "port 6390\n"
        archive.installations = [install]
        archive.settings.confirmQuitWithServices = false
        archive.settings.customGitHubProxyPrefix = "https://ghfast.top/"
        let desiredID = UUID()
        archive.desiredRunningServiceIDs = [desiredID]
        archive.adminerDesiredRunning = true
        try persistence.save(archive)
        let loaded = persistence.load()
        checkEqual("存档读回安装记录", 1, loaded.installations.count)
        checkEqual("存档读回配置值", .int(6390), loaded.installations.first?.config["port"])
        checkEqual("存档读回原始覆盖", "port 6390\n", loaded.installations.first?.rawOverrides["redis.conf"])
        checkEqual("存档读回设置", false, loaded.settings.confirmQuitWithServices)
        checkEqual("存档读回运行服务列表", [desiredID], loaded.desiredRunningServiceIDs)
        check("存档读回 Adminer 运行状态", loaded.adminerDesiredRunning)
        checkEqual("存档文件权限收为 0600", 0o600, Int(fileMode(persistence.fileURL.path) & 0o777))

        let oldArchiveData = try JSONSerialization.data(withJSONObject: [
            "version": 1, "installations": [], "sites": [], "settings": [:]
        ])
        let decodedOld = try? JSONDecoder().decode(DevToolsArchive.self, from: oldArchiveData)
        check("旧存档缺运行恢复字段时默认为空",
              decodedOld?.desiredRunningServiceIDs.isEmpty == true
                && decodedOld?.adminerDesiredRunning == false)

        let nodeInstall = DevInstallation(kind: .node, version: "26.15.1", method: .prebuilt,
                                          relativePath: "packages/node/26.15.1")
        let mailInstall = DevInstallation(kind: .mailpit, version: "1.35.0", method: .prebuilt,
                                          relativePath: "packages/mailpit/1.35.0")
        let phpInstall = DevInstallation(kind: .php, version: "8.5.0", method: .prebuilt,
                                         relativePath: "packages/php/8.5.0")
        let restoreIDs = DevToolsRestorePlan.serviceIDsToRestore(
            desiredIDs: [nodeInstall.id, mailInstall.id, UUID()],
            installations: [nodeInstall, mailInstall, phpInstall])
        checkEqual("恢复计划只启动退出前运行且有服务的已安装项",
                   [mailInstall.id], restoreIDs)

        try manager.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: persistence.fileURL)
        let rescued = persistence.load()
        check("存档损坏时返回空存档", rescued.installations.isEmpty)
        let backups = try manager.contentsOfDirectory(atPath: storeDir.path)
            .filter { $0.hasPrefix("devtools-corrupt-") }
        checkEqual("存档损坏时保留一份备份", 1, backups.count)

        let store = DevToolsMemoryStore()
        store.failNextSave = true
        var saveFailed = false
        do { try store.save(DevToolsArchive()) } catch { saveFailed = true }
        check("内存存档可注入写入失败", saveFailed)
        checkEqual("失败时不落盘", 0, store.saveCount)
        try store.save(DevToolsArchive())
        checkEqual("正常保存计数", 1, store.saveCount)

        // MARK: tar.gz 解压 + 去顶层目录

        let fixture = root.appendingPathComponent("fixture", isDirectory: true)
        let pkg = fixture.appendingPathComponent("node-v99.0.0/bin", isDirectory: true)
        try manager.createDirectory(at: pkg, withIntermediateDirectories: true)
        let script = pkg.appendingPathComponent("node")
        try "#!/bin/sh\necho node-ok\n".write(to: script, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let libDir = fixture.appendingPathComponent("node-v99.0.0/lib", isDirectory: true)
        try manager.createDirectory(at: libDir, withIntermediateDirectories: true)
        try "lib".write(to: libDir.appendingPathComponent("marker.txt"), atomically: true, encoding: .utf8)
        let tarURL = root.appendingPathComponent("node.tar.gz")
        try shell("/usr/bin/tar", ["-czf", tarURL.path, "-C", fixture.path, "node-v99.0.0"])

        let dest1 = root.appendingPathComponent("extract-node", isDirectory: true)
        try await DevToolsArchiveExtractor.extract(archiveURL: tarURL, format: .tarGz, into: dest1, stripRoot: true)
        let nodeBin = dest1.appendingPathComponent("bin/node")
        check("tar.gz：顶层目录被剥掉", manager.fileExists(atPath: nodeBin.path))
        check("tar.gz：库目录保留", manager.fileExists(atPath: dest1.appendingPathComponent("lib/marker.txt").path))
        check("tar.gz：bin 下可执行位存在", (fileMode(nodeBin.path) & 0o111) != 0)
        checkEqual("tar.gz：内容完整", "#!/bin/sh\necho node-ok\n",
                   try String(contentsOf: nodeBin, encoding: .utf8))

        // 唯一的顶层目录就叫 bin 时不能剥
        let binOnlyBase = fixture.appendingPathComponent("binonly", isDirectory: true)
        let nestedBin = binOnlyBase.appendingPathComponent("bin", isDirectory: true)
        try manager.createDirectory(at: nestedBin, withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: nestedBin.appendingPathComponent("tool"), atomically: true, encoding: .utf8)
        let binOnlyTar = root.appendingPathComponent("binonly.tar.gz")
        try shell("/usr/bin/tar", ["-czf", binOnlyTar.path, "-C", binOnlyBase.path, "bin"])
        let destBinOnly = root.appendingPathComponent("extract-binonly", isDirectory: true)
        try await DevToolsArchiveExtractor.extract(archiveURL: binOnlyTar, format: .tarGz, into: destBinOnly, stripRoot: true)
        check("顶层目录名为 bin 时保留这一层",
              manager.fileExists(atPath: destBinOnly.appendingPathComponent("bin/tool").path))

        // MARK: zip 解压 + 单文件收进 bin

        let zipBase = root.appendingPathComponent("zipbase", isDirectory: true)
        let zipInner = zipBase.appendingPathComponent("caddy_2.11.9_mac_arm64", isDirectory: true)
        try manager.createDirectory(at: zipInner, withIntermediateDirectories: true)
        let caddy = zipInner.appendingPathComponent("caddy")
        try "#!/bin/sh\necho caddy\n".write(to: caddy, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: caddy.path)
        let zipURL = root.appendingPathComponent("caddy.zip")
        try shell("/usr/bin/ditto", ["-c", "-k", "--keepParent", zipInner.path, zipURL.path])
        let dest2 = root.appendingPathComponent("extract-caddy", isDirectory: true)
        try await DevToolsArchiveExtractor.extract(archiveURL: zipURL, format: .zip, into: dest2, stripRoot: true)
        check("zip：单文件被收进 bin/", manager.fileExists(atPath: dest2.appendingPathComponent("bin/caddy").path))
        check("zip：单文件保持可执行", (fileMode(dest2.appendingPathComponent("bin/caddy").path) & 0o111) != 0)

        // MARK: raw

        let rawSrc = root.appendingPathComponent("rawcli")
        try "#!/bin/sh\necho raw\n".write(to: rawSrc, atomically: true, encoding: .utf8)
        let dest3 = root.appendingPathComponent("extract-raw", isDirectory: true)
        try await DevToolsArchiveExtractor.extract(archiveURL: rawSrc, format: .raw, into: dest3, stripRoot: false)
        check("raw：单文件被收进 bin/", manager.fileExists(atPath: dest3.appendingPathComponent("bin/rawcli").path))

        // MARK: 坏包

        let corrupt = root.appendingPathComponent("corrupt.tar.gz")
        try Data("this is not a tar archive".utf8).write(to: corrupt)
        let dest4 = root.appendingPathComponent("extract-corrupt", isDirectory: true)
        var archiveFailed = false
        do {
            try await DevToolsArchiveExtractor.extract(archiveURL: corrupt, format: .tarGz, into: dest4, stripRoot: true)
        } catch let error as DevToolsError {
            if case .archiveFailed = error { archiveFailed = true }
        }
        check("损坏的 tar 抛解压错误", archiveFailed)

        print("—— 通过 \(passed)，失败 \(failed) ——")
        if failed > 0 { exit(1) }
    }
}
