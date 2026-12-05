//
//  test-code-sign-service.swift
//  Deep Sleep 回归测试
//
//  验证 CodeSignService 的五件事：
//
//    1. nestedCodeTargets 能在一个临时造的 .app 里找出内部可执行文件，
//       并给出「内层优先」的顺序（顺序错了，外层封印会把内层签名作废）；
//    2. Mach-O 文件头识别对真 Mach-O 与普通文本文件的判断正确；
//    3. inspect 一个肯定没签名的文件时，报告「未签名」而不是崩；
//    4. inspect 一个系统里已知签过名的二进制时，isSigned 为 true 且 identifier 非空；
//    5. availableIdentities 不崩，且每张身份的指纹都是 40 位十六进制。
//
//  另外顺手验一次真实签名：用 ad-hoc 身份签一份拷贝出来的系统二进制，
//  再 inspect 确认状态 —— codesign 这条执行路径不通，上面几条都白测。
//
//  运行：
//    swiftc -parse-as-library Shared/L10n.swift DeepSleep/Core/CodeSignService.swift \
//        scripts/test-code-sign-service.swift -o /tmp/t_codesign && /tmp/t_codesign
//

import Foundation

@main
struct CodeSignServiceTests {

    static func main() async {
        var failures = 0

        func check(_ name: String, _ condition: Bool, _ actual: String = "") {
            if condition {
                print("  [通过] \(name)")
            } else {
                print("  [失败] \(name)" + (actual.isEmpty ? "" : " —— 实际: \(actual)"))
                failures += 1
            }
        }

        // MARK: - 造一个假的 .app bundle

        /// 跑一次 codesign 校验，拿退出码与输出。
        ///
        /// 用来从**外部视角**验证签名 —— 我们的 inspect 是自己写的，
        /// 用 codesign 自己再验一遍，才算真的没问题。
        func runCodesignVerify(_ arguments: [String]) -> (status: Int32, output: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return (-1, "\(error.localizedDescription)")
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (process.terminationStatus, text)
        }

        let work = "/tmp/ds-codesign-test"
        try? FileManager.default.removeItem(atPath: work)
        try? FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)

        let app = "\(work)/Test.app"
        let macOS = "\(app)/Contents/MacOS"
        let frameworks = "\(app)/Contents/Frameworks"
        let xpcServices = "\(app)/Contents/XPCServices"
        let plugIns = "\(app)/Contents/PlugIns"
        let loginItems = "\(app)/Contents/Library/LoginItems"

        for dir in [macOS, frameworks, xpcServices, plugIns, loginItems] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // 造一个「Mach-O 样」的最小文件：只写文件头魔数就够了。
        //
        // 为什么不用真的拷一份系统二进制：这里验的是**排序**，
        // 不是能不能签；真二进制好几 MB，测试跑起来会肉疼。
        // 魔数判定只看前 4 个字节，写出来足够。
        func makeMachO(_ path: String) {
            // 中间目录要先建 —— 否则写入失败，测试会误判成「没找到」。
            try? FileManager.default.createDirectory(
                atPath: (path as NSString).deletingLastPathComponent,
                withIntermediateDirectories: true)
            var bytes = Data([0xCF, 0xFA, 0xED, 0xFE])   // MH_MAGIC_64（小端）
            bytes.append(Data(repeating: 0x00, count: 64))
            try? bytes.write(to: URL(fileURLWithPath: path))
        }

        makeMachO("\(macOS)/TestApp")
        makeMachO("\(frameworks)/Helper.framework/Versions/A/Helper")
        makeMachO("\(xpcServices)/Helper.xpc/Contents/MacOS/Helper")
        makeMachO("\(plugIns)/Plug.appex/Contents/MacOS/Plug")
        makeMachO("\(loginItems)/LoginHelper")
        // 一个不是 Mach-O 的文件（资源）：不该被算进签名目标。
        try? Data("not mach-o".utf8).write(to: URL(fileURLWithPath: "\(macOS)/Resources.txt"))

        // MARK: - 一、嵌套代码：从里往外

        print("== 嵌套代码目标与排序 ==")
        let targets = CodeSignService.nestedCodeTargets(in: app)
        let targetSet = Set(targets)

