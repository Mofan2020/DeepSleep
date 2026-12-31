//
//  ControlServer.swift
//  Deep Sleep
//
//  应用内的本地控制服务：监听 Unix domain socket，把 deepsleep-mcp（以及
//  以后其它本机进程）发来的 ControlRequest 交给 handler 执行，再把
//  ControlResponse 写回去。协议与路径约定见 Shared/ControlProtocol.swift。
//
//  安全约束：
//    - socket 文件权限 0600，只允许当前用户读写；
//    - 每个连接用 getpeereid 检查对端 uid，不等于当前用户就直接断开；
//    - 一个连接一帧请求、一帧响应，处理完即关闭。
//
//  并发：accept 在串行队列上，连接处理在并发队列上；handler 在主线程执行
//  （应用的服务都是 @MainActor），用信号量桥接。这样网络读写不占主线程。
//

import Foundation
import Darwin

final class ControlServer: @unchecked Sendable {

    private let handler: @Sendable (ControlRequest) async -> ControlResponse
    private let socketPath: String
    private let acceptQueue = DispatchQueue(label: "com.skyc8266.deepsleep.control.accept")
    private let workerQueue = DispatchQueue(label: "com.skyc8266.deepsleep.control.worker", attributes: .concurrent)

    private var listenerFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?

    /// 最近一次启动失败的原因（给状态展示与测试用）。
    private(set) var lastError: String?
    private(set) var isRunning = false

    init(socketPath: String = ControlEndpoint.socketPath(),
         handler: @escaping @Sendable (ControlRequest) async -> ControlResponse) {
        self.socketPath = socketPath
        self.handler = handler
    }

    deinit {
        stop()
    }

    /// 开始监听。已经在跑直接返回 true。
    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        let directory = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let fd = try UnixSocket.makeListener(at: socketPath, backlog: 16)
            // UnixSocket.makeListener 建的 socket 按 umask 来，这里明确收紧到只有自己能连。
            chmod(socketPath, 0o600)
            listenerFD = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
            source.setEventHandler { [weak self] in self?.acceptPending() }
            source.resume()
            acceptSource = source
            isRunning = true
            lastError = nil
            return true
        } catch {
            lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
            isRunning = false
            return false
        }
    }

    /// 停止监听并删掉 socket 文件。
    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        if listenerFD >= 0 {
            Darwin.close(listenerFD)
            listenerFD = -1
            unlink(socketPath)
        }
        isRunning = false
    }

    // MARK: - accept / serve

    private func acceptPending() {
        while true {
            let client = accept(listenerFD, nil, nil)
            guard client >= 0 else { return }
            if let credentials = UnixSocket.peerCredentials(client),
               credentials.uid != getuid() {
                // 不是当前用户的连接：直接断开。
                Darwin.close(client)
                continue
            }
            workerQueue.async { [weak self] in
                self?.serve(client)
            }
        }
    }

    private func serve(_ fd: Int32) {
        defer { Darwin.close(fd) }
        UnixSocket.setTimeout(fd, seconds: 15)

        let request: ControlRequest
        do {
            request = try UnixSocket.readFrame(fd, as: ControlRequest.self)
        } catch {
            return
        }

        let response = dispatch(request)
        UnixSocket.setTimeout(fd, seconds: 15)
        try? UnixSocket.sendFrame(fd, response)
    }

    /// 在后台线程等主线程上的 handler 跑完。
    private func dispatch(_ request: ControlRequest) -> ControlResponse {
        let semaphore = DispatchSemaphore(value: 0)
        var response: ControlResponse?
        let handler = self.handler
        Task { @MainActor in
            response = await handler(request)
            semaphore.signal()
        }
        // 大多数方法立即返回；少数要等扫描 / 网络请求，给 3 分钟。
        if semaphore.wait(timeout: .now() + 180) == .timedOut {
            return ControlResponse.failure(
                id: request.id,
                code: ControlErrorCode.failed,
                message: "操作超过 180 秒仍未返回，已放弃等待")
        }
        return response ?? ControlResponse.failure(
            id: request.id,
            code: ControlErrorCode.failed,
            message: "内部错误：没有生成响应")
    }
}
