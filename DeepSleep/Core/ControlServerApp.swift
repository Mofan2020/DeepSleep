//
//  ControlServerApp.swift
//  Deep Sleep
//
//  应用里的 ControlServer 单例：把请求交给 ControlRouter。
//  单独放一个文件是为了让 ControlServer.swift 保持不依赖应用的服务层，
//  离线测试（scripts/test-control-server.swift）能只带上 socket 层编译。
//

import Foundation

extension ControlServer {
    static let shared = ControlServer(handler: { request in
        await ControlRouter.shared.handle(request)
    })
}