        check("找到主程序", targetSet.contains("\(macOS)/TestApp"), targets.joined(separator: ", "))
        check("找到 framework 里的二进制",
              targetSet.contains("\(frameworks)/Helper.framework/Versions/A/Helper"),
              targets.joined(separator: ", "))
        check("找到 XPC service 里的二进制",
              targetSet.contains("\(xpcServices)/Helper.xpc/Contents/MacOS/Helper"),
              targets.joined(separator: ", "))
        check("找到 PlugIns 里的二进制",
              targetSet.contains("\(plugIns)/Plug.appex/Contents/MacOS/Plug"),
              targets.joined(separator: ", "))
        check("找到 LoginItems 里的二进制",
              targetSet.contains("\(loginItems)/LoginHelper"),
              targets.joined(separator: ", "))
        check("普通文本文件不算 Mach-O（不该进签名目标）",
              !targetSet.contains("\(macOS)/Resources.txt"),
              targets.joined(separator: ", "))

        // 顺序：越深越先签。
        func index(of path: String) -> Int {
            targets.firstIndex(of: path) ?? -1
        }
        let idxFramework = index(of: "\(frameworks)/Helper.framework/Versions/A/Helper")
        let idxXPC = index(of: "\(xpcServices)/Helper.xpc/Contents/MacOS/Helper")
        let idxMain = index(of: "\(macOS)/TestApp")
        let idxLogin = index(of: "\(loginItems)/LoginHelper")

        check("framework 里的二进制排在主程序之前（内层优先）",
              idxFramework >= 0 && idxMain >= 0 && idxFramework < idxMain,
              "framework=\(idxFramework) main=\(idxMain)")
        check("XPC service 里的二进制排在主程序之前（内层优先）",
              idxXPC >= 0 && idxMain >= 0 && idxXPC < idxMain,
              "xpc=\(idxXPC) main=\(idxMain)")
        // 主程序在 Contents/MacOS，嵌套层数最浅 —— 它排在最后。
        check("主程序排在 LoginItems 之后（主程序在最外层，最后签）",
              idxMain >= 0 && idxLogin >= 0 && idxMain > idxLogin,
              "main=\(idxMain) login=\(idxLogin)")

        // 排序规则是「相对 bundle 的嵌套层数从深到浅」，整体应当非递增。
        let baseDepth = app.split(separator: "/").count
        let depths = targets.map { $0.split(separator: "/").count - baseDepth }
        let sortedDescending = depths.sorted(by: >)
        check("整体顺序是按嵌套层数从深到浅", depths == sortedDescending,
              depths.map(String.init).joined(separator: ","))

        // MARK: - 二、Mach-O 文件头识别

        print("\n== Mach-O 文件头识别 ==")
        check("真 Mach-O（/bin/ls）被认出来",
              CodeSignService.isMachOFile(at: "/bin/ls"))
        check("普通文本文件不被认成 Mach-O",
              !CodeSignService.isMachOFile(at: "\(macOS)/Resources.txt"))
        check("造出来的 Mach-O 样文件被认出来",
              CodeSignService.isMachOFile(at: "\(macOS)/TestApp"))
        check("不存在的路径不会被认成 Mach-O（也不会崩）",
              !CodeSignService.isMachOFile(at: "\(work)/does-not-exist"))
        check("空数据不是 Mach-O",
              !CodeSignService.isMachOHeader(Data()))
        check("四字节魔数 CF FA ED FE 是 Mach-O",
              CodeSignService.isMachOHeader(Data([0xCF, 0xFA, 0xED, 0xFE])))
        check("四字节魔数 CA FE BA BE 是通用二进制",
              CodeSignService.isMachOHeader(Data([0xCA, 0xFE, 0xBA, 0xBE])))
        check("四字节魔数 68 65 6C 6C（hell）不是 Mach-O",
              !CodeSignService.isMachOHeader(Data([0x68, 0x65, 0x6C, 0x6C])))

        // MARK: - 三、未签名的文件：如实报告「未签名」

        print("\n== 未签名文件的检查 ==")
        let unsignedPath = "\(work)/plain.txt"
        try? Data("just text, no signature here".utf8).write(to: URL(fileURLWithPath: unsignedPath))

