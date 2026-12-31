//
//  test-control-server.swift
//  DeepSleep 回归测试
//
//  本地控制服务的 socket 往返：监听、socket 权限、长度前缀分帧、
//  handler 在主线程回调、失败响应带 code/message、连续多个连接、stop 后清理 socket 文件。
//  不经过应用的其他服务，handler 是测试里给的闭包。
//
//  客户端读写放在 detached 任务里：async main 在 await 时主线程才能跑
//  ControlServer 派到主线程的 handler，直接在主线程阻塞读会互相等死。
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

private func roundTrip(_ path: String, _ request: ControlRequest) async throws -> ControlResponse {
    try await Task.detached {
        let fd = try UnixSocket.connect(to: path, timeout: 3)
        defer { close(fd) }
        UnixSocket.setTimeout(fd, seconds: 3)
        try UnixSocket.sendFrame(fd, request)
        return try UnixSocket.readFrame(fd, as: ControlResponse.self)
    }.value
}

@main
struct ControlServerTests {
    static func main() async throws {
        // sockaddr_un 的路径上限是 104 字节，不能放 NSTemporaryDirectory 的长路径。
        let dir = URL(fileURLWithPath: "/tmp/ds-control-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let socketPath = dir.appendingPathComponent("control.sock").path
        defer { try? FileManager.default.removeItem(at: dir) }

        let server = ControlServer(socketPath: socketPath) { request in
            switch request.method {
            case "echo":
                return ControlResponse.success(id: request.id, result: .object(["params": request.params ?? .null]))
            case "fail":
                return ControlResponse.failure(id: request.id, code: ControlErrorCode.failed, message: "boom")
            default:
                return ControlResponse.failure(id: request.id, code: ControlErrorCode.unknownMethod, message: "unknown")
            }
        }
        check("服务启动", server.start())
        check("socket 文件存在", FileManager.default.fileExists(atPath: socketPath))
        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        check("socket 权限是 0600", mode == 0o600, String(mode, radix: 8))

        // 一次成功往返：参数原样带回来。
        do {
            let response = try await roundTrip(socketPath, ControlRequest(id: 7, method: "echo", params: .object(["x": .number(3)])))
            check("响应 id 对应请求", response.id == 7)
            check("响应 ok", response.ok)
            check("参数原样回传", response.result?["params"]?["x"] == .number(3))
        }

        // 失败响应带回 code 与 message。
        do {
            let response = try await roundTrip(socketPath, ControlRequest(id: 8, method: "fail"))
            check("失败响应 ok=false", !response.ok)
            check("失败响应带 message", response.error?.message == "boom")
            check("失败响应带 code", response.error?.code == ControlErrorCode.failed)
        }

        // 未知方法由服务原样交给 handler（路由不在这一层）。
        do {
            let response = try await roundTrip(socketPath, ControlRequest(id: 9, method: "nope"))
            check("未知方法返回失败", response.error?.code == ControlErrorCode.unknownMethod)
        }

        // 连续 8 个连接都要能处理（每个连接一帧）。
        var allOK = true
        for i in 0..<8 {
            let response = try await roundTrip(socketPath, ControlRequest(id: i + 100, method: "echo"))
            if !response.ok || response.id != i + 100 { allOK = false }
        }
        check("连续 8 个连接都成功", allOK)

        server.stop()
        check("stop 后 socket 文件被删掉", !FileManager.default.fileExists(atPath: socketPath))
        check("stop 后 isRunning 为 false", !server.isRunning)

        print("通过 \(passed)，失败 \(failed)")
        exit(failed == 0 ? 0 : 1)
    }
}
