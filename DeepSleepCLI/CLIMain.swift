//
//  CLIMain.swift
//  deepsleep
//
//  Deep Sleep 命令行入口：解析参数、把请求交给 CLIClient、按退出码退出。
//  纯逻辑在 CLICore.swift，socket 在 CLIClient.swift，测试通过 swiftc 编译
//  前两份来验证。
//

import Foundation
import Darwin

private func writeOut(_ text: String) {
    FileHandle.standardOutput.write(Data((text + "\n").utf8))
}

private func writeErr(_ text: String) {
    FileHandle.standardError.write(Data(("deepsleep: " + text + "\n").utf8))
}

@main
struct CLIMain {

    static func main() {
        setvbuf(stdout, nil, _IONBF, 0)
        do {
            let raw = Array(CommandLine.arguments.dropFirst())
            let (globals, tokens) = try CLIGlobals.parse(raw)

            if globals.help {
                writeOut(CLIUsage.help(topic: tokens.first))
                exit(0)
            }
            if globals.version {
                writeOut(CLIUsage.version)
                exit(0)
            }

            let resolved = try CLIPlanBuilder.resolve(tokens)
            switch resolved {
            case .help(let topic):
                writeOut(CLIUsage.help(topic: topic))
            case .version:
                writeOut(CLIUsage.version)
            case .methods(let filter):
                writeOut(CLIUsage.methods(filter: filter, json: globals.json))
            case .describe(let method):
                guard let tool = ControlCatalog.tool(named: method) else {
                    throw CLIError.usage("未知控制方法：\(method)。运行 `deepsleep methods` 查看全部方法。")
                }
                writeOut(CLIUsage.describe(tool))
            case .control(let plan):
                let client = CLIClient(config: CLIClientConfig(
                    socketPath: ControlEndpoint.socketPath(),
                    appPath: globals.appPath,
                    timeout: globals.timeout,
                    launchIfNeeded: globals.launchIfNeeded
                ))
                switch client.call(method: plan.method, params: plan.params) {
                case .success(let value):
                    writeOut(CLIRenderer.render(plan: plan, result: value, json: globals.json))
                case .failure(let error):
                    writeErr(error.description)
                    exit(error.exitCode)
                }
            }
        } catch let error as CLIError {
            writeErr(error.description)
            exit(error.exitCode)
        } catch {
            writeErr(String(describing: error))
            exit(1)
        }
    }
}