        let unsignedReport = CodeSignService.inspect(path: unsignedPath)
        check("未签名的文件不会崩（inspect 返回了报告）", true)
        check("未签名的文件 isSigned 为 false", !unsignedReport.isSigned)
        check("未签名的文件 isValid 为 false", !unsignedReport.isValid)
        check("未签名的文件 statusDescription 是「未签名」",
              unsignedReport.statusDescription == L10n.t("未签名"),
              unsignedReport.statusDescription)
        check("未签名的文件不算错误（errorMessage 为 nil）",
              unsignedReport.errorMessage == nil,
              unsignedReport.errorMessage ?? "")
        check("未签名的文件 identifier 为 nil", unsignedReport.identifier == nil)
        check("未签名的文件没有证书链", unsignedReport.certificateChain.isEmpty)

        // MARK: - 四、已知签过名的系统二进制

        print("\n== 系统里已知签过名的二进制 ==")
        let lsReport = CodeSignService.inspect(path: "/bin/ls")
        check("/bin/ls isSigned 为 true", lsReport.isSigned,
              lsReport.statusDescription)
        check("/bin/ls isValid 为 true", lsReport.isValid,
              lsReport.statusDescription)
        check("/bin/ls identifier 非空",
              !(lsReport.identifier ?? "").isEmpty,
              lsReport.identifier ?? "")
        check("/bin/ls identifier 是 com.apple.ls",
              lsReport.identifier == "com.apple.ls",
              lsReport.identifier ?? "")
        check("/bin/ls 有证书链", !lsReport.certificateChain.isEmpty,
              lsReport.certificateChain.joined(separator: " | "))
        check("/bin/ls 的 designated requirement 非空",
              !lsReport.designatedRequirement.isEmpty,
              lsReport.designatedRequirement)
        check("/bin/ls 的 statusDescription 说明签名有效",
              lsReport.statusDescription == L10n.t("已签名，签名有效"),
              lsReport.statusDescription)

        // 不存在的路径：不能崩，要说清楚读不了。
        let missingReport = CodeSignService.inspect(path: "\(work)/no-such-file")
        check("不存在的路径不会崩", true)
        check("不存在的路径 isSigned 为 false", !missingReport.isSigned)
        check("不存在的路径有错误说明",
              !(missingReport.errorMessage ?? "").isEmpty,
              missingReport.errorMessage ?? "")

        // MARK: - 五、可用身份

        print("\n== 本机可用身份 ==")
        let identities = CodeSignService.availableIdentities()
        check("availableIdentities 不崩（正常返回）", true)
        print("     （本机共 \(identities.count) 张身份）")
        check("每张身份的指纹都是 40 位十六进制",
              identities.allSatisfy { identity in
                  identity.id.count == 40
                      && identity.id.allSatisfy { $0.isHexDigit }
              },
              identities.map { "\($0.commonName)=\($0.id)" }.joined(separator: " | "))
        check("身份没有重复指纹",
              Set(identities.map { $0.id }).count == identities.count)
        check("带私钥的身份一定在 signingCandidates 里",
              CodeSignService.signingCandidates().count
                  == identities.filter { $0.hasPrivateKey }.count,
              "候选 \(CodeSignService.signingCandidates().count) / 共 \(identities.count)")

        // MARK: - 六、真签一次（ad-hoc）

        print("\n== 真实执行签名 ==")
        let signTarget = "\(work)/probe-binary"
        let copied: Bool = (try? FileManager.default.copyItem(atPath: "/bin/ls", toPath: signTarget)) != nil
        if !copied {
            // 拷不动就退回到自造文件 —— 但自造文件不是真 Mach-O，签不了。
            check("拷贝出待签名的二进制", false, "拷贝 /bin/ls 失败")
        } else {
            check("拷贝出待签名的二进制", true)
            do {
                let options = CodeSignOptions(force: true, adHoc: true)
                let report = try await CodeSignService.sign(
                    path: signTarget,
                    identity: nil,
                    options: options
                )
                check("ad-hoc 签名后 isSigned 为 true", report.isSigned,
                      report.statusDescription)
                check("ad-hoc 签名后 isValid 为 true", report.isValid,
                      report.statusDescription)
                check("ad-hoc 签名后 identifier 非空",
                      !(report.identifier ?? "").isEmpty,
                      report.identifier ?? "")
            } catch {
                check("ad-hoc 签名成功", false, "\(error)")
            }
        }

        // MARK: - 六之二、bundle 的从里往外签名

