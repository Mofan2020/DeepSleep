//
//  test-photo-import-service.swift
//  Deep Sleep 回归测试
//
//  PhotoImportService 的完整流程：基线跳过、嵌套目录识别、稳定性等待、
//  导入成功移入废纸篓 / 保留源文件、失败记账、重启恢复、权限拒绝后恢复。
//  照片导入器、权限提供者与废纸篓全部注入假实现：不写系统照片库、
//  不动用户真实的废纸篓与配置。
//

import Foundation

@MainActor
private final class FakePhotoEnvironment {
    var permission: PhotoImportPhotosPermission = .authorized
    var failNames: Set<String> = []
    var calls: [(name: String, kind: PhotoImportMediaKind)] = []
    let trashDir: URL

    init(trashDir: URL) {
        self.trashDir = trashDir
    }

    func trash(_ url: URL) throws {
        let dest = trashDir.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
        try FileManager.default.moveItem(at: url, to: dest)
    }
}

@MainActor
@main
struct PhotoImportServiceTests {

    static func main() async {
        var passed = 0
        var failed = 0
        func check(_ name: String, _ condition: Bool, _ detail: String = "") {
            if condition {
                passed += 1
                print("[通过] \(name)")
            } else {
                failed += 1
                print("[失败] \(name)\(detail.isEmpty ? "" : " —— \(detail)")")
            }
        }

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("ds-photo-service-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: base) }

        func makeDir(_ name: String) -> URL {
            let url = base.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        func place(_ name: String, in folder: URL, bytes: Int = 8) {
            let url = folder.appendingPathComponent(name)
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(repeating: 0x41, count: bytes).write(to: url)
        }

        let watch = makeDir("watch")
        let trash = makeDir("trash")
        let store = PhotoImportMemoryStore()
        let env = FakePhotoEnvironment(trashDir: trash)

        let service = PhotoImportService(
            store: store,
            importHandler: { url, kind in
                env.calls.append((url.lastPathComponent, kind))
                if env.failNames.contains(url.lastPathComponent) {
                    return .failed("boom")
                }
                return .succeeded
            },
            authorizationProvider: { env.permission },
            authorizationRequester: { env.permission },
            trashHandler: { url in try env.trash(url) },
            now: { Date() },
            settleSeconds: 0,
            fileWatchingEnabled: false
        )

        // MARK: 初始状态与基线

        service.loadIfNeeded()
        check("初始未监听", !service.isWatching)
        check("默认导入后移入废纸篓", service.moveToTrash)
        check("初始没有文件夹", service.folderPath == nil)
        check("初始没有导入记录", service.records.isEmpty)

        place("old.jpg", in: watch)
        let watchPath = watch.resolvingSymlinksInPath().standardizedFileURL.path
        let started = await service.startWatching(folderPath: watchPath)
        check("选择有效文件夹后开始监听", started && service.isWatching)
        check("监听路径已记录", service.folderPath == watchPath)
        check("文件夹权限检查通过", service.folderAccess?.isUsable == true)
        check("已经有可读写的权限标记", service.folderAccess?.readable == true && service.folderAccess?.writable == true)
        check("存档记录监听状态", store.archive?.watchingWasActive == true)
        check("存档记录文件夹", store.archive?.folderPath == watchPath)
        check("基线文件记入账本", store.archive?.ledger.count == 1, "\(store.archive?.ledger.count ?? -1)")
        check("基线文件不触发导入", env.calls.isEmpty)

        await service.scanAndProcess()
        check("监听开始前已有的文件不导入", env.calls.isEmpty)

        // MARK: 新文件：嵌套目录、非媒体、隐藏文件

        place("new.jpg", in: watch)
        place("sub/clip.mov", in: watch)
        place("sub/skip.txt", in: watch)
        place(".hidden.jpg", in: watch)

        await service.scanAndProcess()
        check("第一次发现新文件先等待稳定", env.calls.isEmpty)

        await service.scanAndProcess()
        let callNames = env.calls.map(\.name).sorted()
        check("稳定后导入新照片与嵌套视频", callNames == ["clip.mov", "new.jpg"], callNames.joined(separator: ","))
        check("视频以视频类型导入", env.calls.first { $0.name == "clip.mov" }?.kind == .video)
        check("照片以照片类型导入", env.calls.first { $0.name == "new.jpg" }?.kind == .photo)
        check("非媒体与隐藏文件不导入", env.calls.count == 2)
        check("导入成功后源文件被移入废纸篓",
              !fm.fileExists(atPath: watch.appendingPathComponent("new.jpg").path)
                && !fm.fileExists(atPath: watch.appendingPathComponent("sub/clip.mov").path))
        check("废纸篓（替身）收到两个文件", (try? fm.contentsOfDirectory(atPath: trash.path).count) == 2)
        check("基线旧文件仍在原处", fm.fileExists(atPath: watch.appendingPathComponent("old.jpg").path))
        check("非媒体文件仍在原处", fm.fileExists(atPath: watch.appendingPathComponent("sub/skip.txt").path))
        check("总有导入数累加", service.totalImported == 2)
        check("记录写入两条", service.records.count == 2)
        check("记录均为已导入并移入废纸篓",
              service.records.allSatisfy { $0.imported && $0.trashed && $0.summary == L10n.t("已导入，已移入废纸篓") })
        check("账本记为已导入",
              service.records.allSatisfy { store.archive?.ledger[$0.path]?.state == .imported })
        check("配置落盘", (store.saveCount) > 0)

        await service.scanAndProcess()
        check("已导入的文件不会重复导入", env.calls.count == 2)

        // MARK: 关闭移入废纸篓

        service.setMoveToTrash(false)
        check("移入废纸篓开关已关闭", !service.moveToTrash)
        check("开关写入存档", store.archive?.moveToTrash == false)

        place("keep.png", in: watch)
        await service.scanAndProcess()
        await service.scanAndProcess()
        check("关闭开关后仍会导入新文件", env.calls.count == 3)
        check("关闭开关后源文件保留在原处",
              fm.fileExists(atPath: watch.appendingPathComponent("keep.png").path))
        let keptRecord = service.records.first { $0.fileName == "keep.png" }
        check("记录的保留状态正确", keptRecord?.imported == true && keptRecord?.trashed == false)
        let keepKey = keptRecord?.path ?? ""
        check("账本记为保留源文件", store.archive?.ledger[keepKey]?.state == .kept)
        await service.scanAndProcess()
        check("保留文件再次扫描不重复导入", env.calls.count == 3)

        // MARK: 导入失败

        env.failNames.insert("bad.jpg")
        place("bad.jpg", in: watch)
        await service.scanAndProcess()
        await service.scanAndProcess()
        check("失败的文件也调用了一次导入器", env.calls.count == 4)
        let badRecord = service.records.first { $0.fileName == "bad.jpg" }
        check("失败记录标记为未导入", badRecord?.imported == false && badRecord?.detail == "boom")
        check("失败记录带错误文案", badRecord?.summary == L10n.f("导入失败：{0}", "boom"))
        check("失败时源文件保留", fm.fileExists(atPath: watch.appendingPathComponent("bad.jpg").path))
        check("失败原因显示在错误栏", service.lastError?.contains("bad.jpg") == true)
        let badKey = badRecord?.path ?? ""
        check("失败账本记为失败", store.archive?.ledger[badKey]?.state == .failed)

        await service.scanAndProcess()
        check("失败文件不反复重试", env.calls.count == 4)

        // MARK: 重启恢复（沿用同一存档、开销新的服务）

        let store2 = store
        let env2 = FakePhotoEnvironment(trashDir: trash)
        let service2 = PhotoImportService(
            store: store2,
            importHandler: { url, kind in
                env2.calls.append((url.lastPathComponent, kind))
                if env2.failNames.contains(url.lastPathComponent) { return .failed("boom") }
                return .succeeded
            },
            authorizationProvider: { env2.permission },
            authorizationRequester: { env2.permission },
            trashHandler: { url in try env2.trash(url) },
            now: { Date() },
            settleSeconds: 0,
            fileWatchingEnabled: false
        )
        service2.loadIfNeeded()
        check("重启后读回文件夹路径", service2.folderPath == watchPath)
        check("重启后读回开关状态", service2.moveToTrash == false)
        check("重启后读回导入总数", service2.totalImported == 3)
        check("重启后读回最近记录", service2.records.count == 4)
        check("重启后尚未自动监听", !service2.isWatching)

        service2.restoreAfterLaunch()
        check("重启后恢复监听", service2.isWatching)
        place("after.jpg", in: watch)
        await service2.scanAndProcess()
        await service2.scanAndProcess()
        try? await Task.sleep(nanoseconds: 350_000_000)
        await service2.scanAndProcess()
        check("恢复后只导入新增文件", env2.calls.map(\.name) == ["after.jpg"], env2.calls.map(\.name).joined(separator: ","))
        check("恢复后沿用关闭移入废纸篓的设置", fm.fileExists(atPath: watch.appendingPathComponent("after.jpg").path))
        check("恢复后总数继续累加", service2.totalImported == 4)
        check("恢复后的新导入写入原存档", store2.archive?.totalImported == 4)
        service2.stopWatching()
        check("停止监听生效", !service2.isWatching)
        check("停止监听写入存档", store2.archive?.watchingWasActive == false)

        // MARK: 停止监听后点「开始监听」：重新开始监听已有文件夹，停止期间放入的文件也被导入
        let ledgerBeforeResume = store2.archive?.ledger.count ?? -1
        place("while-stopped.jpg", in: watch)
        let resumed = service2.resumeWatching()
        check("开始监听恢复监听状态", resumed && service2.isWatching)
        check("开始监听写回存档", store2.archive?.watchingWasActive == true)
        check("开始监听没有重做基线", store2.archive?.ledger.count == ledgerBeforeResume, "\(ledgerBeforeResume) → \(store2.archive?.ledger.count ?? -99)")
        await service2.scanAndProcess()
        await service2.scanAndProcess()
        try? await Task.sleep(nanoseconds: 350_000_000)
        await service2.scanAndProcess()
        check("停止期间放入的文件被导入",
              env2.calls.map(\.name) == ["after.jpg", "while-stopped.jpg"],
              env2.calls.map(\.name).joined(separator: ","))
        check("开始监听沿用原设置", store2.archive?.moveToTrash == false)

        // MARK: 照片图库权限被拒绝后恢复

        let watch3 = makeDir("watch3")
        let env3 = FakePhotoEnvironment(trashDir: trash)
        env3.permission = .denied
        let store3 = PhotoImportMemoryStore()
        let service3 = PhotoImportService(
            store: store3,
            importHandler: { url, kind in
                env3.calls.append((url.lastPathComponent, kind))
                return .succeeded
            },
            authorizationProvider: { env3.permission },
            authorizationRequester: { env3.permission },
            trashHandler: { url in try env3.trash(url) },
            now: { Date() },
            settleSeconds: 0,
            fileWatchingEnabled: false
        )
        let started3 = await service3.startWatching(folderPath: watch3.resolvingSymlinksInPath().standardizedFileURL.path)
        check("权限不足仍可开始监听（只做监听）", started3 && service3.isWatching)
        check("界面显示照片权限被拒绝", service3.photosPermission == .denied)

        place("wait.jpg", in: watch3)
        await service3.scanAndProcess()
        await service3.scanAndProcess()
        check("照片权限被拒绝时不调用导入器", env3.calls.isEmpty)
        check("照片权限被拒绝时给出错误", service3.lastError?.isEmpty == false)
        check("照片权限被拒绝时文件留在原处", fm.fileExists(atPath: watch3.appendingPathComponent("wait.jpg").path))

        env3.permission = .authorized
        let granted = await service3.requestPhotosAuthorization()
        check("请求权限后恢复授权", granted == .authorized && service3.photosPermission == .authorized)
        await service3.scanAndProcess()
        await service3.scanAndProcess()
        try? await Task.sleep(nanoseconds: 250_000_000)
        await service3.scanAndProcess()
        check("授权后文件被导入", env3.calls.map(\.name) == ["wait.jpg"], env3.calls.map(\.name).joined(separator: ","))
        check("授权后不再残留错误", service3.lastError == nil)
        check("授权后按默认开关移入废纸篓", !fm.fileExists(atPath: watch3.appendingPathComponent("wait.jpg").path))

        service3.stopWatching()
        let badStart = await service3.startWatching(folderPath: base.appendingPathComponent("does-not-exist").path)
        check("不存在的文件夹不能开始监听", !badStart)
        check("不存在的文件夹给出原因", service3.lastError?.isEmpty == false)
        check("不存在的文件夹不处于监听状态", !service3.isWatching)
        check("权限检查标记不存在", service3.folderAccess?.exists == false)

        // MARK: 多文件夹并行监听（添加第二个不清空第一个的账本与记录）

        let watchA = makeDir("watchA")
        let watchB = makeDir("watchB")
        let trashA = makeDir("trashA")
        let envA = FakePhotoEnvironment(trashDir: trashA)
        let storeA = PhotoImportMemoryStore()
        let serviceA = PhotoImportService(
            store: storeA,
            importHandler: { url, kind in
                envA.calls.append((url.lastPathComponent, kind))
                return .succeeded
            },
            authorizationProvider: { envA.permission },
            authorizationRequester: { envA.permission },
            trashHandler: { url in try envA.trash(url) },
            now: { Date() },
            settleSeconds: 0,
            fileWatchingEnabled: false
        )
        let pathA = watchA.resolvingSymlinksInPath().standardizedFileURL.path
        let pathB = watchB.resolvingSymlinksInPath().standardizedFileURL.path
        place("oldA.jpg", in: watchA)
        place("oldB.jpg", in: watchB)
        let addA = await serviceA.startWatching(folderPath: pathA)
        check("多文件夹：第一个文件夹开始监听", addA && serviceA.folderPaths == [pathA])
        place("first.jpg", in: watchA)
        await serviceA.scanAndProcess()
        await serviceA.scanAndProcess()
        check("多文件夹：第一个文件夹导入一条", envA.calls.map(\.name) == ["first.jpg"])
        let addB = await serviceA.startWatching(folderPath: pathB)
        check("多文件夹：第二个文件夹添加成功", addB && serviceA.folderPaths == [pathA, pathB])
        check("多文件夹：两个文件夹都可读写",
              serviceA.folderAccesses[pathA]?.isUsable == true
                && serviceA.folderAccesses[pathB]?.isUsable == true)
        check("多文件夹：添加第二个保留第一个的导入记录",
              serviceA.records.map(\.fileName) == ["first.jpg"])
        let oldBEntry = storeA.archive?.ledger.first { $0.key.hasSuffix("/watchB/oldB.jpg") }?.value
        check("多文件夹：第二个文件夹已有文件只记基线",
              oldBEntry?.state == .existing,
              "账本键：\((storeA.archive?.ledger.keys ?? [:].keys).joined(separator: ","))")
        check("多文件夹：添加第二个不重复导入第一个的文件",
              envA.calls.map(\.name) == ["first.jpg"])
        place("second.jpg", in: watchB)
        await serviceA.scanAndProcess()
        await serviceA.scanAndProcess()
        check("多文件夹：两个文件夹的新文件都会导入",
              Set(envA.calls.map(\.name)) == Set(["first.jpg", "second.jpg"]),
              envA.calls.map(\.name).joined(separator: ","))
        check("多文件夹：两条记录与总数", serviceA.records.count == 2 && serviceA.totalImported == 2)
        check("多文件夹：两份源文件都进入废纸篓替代目录",
              (try? fm.contentsOfDirectory(atPath: trashA.path).count) == 2)
        serviceA.removeFolder(path: pathA)
        check("多文件夹：移除第一个文件夹后只剩第二个",
              serviceA.folderPaths == [pathB] && serviceA.isWatching)
        check("多文件夹：移除文件夹不删除导入记录",
              serviceA.records.count == 2 && serviceA.totalImported == 2)
        check("多文件夹：把剩下的文件夹存档保留",
              storeA.archive?.folderPaths == [pathB])
        place("third.jpg", in: watchB)
        await serviceA.scanAndProcess()
        await serviceA.scanAndProcess()
        check("多文件夹：移除后剩下的文件夹继续导入",
              envA.calls.map(\.name).contains("third.jpg"))
        serviceA.stopWatching()
        check("多文件夹：停止监听保留文件夹列表",
              !serviceA.isWatching && serviceA.folderPaths == [pathB])

        print("通过 \(passed) 项，失败 \(failed) 项")
        if failed > 0 { exit(1) }
    }
}
