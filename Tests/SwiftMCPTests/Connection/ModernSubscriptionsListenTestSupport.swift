#if Server
import Foundation
import HTTPTypes
@testable import SwiftMCP

/// Withholds the first listen response, including its acknowledgement, while
/// allowing successor filters through the real HTTP/SSE server and client.
final class DelayedListenAcknowledgementEngine: MCPHTTPEngine, Sendable {
    let transport = HTTPSSETransport(server: PushFixtureServer(), host: "127.0.0.1", port: 0)
    let firstListen = StartGate()
    private let requests = HTTPTransportBox(0)
    private let holdFirstListen: Bool

    init(holdFirstListen: Bool = true) {
        self.holdFirstListen = holdFirstListen
    }

    var configuredHost: String { transport.configuredHost }
    var configuredPort: Int { transport.configuredPort }
    var listenCount: Int { requests.value }

    func maxBodySize(for head: HTTPRequest) -> Int {
        transport.maxBodySize(for: head)
    }

    func handle(head: HTTPRequest, bodyStream: AsyncStream<Data>) async -> EngineResponse {
        let response = await transport.handle(head: head, bodyStream: bodyStream)
        if head.headerFields[.mcpMethod] == "subscriptions/listen" {
            var count = 0
            requests.modify {
                $0 += 1
                count = $0
            }
            if count == 1 && holdFirstListen {
                await firstListen.pass()
            }
        }
        return response
    }

    func registerConnection(
        _ connection: any SSEConnection, for registration: SSERegistration
    ) async -> SSEConnectionToken? {
        await transport.registerConnection(connection, for: registration)
    }

    func connectionDisconnected(_ token: SSEConnectionToken) async {
        await transport.connectionDisconnected(token)
    }
}

final class ListenResourceRecorder: MCPServerProxyResourceNotificationHandling, Sendable {
    private let received = HTTPTransportBox<Set<URL>>([])

    var uris: Set<URL> { received.value }

    func mcpServerProxy(_ proxy: MCPServerProxy, resourceUpdatedAt uri: URL) async {
        received.modify { $0.insert(uri) }
    }
}

/// A line server with one subscribable resource and a tool that reports it changed.
@MCPServer(name: "ListenReorder", version: "1.0")
actor ListenReorderTestServer {
    static let statusURI = URL(string: "reorder://status")!

    /// A subscribable resource.
    @MCPResource("reorder://status")
    func status() -> String {
        "ok"
    }

    /// Reports that the status resource changed.
    @MCPTool(description: "Reports that the status resource changed")
    func touch() async throws {
        try await Session.current?.sendResourceUpdated(uri: Self.statusURI)
    }
}

/// Sits between a client and an in-process line server and holds the first
/// `subscriptions/listen` back. If a second listen arrives meanwhile, the
/// server handles it first and the held one only after the second was
/// acknowledged: a line server applying two listens in the opposite order.
/// Otherwise the held listen goes on after `holdTimeout`.
final class ReorderingListenRelay: @unchecked Sendable {
    /// The client end — hand this to the proxy's line peer.
    let clientTransport: LoopbackTransport
    private let loopback: InProcessServerLoopback
    private let lock = NSLock()
    private var held: JSONRPCMessage?
    private var releaseAfterAcknowledgement = false
    private var listens = 0
    private var tasks: [Task<Void, Never>] = []

    init(server: any MCPServer & Sendable, holdTimeout: UInt64 = 500_000_000) {
        let pair = LoopbackTransport.pair()
        clientTransport = pair.client
        let relay = pair.server
        loopback = InProcessServerLoopback(server: server)
        loopback.start()
        let upstream = loopback.clientTransport
        tasks.append(Task { [weak self] in
            do {
                for try await message in relay.makeInboundStream() {
                    guard let self, self.isListen(message) else {
                        try upstream.send(message)
                        continue
                    }
                    if self.holdFirstListen(message) {
                        Task {
                            try? await Task.sleep(nanoseconds: holdTimeout)
                            self.forwardHeld(to: upstream, ifWaitingForAcknowledgement: false)
                        }
                    } else {
                        try upstream.send(message)
                    }
                }
            } catch {}
        })
        tasks.append(Task { [weak self] in
            do {
                for try await message in upstream.makeInboundStream() {
                    try relay.send(message)
                    if case .notification(let notification) = message,
                       notification.method == "notifications/subscriptions/acknowledged" {
                        self?.forwardHeld(to: upstream, ifWaitingForAcknowledgement: true)
                    }
                }
            } catch {}
        })
    }

    /// The number of listen requests the client sent.
    var listenCount: Int {
        lock.withLock { listens }
    }

    func stop() async {
        tasks.forEach { $0.cancel() }
        clientTransport.close()
        _ = await loopback.stop()
    }

    private func isListen(_ message: JSONRPCMessage) -> Bool {
        if case .request(let request) = message {
            return request.method == "subscriptions/listen"
        }
        return false
    }

    /// Returns `true` when `message` is the first listen and is now held.
    private func holdFirstListen(_ message: JSONRPCMessage) -> Bool {
        lock.withLock {
            listens += 1
            if listens == 1 {
                held = message
                return true
            }
            if held != nil {
                releaseAfterAcknowledgement = true
            }
            return false
        }
    }

    private func forwardHeld(to upstream: LoopbackTransport, ifWaitingForAcknowledgement: Bool) {
        let message: JSONRPCMessage? = lock.withLock {
            guard releaseAfterAcknowledgement == ifWaitingForAcknowledgement else { return nil }
            defer { held = nil }
            return held
        }
        if let message {
            try? upstream.send(message)
        }
    }
}
#endif
