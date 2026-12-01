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
#endif
