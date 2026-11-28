import AppKit
import Foundation

/// 打开 Hermes 的 Web 面板。
///
/// `hermes dashboard` 已经废弃，现在只有 `hermes webapp` 能用（新版
/// Hermes 才有这个子命令），所以这里先确认目标可执行文件确实支持它，
/// 不支持就明说版本太旧，而不是闷头跑出一个「未知命令」。
enum HermesWebAppError: LocalizedError {
    case notFound
    case unsupportedVersion(path: String, detail: String)
    case launchFailed(String)

    var errorDescription: String? {
        switch self {
        case .notFound:
            return "没找到 hermes 可执行文件"
        case .unsupportedVersion(let path, let detail):
            return "这个 hermes 不支持 webapp（需要新版）：\(path)\n\(detail)"
        case .launchFailed(let detail):
            return "启动 hermes 失败：\(detail)"
        }
    }
}

enum HermesWebApp {

    /// 找 hermes 可执行文件。
    ///
    /// 按「装在哪」列几个常见位置，再看 PATH。找到第一个就返回。
    static func locate() -> URL? {
        var candidates: [URL] = []

        let home = FileManager.default.homeDirectoryForCurrentUser
        candidates.append(home.appendingPathComponent(".hermes/hermes-agent/venv/bin/hermes"))
        candidates.append(home.appendingPathComponent(".local/bin/hermes"))
        candidates.append(home.appendingPathComponent(".hermes/bin/hermes"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/hermes"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/hermes"))

        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }

        // PATH 里再找一遍。
        let searchPaths = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
        for directory in searchPaths {
            let path = URL(fileURLWithPath: directory).appendingPathComponent("hermes")
            if FileManager.default.isExecutableFile(atPath: path.path) {
                return path
            }
        }
        return nil
    }

    /// 这个 hermes 有没有 webapp 子命令。
    ///
    /// 跑 `hermes webapp --help`：新版会打印用法并以 0 退出，旧版会报
    /// 「no such command」并以非 0 退出。
    static func supportsWebApp(at url: URL) -> Bool {
        let process = Process()
        process.executableURL = url
        process.arguments = ["webapp", "--help"]
        let pipes = Pipe()
        process.standardOutput = pipes
        process.standardError = pipes
        do {
            try process.run()
        } catch {
            return false
        }
        let data = pipes.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        let text = (String(data: data, encoding: .utf8) ?? "").lowercased()
        return text.contains("webapp") || text.contains("usage")
    }

    /// 打开面板。
    ///
    /// `hermes webapp` 会把 gateway 拉起来并打开浏览器，进程会一直活着，
    /// 所以不等它退出，启动成功就返回。
    @discardableResult
    static func openDashboard() async throws -> URL {
        guard let binary = locate() else {
            throw HermesWebAppError.notFound
        }
        guard supportsWebApp(at: binary) else {
            throw HermesWebAppError.unsupportedVersion(path: binary.path,
                                                       detail: "hermes webapp --help 没有正常返回")
        }

        let process = Process()
        process.executableURL = binary
        process.arguments = ["webapp"]
        let pipes = Pipe()
        process.standardOutput = pipes
        process.standardError = pipes
        do {
            try process.run()
        } catch {
            throw HermesWebAppError.launchFailed(error.localizedDescription)
        }
        return binary
    }

    // MARK: - 快捷方式

    /// 快捷方式放哪。
    static func applicationsDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
    }

    /// 快捷方式的 app 名字。
    static func shortcutName() -> String {
        "Hermes Web"
    }

    /// 快捷方式文件在不在。
    static func shortcutExists() -> Bool {
        FileManager.default.fileExists(atPath: shortcutURL().path)
    }

    static func shortcutURL() -> URL {
        applicationsDirectory()
            .appendingPathComponent(shortcutName(), isDirectory: true)
            .appendingPathExtension("app")
    }

    /// 在 `~/Applications` 建一个 .app，双击就能打开面板。
    ///
    /// 里面是一个 shell 脚本，exec 真正的 hermes。**路径写死成找到的那个
    /// 位置**：快捷方式就是给「不想每次都找」用的，运行时再定位反而可能
    /// 定位到另一个版本。
    @discardableResult
    static func createShortcut() throws -> URL {
        guard let binary = locate() else {
            throw HermesWebAppError.notFound
        }
        guard supportsWebApp(at: binary) else {
            throw HermesWebAppError.unsupportedVersion(path: binary.path,
                                                       detail: "hermes webapp --help 没有正常返回")
        }

        let app = shortcutURL()
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        let resources = contents.appendingPathComponent("Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)

        // 可执行脚本。路径带引号，目录里有空格也能跑。
        let launcher = macOS.appendingPathComponent(shortcutName())
        let script = """
        #!/bin/sh
        # 由 Deep Sleep 生成：打开 Hermes 的 Web 面板。
        exec "\(binary.path)" webapp
        """
        try script.write(to: launcher, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        let info: [String: Any] = [
            "CFBundleName": shortcutName(),
            "CFBundleDisplayName": shortcutName(),
            "CFBundleExecutable": shortcutName(),
            "CFBundleIdentifier": "com.skyc8266.deepsleep.hermesweb",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "26.0",
            "NSHighResolutionCapable": true
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: info,
                                                      format: .xml,
                                                      options: 0)
        try data.write(to: contents.appendingPathComponent("Info.plist"))

        return app
    }

    /// 删掉快捷方式。
    static func removeShortcut() throws {
        let url = shortcutURL()
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }
}