        print("\n== bundle 从里往外签名 ==")
        // 造一个**结构合法**的 .app：Info.plist、Resources、framework 的
        // Versions/Current 软链都要有。
        //
        // 为什么不用上面那个「Mach-O 样」文件：
        //   - codesign 只认真 Mach-O，假的头会被直接拒掉；
        //   - 而且 bundle 结构不合法时，codesign 报的是
        //     "bundle format unrecognized"，跟签名顺序没关系，会误导排查。
        let bundle = "\(work)/Nested.app"
        let bundleContents = "\(bundle)/Contents"
        let bundleMacOS = "\(bundleContents)/MacOS"
        let bundleFW = "\(bundleContents)/Frameworks/Helper.framework"
        let bundleFWA = "\(bundleFW)/Versions/A"
        for dir in [bundleMacOS, "\(bundleContents)/Resources", "\(bundleFWA)/Resources"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        let bundleMain = "\(bundleMacOS)/Nested"
        let bundleHelper = "\(bundleFWA)/Helper"
        try? FileManager.default.copyItem(atPath: "/bin/ls", toPath: bundleMain)
        try? FileManager.default.copyItem(atPath: "/bin/ls", toPath: bundleHelper)

        // framework 的软链结构（缺了 codesign 会说 bundle format unrecognized）。
        try? FileManager.default.createSymbolicLink(atPath: "\(bundleFW)/Versions/Current",
                                                    withDestinationPath: "A")
        try? FileManager.default.createSymbolicLink(atPath: "\(bundleFW)/Helper",
                                                    withDestinationPath: "Versions/Current/Helper")
        try? FileManager.default.createSymbolicLink(atPath: "\(bundleFW)/Resources",
                                                    withDestinationPath: "Versions/Current/Resources")

        let appInfo = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>com.test.nested</string>
        <key>CFBundleExecutable</key><string>Nested</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
        try? appInfo.write(to: URL(fileURLWithPath: "\(bundleContents)/Info.plist"),
                           atomically: true, encoding: .utf8)

        let fwInfo = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>com.test.helper</string>
        <key>CFBundleExecutable</key><string>Helper</string>
        <key>CFBundlePackageType</key><string>FMWK</string>
        </dict></plist>
        """
        try? fwInfo.write(to: URL(fileURLWithPath: "\(bundleFWA)/Resources/Info.plist"),
                          atomically: true, encoding: .utf8)

        if !FileManager.default.fileExists(atPath: bundleHelper) {
            check("造出结构合法的 bundle", false, "拷贝 /bin/ls 失败")
        } else {
            check("造出结构合法的 bundle", true)
            do {
                var options = CodeSignOptions()
                options.force = true
                options.adHoc = true
                let bundleReport = try await CodeSignService.signBundle(
                    path: bundle,
                    identity: nil,
                    options: options
                )
                check("bundle 外层签名后 isSigned 为 true", bundleReport.isSigned,
                      bundleReport.statusDescription)
                check("bundle 外层签名后 isValid 为 true", bundleReport.isValid,
                      bundleReport.statusDescription)

                // 关键断言：**内层**也必须是签好的，而且整体要能通过
                // codesign --verify --deep --strict。
                //
                // 只签外层的话，深度校验会报 "nested code is modified or invalid" ——
                // 这正是「顺序反了就废」的证据。
                let nestedTargets = CodeSignService.nestedCodeTargets(in: bundle)
                check("bundle 里找到了嵌套代码", !nestedTargets.isEmpty,
                      nestedTargets.joined(separator: ", "))
                for target in nestedTargets {
                    let nestedReport = CodeSignService.inspect(path: target)
                    check("嵌套代码已签名：\((target as NSString).lastPathComponent)",
                          nestedReport.isSigned && nestedReport.isValid,
                          nestedReport.statusDescription)
                }

                // 用 codesign 自己深度校验一次（外部视角，不走我们的代码）。
                let deep = runCodesignVerify(["--verify", "--deep", "--strict", bundle])
                check("codesign --verify --deep --strict 通过（说明顺序没错）",
                      deep.status == 0,
                      deep.output)
            } catch {
                check("bundle 从里往外签名成功", false, "\(error)")
            }
        }

        // MARK: - 汇总

        try? FileManager.default.removeItem(atPath: work)

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
