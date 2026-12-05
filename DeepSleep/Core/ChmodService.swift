//
//  ChmodService.swift
//  Deep Sleep
//
//  真正去改文件权限的地方：读权限、设权限、以及必要的提权。
//
//  为什么读权限不解析 `ls -l` / `stat` 的输出：
//    `ls -l` 的第一列在不同系统 / 不同语言环境下格式会变（macOS 还会给
//    ACL、扩展属性加后缀字母），靠切字符串拿权限位迟早出错。
//    FileManager 的 `.posixPermissions` 就是内核给的 st_mode 里那九位，
//    结构化、跨语言稳定 —— 这是本项目的铁律：**不拿命令输出当数据来源**。
//
//  提权为什么走 osascript 而不是特权助手：
//    改一个文件的权限是**一次性**操作，用户点一次授权框就能做完。
//    为此常驻一个特权助手不划算 —— 助手意味着要装、要装 root 拥有的
//    文件、要管它的生命周期。UpdateManager 装更新时也是这个思路：
//    一次性场景用 osascript `do shell script ... with administrator privileges`，
//    借系统的授权框，权限用完即弃。
//
//  提权时只做一件事：执行 `/bin/chmod <mode> <路径>`。
//    路径用 POSIX 单引号包起来（内部单引号按 '\'' 展开），空格、引号、
//    反斜杠都不会被 shell 拆开。命令本身不解析任何输出 —— 改完仍旧
//    用 FileManager 回读校验，权限位永远来自结构化 API。
//
//  这个文件不 import SwiftUI：它只管读与写，界面在 ChmodView 里。
//

import Foundation
import Darwin

// MARK: - 一次改动

/// 一次权限改动。撤销靠的就是它记下来的旧值。
struct ChmodChange: Equatable {

    /// 被改动的路径（已解析过软链接，与实际生效的对象一致）。
    let path: String
    /// 改之前的权限（st_mode 里的九位，含特殊位）。
    let previousMode: Int
    /// 改之后的权限。
    let newMode: Int
    /// 是否走了管理员授权。
    let wasElevated: Bool

    /// 人话描述，给界面与日志用。
    var describe: String {
        L10n.f("{0} 的权限 {1} → {2}",
               path,
               ChmodService.modeText(previousMode),
               ChmodService.modeText(newMode))
    }
}

// MARK: - 服务

/// 权限读写的唯一入口。
enum ChmodService {

    // MARK: - 读

