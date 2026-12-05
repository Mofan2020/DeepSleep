//
//  test-chmod-calculator.swift
//  Deep Sleep 回归测试
//
//  验证 ChmodCalculator 的换算与解析 —— 界面上的每一个权限值都由它算出来，
//  算错一位就是「把文件权限改错了」，而且改完往往发现不了。
//
//  同时验证 ChmodService 的读写与撤销：临时目录里造一个文件，
//  改权限 → 读回校验 → 撤销 → 再读回。**不碰用户真实文件。**
//
//  运行：
//    swiftc -parse-as-library Shared/L10n.swift \
//      DeepSleep/Core/ChmodCalculator.swift \
//      DeepSleep/Core/ChmodService.swift \
//      scripts/test-chmod-calculator.swift -o /tmp/t_chmod && /tmp/t_chmod
//

import Foundation

@main
struct ChmodCalculatorTests {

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

        func checkEqual(_ name: String, _ actual: String?, _ expected: String?) {
            check(name, actual == expected,
                  "实际: \(actual ?? "nil")，期望: \(expected ?? "nil")")
        }

        // MARK: - 一、八进制 → 符号

        print("== 八进制转符号形式 ==")
        checkEqual("755 → rwxr-xr-x",
                   ChmodPermissions.fromOctal("755")?.symbolicString, "rwxr-xr-x")
        checkEqual("644 → rw-r--r--",
                   ChmodPermissions.fromOctal("644")?.symbolicString, "rw-r--r--")
        checkEqual("700 → rwx------",
                   ChmodPermissions.fromOctal("700")?.symbolicString, "rwx------")
        checkEqual("600 → rw-------",
                   ChmodPermissions.fromOctal("600")?.symbolicString, "rw-------")
        checkEqual("750 → rwxr-x---",
                   ChmodPermissions.fromOctal("750")?.symbolicString, "rwxr-x---")
        checkEqual("777 → rwxrwxrwx",
                   ChmodPermissions.fromOctal("777")?.symbolicString, "rwxrwxrwx")
        checkEqual("444 → r--r--r--",
                   ChmodPermissions.fromOctal("444")?.symbolicString, "r--r--r--")
        checkEqual("0755 与 755 是同一个值",
                   ChmodPermissions.fromOctal("0755")?.symbolicString, "rwxr-xr-x")
        checkEqual("00755 与 755 也是同一个值（前导零只是补位）",
                   ChmodPermissions.fromOctal("00755")?.octalString, "755")

        // MARK: - 二、符号 → 八进制

        print("\n== 符号形式转八进制 ==")
        checkEqual("rwxr-xr-x → 755",
                   ChmodPermissions.fromSymbolic("rwxr-xr-x")?.octalString, "755")
        checkEqual("rw-r--r-- → 644",
                   ChmodPermissions.fromSymbolic("rw-r--r--")?.octalString, "644")
        checkEqual("rwx------ → 700",
                   ChmodPermissions.fromSymbolic("rwx------")?.octalString, "700")
        checkEqual("rw------- → 600",
                   ChmodPermissions.fromSymbolic("rw-------")?.octalString, "600")
        checkEqual("rwxr-x--- → 750",
                   ChmodPermissions.fromSymbolic("rwxr-x---")?.octalString, "750")
        checkEqual("r--r--r-- → 444",
                   ChmodPermissions.fromSymbolic("r--r--r--")?.octalString, "444")

        // MARK: - 三、往返一致

        print("\n== 八进制 ↔ 符号 往返 ==")
        for value in ["755", "644", "700", "600", "750", "777", "444", "4755", "2775", "1777"] {
            guard let parsed = ChmodPermissions.fromOctal(value) else {
                check("\(value) 能解析", false, "返回 nil")
                continue
            }
            check("\(value) 往返一致",
                  ChmodPermissions.fromSymbolic(parsed.symbolicString) == parsed,
                  parsed.symbolicString)
        }

        // MARK: - 四、非法输入必须返回 nil

        print("\n== 非法输入返回 nil ==")
        let badOctal = ["", "   ", "abc", "888", "999", "7x5", "7555x", "12 34", "+755", "-755"]
        for text in badOctal {
            check("fromOctal(\"\(text)\") 返回 nil",
                  ChmodPermissions.fromOctal(text) == nil,
                  String(describing: ChmodPermissions.fromOctal(text)))
        }
        // 位数不对：超过四位 / 有效位不足三位。
        for text in ["12345", "070755", "7", "75"] {
            check("fromOctal(\"\(text)\") 返回 nil（位数不对）",
                  ChmodPermissions.fromOctal(text) == nil,
                  String(describing: ChmodPermissions.fromOctal(text)))
        }

