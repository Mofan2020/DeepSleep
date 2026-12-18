//
//  DevToolsManagedBlocks.swift
//  Deep Sleep
//
//  /etc/hosts 托管区块、~/.zshrc 托管区块与 PEM 拆分。纯函数，方便单独测试。
//

import Foundation

// MARK: - Hosts 托管区块

public enum DevToolsHostsBlock {

    public static let startMarker = "# >>> DeepSleep DevTools >>>"
    public static let endMarker = "# <<< DeepSleep DevTools <<<"

    /// 把域名列表写进托管区块；已有区块则替换，`domains` 为空则删除区块。
    public static func apply(to content: String, domains: [String]) -> String {
        let cleaned = domains
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        let unique = cleaned.filter { seen.insert($0).inserted }

        var lines = content.components(separatedBy: "\n")
        // 删除旧区块（允许行尾有多余空白）
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == startMarker }),
           let end = lines[start...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == endMarker }) {
            lines.removeSubrange(start...end)
        }
        // 去掉删除后留下的连续空行
        while lines.count > 1, lines.last == "", lines[lines.count - 2] == "" {
            lines.removeLast()
        }
        if unique.isEmpty {
            return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + (lines.isEmpty ? "" : "\n")
        }
        var block = [startMarker]
        for domain in unique {
            block.append("127.0.0.1 \(domain)")
        }
        block.append(endMarker)
        // 移除末尾空行后追加
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append(contentsOf: block)
        return lines.joined(separator: "\n") + "\n"
    }

    public static func domains(in content: String) -> [String] {
        var lines = content.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == startMarker }),
              let end = lines[start...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == endMarker }) else {
            return []
        }
        var result: [String] = []
        for line in lines[(start + 1)..<end] {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            result.append(contentsOf: parts.dropFirst())
        }
        return result
    }
}

// MARK: - zsh 托管区块

public enum DevToolsZshBlock {

    public static let startMarker = "# >>> DeepSleep DevTools >>>"
    public static let endMarker = "# <<< DeepSleep DevTools <<<"

    public static func apply(to content: String, binDirectory: String?) -> String {
        var lines = content.components(separatedBy: "\n")
        if let start = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == startMarker }),
           let end = lines[start...].firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == endMarker }) {
            lines.removeSubrange(start...end)
        }
        while lines.count > 1, lines.last == "", lines[lines.count - 2] == "" {
            lines.removeLast()
        }
        guard let binDirectory, !binDirectory.isEmpty else {
            return lines.joined(separator: "\n").trimmingCharacters(in: .newlines) + (lines.isEmpty ? "" : "\n")
        }
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if !lines.isEmpty { lines.append("") }
        lines.append(startMarker)
        lines.append("export PATH=\"\(binDirectory):$PATH\"")
        lines.append(endMarker)
        return lines.joined(separator: "\n") + "\n"
    }

    public static func containsBlock(_ content: String) -> Bool {
        content.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespaces) == startMarker }
    }
}


// MARK: - PEM 拆分

public enum DevToolsPEM {

    /// 把证书与私钥混在一起的 PEM 拆成两段。返回的每段都保留首尾标记与换行。
    public static func split(_ pem: String) -> (certificate: String?, privateKey: String?) {
        var certificate: String?
        var key: String?
        let lines = pem.components(separatedBy: "\n")
        var collecting: [String] = []
        var currentKind: String?
        func flush() {
            guard let kind = currentKind, !collecting.isEmpty else { return }
            let block = collecting.joined(separator: "\n") + "\n"
            if kind.contains("CERTIFICATE") {
                certificate = block
            } else if kind.contains("PRIVATE KEY") {
                key = block
            }
            collecting = []
            currentKind = nil
        }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("-----BEGIN ") {
                flush()
                currentKind = trimmed
                collecting = [trimmed]
            } else if trimmed.hasPrefix("-----END ") {
                if currentKind != nil { collecting.append(trimmed) }
                flush()
            } else if currentKind != nil {
                collecting.append(line)
            }
        }
        flush()
        return (certificate, key)
    }
}