    /// 读一个路径当前的权限（st_mode 的九位，含特殊位）。
    ///
    /// 读不到返回 nil —— 路径不存在、不是本地路径、或者没有读权限，
    /// 都是 nil。调用方要区分「读不到」和「读到 0」，所以不用 0 当失败值。
    ///
    /// 软链接会先解析到真实对象：chmod 改的是链接指向的那个文件，
    /// 读也必须读同一个，否则会出现「显示 755、实际改的是另一个文件」。
    static func readMode(at url: URL) -> Int? {
        let target = resolve(url)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: target.path),
              let number = attributes[.posixPermissions] as? NSNumber else {
            return nil
        }
        return number.intValue
    }

    /// 把权限数字渲染成给人看的形式（755 / 4755）。
    static func modeText(_ mode: Int) -> String {
        ChmodPermissions.fromMode(mode).octalString
    }

    // MARK: - 写

    /// 把 `url` 的权限改成 `mode`，并记下旧值以便撤销。
    ///
    /// 先用 FileManager 直接改 —— 大多数情况下（用户自己的文件）这就够了，
    /// 不需要任何授权弹窗。只有当前用户改不动时才向系统要一次管理员授权。
    static func apply(mode: Int, to url: URL) async throws -> ChmodChange {
        let target = resolve(url)
        guard let previous = readMode(at: target) else {
            throw ChmodError.unreadable(target.path)
        }

        var elevated = false
        do {
            try setMode(mode, on: target)
        } catch {
            // 不是权限问题就别去打扰用户要授权。
            guard requiresElevation(error) else {
                throw ChmodError.applyFailed(target.path, error.localizedDescription)
            }
            try await runElevated(mode: mode, path: target.path)
            elevated = true
        }

        // 回读校验：授权框点「好」不等于命令真的生效了，
        // 这里拿到的仍然是结构化权限位，不是命令输出。
        let actual = readMode(at: target) ?? mode
        guard actual == mode else {
            throw ChmodError.verificationFailed(
                target.path,
                modeText(mode),
                modeText(actual)
            )
        }

        return ChmodChange(
            path: target.path,
            previousMode: previous,
            newMode: actual,
            wasElevated: elevated
        )
    }

    /// 撤销一次改动：把权限改回 `change` 记下的旧值。
    ///
    /// 走的还是「先直接改，改不动再提权」这条路 —— 撤销时文件可能已经被
    /// 用户改过别的权限了，所以读回的值不一定是旧值，这里不检查。
    static func revert(_ change: ChmodChange) async throws {
        let target = URL(fileURLWithPath: change.path)
        do {
            try setMode(change.previousMode, on: target)
        } catch {
            guard requiresElevation(error) else {
                throw ChmodError.applyFailed(change.path, error.localizedDescription)
            }
            try await runElevated(mode: change.previousMode, path: change.path)
        }
    }

    // MARK: - 内部

    /// 直接设权限。用 FileManager 的属性 API，不碰 shell。
    private static func setMode(_ mode: Int, on url: URL) throws {
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: mode)],
            ofItemAtPath: url.path
        )
    }

    /// 解析软链接，让「读」与「改」落在同一个对象上。
    ///
    /// attributesOfItem 读的是链接本身的属性，而 chmod 改的是链接指向的
    /// 目标 —— 不统一的话会读出 755、改的却是另一个文件。
    private static func resolve(_ url: URL) -> URL {
        url.resolvingSymlinksInPath()
    }

    /// 这个错误是不是「当前用户改不动，需要管理员授权」。
    ///
    /// 只认权限类的错误码。路径不存在、磁盘满了这类错误弹授权框也没用，
    /// 不该去打扰用户。
    private static func requiresElevation(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == NSFileWriteNoPermissionError
                || nsError.code == NSFileWriteInvalidFileNameError
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(EACCES) || nsError.code == Int(EPERM)
        }
        return false
    }

    /// 走一次性管理员授权执行 chmod。
    ///
    /// 借系统的授权框（osascript），执行完授权即失效。
    /// 命令体只有一条 `/bin/chmod`，路径用单引号包住。
    private static func runElevated(mode: Int, path: String) async throws {
        let command = "/bin/chmod \(octalText(mode)) \(shellQuoted(path))"
        let output = try await runAppleScriptShell(command, context: path)
        // chmod 成功时不输出任何东西；有输出说明有警告。
        if !output.isEmpty {
            throw ChmodError.authorizationFailed(path, output)
        }
    }

    /// 用 osascript 执行一条 shell 命令，并请求管理员权限。
    ///
    /// 与 UpdateManager.runInstallerWithAdministratorPrivileges 同一路子：
    /// AppleScript 字符串里反斜杠与双引号都要转义，否则路径里的引号
    /// 会把整句话截断。context 只用来把失败信息说清楚是哪个路径。
    private static func runAppleScriptShell(_ command: String,
                                            context: String) async throws -> String {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let escaped = command
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let appleScript = "do shell script \"\(escaped)\" with administrator privileges"

                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", appleScript]

                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ChmodError.authorizationUnavailable(
                        error.localizedDescription))
                    return
                }

                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let output = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                if process.terminationStatus == 0 {
                    continuation.resume(returning: output)
                } else if output.contains("-128")
                            || output.localizedCaseInsensitiveContains("User canceled") {
                    continuation.resume(throwing: ChmodError.authorizationCancelled)
                } else {
                    continuation.resume(throwing: ChmodError.authorizationFailed(context, output))
                }
            }
        }
    }

    /// 权限数字 → 八进制文本（0755 / 4755 这种）。
    private static func octalText(_ mode: Int) -> String {
        String(format: "%o", mode)
    }

    /// POSIX 单引号转义：把值安全地包进单引号，内部的单引号用 '\'' 表示。
    ///
    /// 路径里有空格没问题；路径里有单引号也没问题 —— `'\''` 会先闭合、
    /// 插入一个字面单引号、再重新开启。
    static func shellQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

// MARK: - 错误

/// 权限操作的失败原因。每一项都带一句中文说明，界面直接显示。
enum ChmodError: Error, CustomStringConvertible {

    /// 读不到这个路径的权限（不存在 / 不是本地路径 / 没有读权限）。
    case unreadable(String)
    /// 授权框没能弹出来。
    case authorizationUnavailable(String)
    /// 用户自己取消了授权。
    case authorizationCancelled
    /// 授权通过了，但命令没成功。
    case authorizationFailed(String, String)
    /// 改权限失败（且不需要提权）。
    case applyFailed(String, String)
    /// 回读校验对不上：期望的值和实际值不一致。
    case verificationFailed(String, String, String)

    var description: String {
        switch self {
        case .unreadable(let path):
            return L10n.f("读不到 {0} 的权限，它可能已经不存在。", path)
        case .authorizationUnavailable(let reason):
            return L10n.f("无法请求管理员授权：{0}", reason)
        case .authorizationCancelled:
            return L10n.t("已取消管理员授权，权限没有改动。")
        case .authorizationFailed(let path, let reason):
            let detail = reason.isEmpty ? L10n.t("命令没有成功执行") : reason
            return L10n.f("改 {0} 的权限失败：{1}", path, detail)
        case .applyFailed(let path, let reason):
            return L10n.f("改 {0} 的权限失败：{1}", path, reason)
        case .verificationFailed(let path, let expected, let actual):
            return L10n.f("{0} 的权限没能变成 {1}，现在是 {2}。", path, expected, actual)
        }
    }
}