        let badSymbolic = ["", "rwxr-xr", "rwxr-xr-xx", "Rwxr-xr-x", "rwXxr-x", "rwx r-xr-x", "rwxr-xr-tq"]
        for text in badSymbolic {
            check("fromSymbolic(\"\(text)\") 返回 nil",
                  ChmodPermissions.fromSymbolic(text) == nil,
                  String(describing: ChmodPermissions.fromSymbolic(text)))
        }
        // 两端空白是可以接受的 —— 用户从别处粘过来的值常带空格。
        check("fromSymbolic(\"rwxr-xr-x \") 能解析（允许首尾空白）",
              ChmodPermissions.fromSymbolic("rwxr-xr-x ")?.octalString == "755")

        // MARK: - 五、预设值

        print("\n== 预设值都能正确解析 ==")
        for preset in ChmodPermissions.presets {
            guard let parsed = ChmodPermissions.fromOctal(preset.value) else {
                check("预设 \(preset.value)（\(preset.name)）能解析", false, "返回 nil")
                continue
            }
            check("预设 \(preset.value)（\(preset.name)）解析后原样返回",
                  parsed.octalString == preset.value,
                  parsed.octalString)
        }
        // 预设必须覆盖题目点名的那几档，外加一条也不该少。
        let required = ["755", "644", "700", "600", "750", "777", "444"]
        for value in required {
            check("预设里有 \(value)",
                  ChmodPermissions.presets.contains { $0.value == value },
                  ChmodPermissions.presets.map { $0.value }.joined(separator: ","))
        }
        // 名字是中文（界面上要显示给人看）。
        let hasChinese: (String) -> Bool = { text in
            text.unicodeScalars.contains { $0.value >= 0x4E00 && $0.value <= 0x9FFF }
        }
        check("每个预设都有中文名字",
              ChmodPermissions.presets.allSatisfy { hasChinese($0.name) },
              ChmodPermissions.presets.map { $0.name }.joined(separator: ","))

        // MARK: - 六、特殊位

        print("\n== 特殊位（setuid / setgid / sticky）==")
        let setuid = ChmodPermissions.fromOctal("4755")
        check("4755 带 setuid", setuid?.setuid == true)
        check("4755 不带 setgid", setuid?.setgid == false)
        check("4755 不带 sticky", setuid?.sticky == false)
        checkEqual("4755 → rwsr-xr-x", setuid?.symbolicString, "rwsr-xr-x")
        check("4755 拆回符号形式仍带 setuid",
              ChmodPermissions.fromSymbolic("rwsr-xr-x")?.setuid == true)
        check("4755 拆回符号形式不带 setgid",
              ChmodPermissions.fromSymbolic("rwsr-xr-x")?.setgid == false)

        let setgid = ChmodPermissions.fromOctal("2755")
        check("2755 带 setgid", setgid?.setgid == true)
        check("2755 不带 setuid", setgid?.setuid == false)
        checkEqual("2755 → rwxr-sr-x", setgid?.symbolicString, "rwxr-sr-x")
        check("2755 拆回符号形式仍带 setgid",
              ChmodPermissions.fromSymbolic("rwxr-sr-x")?.setgid == true)

        let sticky = ChmodPermissions.fromOctal("1755")
        check("1755 带 sticky", sticky?.sticky == true)
        check("1755 不带 setuid", sticky?.setuid == false)
        checkEqual("1755 → rwxr-xr-t", sticky?.symbolicString, "rwxr-xr-t")
        check("1755 拆回符号形式仍带 sticky",
              ChmodPermissions.fromSymbolic("rwxr-xr-t")?.sticky == true)

        // 特殊位 + 没有执行权时用大写 S / T。
        // 6000 = setuid + setgid，后面三位是 000 —— 三组都没权限。
        let upper = ChmodPermissions.fromOctal("6000")
        check("6000 带 setuid + setgid", upper?.setuid == true && upper?.setgid == true)
        checkEqual("6000 → --S--S---", upper?.symbolicString, "--S--S---")
        // 6600 = setuid + setgid，后面三位是 600。
        // （对照 /bin/chmod 6600 后 ls 显示 -rwS--S---）
        let upper6600 = ChmodPermissions.fromOctal("6600")
        checkEqual("6600 → rwS--S---", upper6600?.symbolicString, "rwS--S---")
        // 1700 = sticky，后面三位是 700 —— sticky 落在 other 的执行位上。
        // （对照 /bin/chmod 1700 后 ls 显示 -rwx-----T）
        let stickyOnly = ChmodPermissions.fromOctal("1700")
        checkEqual("1700 → rwx-----T", stickyOnly?.symbolicString, "rwx-----T")
        check("1700 只有 sticky", stickyOnly?.sticky == true && stickyOnly?.setuid == false)

