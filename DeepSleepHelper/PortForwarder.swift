//
//  PortForwarder.swift
//  deepsleep-helper
//
//  在 127.0.0.1 上监听低端口（例如 80 / 443），把 TCP 字节原样转发到
//  本机高端口上以当前用户身份运行的 Web 服务器。TLS 由后端服务器终结，
//  助手只做四层转发，所以 SNI / Host 头都能原样到达。
//

import Foundation
import Network

final class PortForwarder {

    static let shared = PortForwarder()

    private let queue = DispatchQueue(label: "com.skyc8266.deepsleep.portforward")
    private var listeners: [NWListener] = []
    private var relays: [ObjectIdentifier: ForwardRelay] = [:]
    private var activeRules: [(external: UInt16, internal: UInt16)] = []

    private init() {}

    var listenerCount: Int {
        queue.sync { listeners.count }
    }

    /// 应用新的转发规则（`80=8080,443=8443`）。返回 nil 表示成功，否则是错误描述。
    func apply(rules raw: String) -> String? {
        var parsed: [(external: UInt16, internal: UInt16)] = []
        for piece in raw.split(separator: ",") {
            let trimmed = piece.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            let parts = trimmed.split(separator: "=")
            guard parts.count == 2,
                  let external = UInt16(parts[0]),
                  let internalPort = UInt16(parts[1]),
                  external > 0, internalPort > 0 else {
                return "非法的转发规则：\(trimmed)"
            }
            parsed.append((external, internalPort))
        }

        return queue.sync {
            tearDownLocked()
            var failures: [String] = []
            for rule in parsed {
                do {
                    let parameters = NWParameters.tcp
                    parameters.allowLocalEndpointReuse = true
                    parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback),
                                                               port: NWEndpoint.Port(rawValue: rule.external)!)
                    let listener = try NWListener(using: parameters)
                    listener.newConnectionHandler = { [weak self] connection in
                        self?.accept(connection, target: rule.internal)
                    }
                    listener.stateUpdateHandler = { state in
                        if case .failed(let error) = state {
                            FileHandle.standardError.write(Data("port-forward \(rule.external) failed: \(error.localizedDescription)\n".utf8))
                        }
                    }
                    listener.start(queue: queue)
                    listeners.append(listener)
                } catch {
                    failures.append("监听 \(rule.external) 失败：\(error.localizedDescription)")
                }
            }
            activeRules = parsed
            if !failures.isEmpty {
                tearDownLocked()
                return failures.joined(separator: "；")
            }
            return nil
        }
    }

    private func accept(_ client: NWConnection, target: UInt16) {
        let upstream = NWConnection(host: "127.0.0.1",
                                    port: NWEndpoint.Port(rawValue: target)!,
                                    using: .tcp)
        let relay = ForwardRelay(client: client, upstream: upstream) { [weak self] done in
            self?.relays.removeValue(forKey: ObjectIdentifier(done))
        }
        relays[ObjectIdentifier(relay)] = relay
        relay.start(queue: queue)
    }

    private func tearDownLocked() {
        for listener in listeners { listener.cancel() }
        listeners.removeAll()
        for relay in relays.values { relay.close() }
        relays.removeAll()
    }
}

private final class ForwardRelay {
    let client: NWConnection
    let upstream: NWConnection
    private let onClose: (ForwardRelay) -> Void
    private var closed = false

    init(client: NWConnection, upstream: NWConnection, onClose: @escaping (ForwardRelay) -> Void) {
        self.client = client
        self.upstream = upstream
        self.onClose = onClose
    }

    func start(queue: DispatchQueue) {
        client.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
        }
        upstream.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.close() }
        }
        client.start(queue: queue)
        upstream.start(queue: queue)
        pump(from: client, to: upstream, queue: queue)
        pump(from: upstream, to: client, queue: queue)
    }

    private func pump(from: NWConnection, to: NWConnection, queue: DispatchQueue) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                to.send(content: data, completion: .contentProcessed { _ in })
            }
            if isComplete || error != nil {
                self.close()
                return
            }
            self.pump(from: from, to: to, queue: queue)
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        client.cancel()
        upstream.cancel()
        onClose(self)
    }
}
