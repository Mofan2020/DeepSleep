//
//  HexoProject.swift
//  Deep Sleep
//
//  Hexo 项目识别与配置解析（纯函数，不依赖文件系统之外的状态）。
//  只认两件事：`package.json` 依赖里有 hexo、目录下有 `_config.yml`（或 `_config.yaml`）。
//

import Foundation

public struct HexoProjectInfo: Equatable, Sendable {
    public let path: String
    public let title: String
    public let theme: String?
    public let url: String?
    public let hasNodeModules: Bool
    public let hasGit: Bool

    public var publicDirectory: String { (path as NSString).appendingPathComponent("public") }
    public var configFile: String {
        let yml = (path as NSString).appendingPathComponent("_config.yml")
        if FileManager.default.fileExists(atPath: yml) { return yml }
        return (path as NSString).appendingPathComponent("_config.yaml")
    }
}

public enum HexoProject {

    /// 只做「看起来是 Hexo 项目」的判断：package.json 里含 hexo 且存在 _config.yml/_config.yaml。
    public static func isHexoProject(atPath path: String) -> Bool {
        inspect(path: path) != nil
    }

    public static func inspect(path: String) -> HexoProjectInfo? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else { return nil }

        let pkgPath = (path as NSString).appendingPathComponent("package.json")
        guard let pkgData = fm.contents(atPath: pkgPath),
              let pkg = try? JSONSerialization.jsonObject(with: pkgData) as? [String: Any] else {
            return nil
        }
        let dependencyMentionsHexo: Bool = {
            for key in ["dependencies", "devDependencies"] {
                if let deps = pkg[key] as? [String: Any], deps["hexo"] != nil { return true }
            }
            return false
        }()
        guard dependencyMentionsHexo else { return nil }

        let yml = (path as NSString).appendingPathComponent("_config.yml")
        let yaml = (path as NSString).appendingPathComponent("_config.yaml")
        guard fm.fileExists(atPath: yml) || fm.fileExists(atPath: yaml) else { return nil }
        let configPath = fm.fileExists(atPath: yml) ? yml : yaml

        let fields = parseTopLevelConfig(configPath)
        let title = fields["title"].flatMap { $0.isEmpty ? nil : $0 } ?? (path as NSString).lastPathComponent
        return HexoProjectInfo(
            path: path,
            title: title,
            theme: fields["theme"],
            url: fields["url"],
            hasNodeModules: fm.fileExists(atPath: (path as NSString).appendingPathComponent("node_modules")),
            hasGit: fm.fileExists(atPath: (path as NSString).appendingPathComponent(".git")))
    }

    /// 读 _config.yml 顶层标量（只取第一层，不解析嵌套；遇缩进直接跳过）。
    public static func parseTopLevelConfig(_ path: String) -> [String: String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var out: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            guard !rawLine.isEmpty else { continue }
            // 顶层键必须以非空白开头；空白开头是上一键的子项。
            guard let first = rawLine.first, !first.isWhitespace, first != "#" else { continue }
            guard let colon = rawLine.firstIndex(of: ":") else { continue }
            let key = String(rawLine[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(rawLine[rawLine.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            if let hash = value.firstIndex(of: "#") {
                value = String(value[..<hash]).trimmingCharacters(in: .whitespaces)
            }
            if (value.hasPrefix("'") && value.hasSuffix("'")) || (value.hasPrefix("\"") && value.hasSuffix("\"")) {
                if value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            }
            if key == "title" || key == "theme" || key == "url" || key == "language" {
                out[key] = value
            }
        }
        return out
    }

    /// 目录名 / 标题 → 可用作域名与目录名的 slug（只留 a-z0-9 与连字符）。
    public static func slug(_ raw: String) -> String {
        var out = ""
        var lastDash = false
        for scalar in raw.lowercased().unicodeScalars {
            let ch = Character(scalar)
            if ch.isASCII && (ch.isLetter || ch.isNumber) {
                out.append(ch)
                lastDash = false
            } else if !out.isEmpty && !lastDash {
                out.append("-")
                lastDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty { out = "hexo-site" }
        if out.count > 40 { out = String(out.prefix(40)); while out.hasSuffix("-") { out.removeLast() } }
        return out
    }
}