        // MARK: - 七、边界

        print("\n== 边界 ==")
        let zero = ChmodPermissions.fromOctal("0")
        check("0 能解析", zero != nil)
        checkEqual("0 → 000", zero?.octalString, "000")
        checkEqual("0 → ---------", zero?.symbolicString, "---------")
        checkEqual("000 与 0 是同一个值",
                   ChmodPermissions.fromOctal("000")?.octalString, "000")

        let max = ChmodPermissions.fromOctal("777")
        checkEqual("777 → 777", max?.octalString, "777")
        checkEqual("777 → rwxrwxrwx", max?.symbolicString, "rwxrwxrwx")

        let maxAll = ChmodPermissions.fromOctal("7777")
        checkEqual("7777 → 7777", maxAll?.octalString, "7777")
        checkEqual("7777 → rwsrwsrwt", maxAll?.symbolicString, "rwsrwsrwt")
        check("7777 三个特殊位都在",
              maxAll?.setuid == true && maxAll?.setgid == true && maxAll?.sticky == true)

        // MARK: - 八、shell 引号

        print("\n== 提权时的路径引号 ==")
        checkEqual("带空格的路径被单引号包住",
                   ChmodService.shellQuoted("/tmp/a b.txt"), "'/tmp/a b.txt'")
        checkEqual("路径里的单引号被正确转义",
                   ChmodService.shellQuoted("/tmp/it's.txt"), "'/tmp/it'\\''s.txt'")
        checkEqual("反斜杠原样保留",
                   ChmodService.shellQuoted("/tmp/a\\b"), "'/tmp/a\\b'")

        // MARK: - 九、真的读写一个文件

        print("\n== 读写与撤销（临时目录，不碰用户文件）==")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("deepsleep-chmod-test-\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(at: tempDir,
                                                    withIntermediateDirectories: true)
            let fileURL = tempDir.appendingPathComponent("probe.txt")
            try "hello".write(to: fileURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o644)],
                                                   ofItemAtPath: fileURL.path)

            let readBack = ChmodService.readMode(at: fileURL)
            check("读回权限是 644", readBack == 0o644,
                  readBack.map { String(format: "%o", $0) } ?? "nil")
            checkEqual("读回的权限渲染成 644",
                       readBack.map { ChmodService.modeText($0) }, "644")

            // 改权限 → 读回校验。
            var applied: ChmodChange?
            do {
                applied = try await ChmodService.apply(mode: 0o755, to: fileURL)
                check("应用权限后读回是 755",
                      ChmodService.readMode(at: fileURL) == 0o755,
                      ChmodService.readMode(at: fileURL).map { String(format: "%o", $0) } ?? "nil")
                check("应用没有走提权（当前用户自己的文件）", applied?.wasElevated == false)
                check("改动记下了旧值 644", applied?.previousMode == 0o644,
                      applied.map { String(format: "%o", $0.previousMode) } ?? "nil")
                check("改动记下了新值 755", applied?.newMode == 0o755,
                      applied.map { String(format: "%o", $0.newMode) } ?? "nil")
                check("改动带一句人话描述",
                      (applied?.describe.contains("755") == true),
                      applied?.describe ?? "nil")
            } catch {
                check("应用权限成功", false, "\(error)")
            }

            // 撤销 → 回到旧值。
            if let change = applied {
                do {
                    try await ChmodService.revert(change)
                    check("撤销后读回是 644",
                          ChmodService.readMode(at: fileURL) == 0o644,
                          ChmodService.readMode(at: fileURL).map { String(format: "%o", $0) } ?? "nil")
                } catch {
                    check("撤销成功", false, "\(error)")
                }
            }

            try? FileManager.default.removeItem(at: tempDir)
        } catch {
            check("准备临时文件", false, "\(error)")
        }

        print(failures == 0 ? "\n测试结论: 全部通过" : "\n测试结论: \(failures) 项失败")
        exit(failures == 0 ? 0 : 1)
    }
}
