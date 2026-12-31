//
//  test-control-catalog.swift
//  DeepSleep 回归测试
//
//  MCP 工具清单（DeepSleepMCP/ControlCatalog.swift）与 ControlRouter 实际注册的方法
//  一一对应：方法存在而清单里没有，agent 就调不到；清单里有而方法没注册，调用会报
//  unknown_method。从 handler 源码里抓 register("…") 的名字来比对。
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
struct ControlCatalogTests {
    static func main() {
        let core = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("DeepSleep/Core")

        var registered: [String] = []
        var scannedFiles = 0
        if let files = try? FileManager.default.contentsOfDirectory(atPath: core.path) {
            for name in files.sorted() where name.hasPrefix("Control") && name.hasSuffix("Handlers.swift") {
                guard let text = try? String(contentsOf: core.appendingPathComponent(name), encoding: .utf8) else { continue }
                scannedFiles += 1
                let regex = try! NSRegularExpression(pattern: "register[(]\"([a-z_0-9]+)\"")
                let ns = text as NSString
                for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    registered.append(ns.substring(with: match.range(at: 1)))
                }
            }
        }
        check("扫描到 handler 文件", scannedFiles >= 8, "只扫到 \(scannedFiles) 个")
        check("handler 里注册了方法", registered.count > 200, "\(registered.count) 个")

        let registeredSet = Set(registered)
        let catalogNames = ControlCatalog.tools.map(\.name)
        let catalogSet = Set(catalogNames)

        check("清单里没有重复工具", catalogSet.count == catalogNames.count)
        check("注册表里没有重复方法", registeredSet.count == registered.count)

        let missing = registeredSet.subtracting(catalogSet).sorted()
        check("每个注册的方法都在 MCP 清单里", missing.isEmpty, "缺：\(missing.prefix(10).joined(separator: "、"))")
        let extra = catalogSet.subtracting(registeredSet).sorted()
        check("清单里没有未注册的方法", extra.isEmpty, "多：\(extra.prefix(10).joined(separator: "、"))")

        let emptyTitle = ControlCatalog.tools.filter { $0.title.isEmpty || $0.description.isEmpty }
        check("每个工具都有标题和说明", emptyTitle.isEmpty, emptyTitle.prefix(5).map(\.name).joined(separator: "、"))

        let dupParams = ControlCatalog.tools.filter { tool in
            Set(tool.params.map(\.name)).count != tool.params.count
        }
        check("同一个工具里没有重复参数名", dupParams.isEmpty, dupParams.prefix(5).map(\.name).joined(separator: "、"))

        // 抽查：关键参数真的在清单里。
        if let t = ControlCatalog.tool(named: "set_assertion") {
            check("set_assertion 带 kind 参数", t.params.contains { $0.name == "kind" })
        } else {
            check("set_assertion 在清单里", false)
        }
        if let t = ControlCatalog.tool(named: "devtools_install") {
            check("devtools_install 带 kind/version/method",
                  ["kind", "version", "method"].allSatisfy { key in t.params.contains { $0.name == key } },
                  t.params.map(\.name).joined(separator: ","))
        } else {
            check("devtools_install 在清单里", false)
        }
        check("工具总数与注册方法数一致", catalogNames.count == registeredSet.count,
              "清单 \(catalogNames.count) / 注册 \(registeredSet.count)")

        print("通过 \(passed)，失败 \(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
