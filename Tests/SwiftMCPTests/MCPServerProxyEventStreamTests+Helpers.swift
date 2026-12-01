#if Client
import Foundation
import Testing
@testable import SwiftMCP

extension MCPServerProxyEventStreamTests {
    func makeStreamServer() -> FakeLineServer {
        // events/stream stays open until a test pushes its notifications and reply.
        makeModernServer { request in
            request.method == MCPEventsExtension.streamMethod ? nil : FakeLineServer.ok(request, [:])
        }
    }

    func connectedProxy(_ fake: FakeLineServer) async -> MCPServerProxy {
        let proxy = await makeModernProxy(fake, preference: .modern)
        try? await proxy.establishConnection(clientName: "t", clientVersion: "1")
        return proxy
    }

    static func notification(_ method: String, _ id: JSONRPCID, _ params: JSONDictionary = [:]) -> JSONRPCMessage {
        var params = params
        params["_meta"] = .object([MCPMetaKey.subscriptionId: value(id)])
        return .notification(method: method, params: .object(params))
    }

    static func finalResult(_ id: JSONRPCID) -> JSONRPCMessage {
        .response(id: id, result: .object([
            "resultType": .string("complete"),
            "_meta": .object([MCPMetaKey.subscriptionId: value(id)])
        ]))
    }

    static func occurrence(_ eventID: String, cursor: String) -> JSONDictionary {
        [
            "eventId": .string(eventID),
            "name": .string("ci.failed"),
            "timestamp": .string("2026-11-28T12:00:00Z"),
            "data": .object([:]),
            "cursor": .string(cursor)
        ]
    }

    static func value(_ id: JSONRPCID) -> JSONValue {
        switch id {
        case .integer(let value): return .integer(value)
        case .string(let value): return .string(value)
        }
    }

    static func eventIDs(_ elements: [EventStreamElement]) -> [String] {
        elements.compactMap { element in
            if case .event(let occurrence) = element { return occurrence.eventId }
            return nil
        }
    }
}

func collect(_ stream: AsyncThrowingStream<EventStreamElement, Error>) async throws -> [EventStreamElement] {
    var elements: [EventStreamElement] = []
    for try await element in stream {
        elements.append(element)
    }
    return elements
}

/// Polls `condition` for up to ten seconds.
func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<2000 {
        if condition() { return }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    Issue.record("condition not met in time")
}

extension FakeLineServer {
    func notifications(_ method: String) -> [JSONRPCMessage.JSONRPCNotificationData] {
        received.compactMap { message in
            if case .notification(let notification) = message, notification.method == method { return notification }
            return nil
        }
    }
}

extension MCPServerProxy {
    var eventStreamRouteCount: Int {
        eventStreamRoutes.count
    }

    /// Puts the proxy in a negotiated modern HTTP state on `session`, skipping
    /// the handshake.
    func useModernHTTPForTesting(_ session: MCPProxyHTTPSession) {
        httpSession = session
        negotiatedEra = .modern
        modernProtocolVersion = MCPProtocolVersion.modern
    }

    /// Injects an HTTP session while retaining the real legacy handshake.
    func useLegacyHTTPForTesting(_ session: MCPProxyHTTPSession) {
        httpSession = session
        eraPreference = .legacy
    }

    func useLineTransportForTesting(_ transport: any JSONRPCMessageTransport) {
        lineTransport = transport
    }
}

/// A line transport whose inbound stream has already ended but which still
/// accepts sends, recording them.
final class SilentOpenTransport: JSONRPCMessageTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [JSONRPCMessage] = []

    var sent: [JSONRPCMessage] {
        lock.withLock { messages }
    }

    func send(_ message: JSONRPCMessage) throws {
        lock.withLock { messages.append(message) }
    }

    func close() {}

    func makeInboundStream() -> AsyncThrowingStream<JSONRPCMessage, Error> {
        AsyncThrowingStream { $0.finish() }
    }
}
#endif
