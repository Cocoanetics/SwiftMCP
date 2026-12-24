//
//  RequestContextHTTPTests.swift
//  SwiftMCP
//
//  What the context of a message tells server code about the HTTP request it
//  arrived in: the exposed header fields and the TCP peer, of this request alone.
//

#if Server
import Foundation
import HTTPTypes
import NIOCore
import Testing
@testable import SwiftMCP

/// Keeps the contexts its handlers run in.
@MCPServer(name: "ContextKeeper")
final class ContextKeeper: Sendable {
    private let kept = HTTPTransportBox<[RequestContext]>([])
    private let callers = HTTPTransportBox<[String: String]>([:])
    private let meeting: Meeting
    private let inner: ContextKeeper?

    /// - Parameters:
    ///   - callers: How many calls of ``meet(caller:)`` wait for each other.
    ///   - inner: The server ``callInner()`` calls.
    init(callers: Int = 1, inner: ContextKeeper? = nil) {
        meeting = Meeting(size: callers)
        self.inner = inner
    }

    var contexts: [RequestContext] { kept.value }

    /// The forwarded address and the peer each caller of ``meet(caller:)`` was seen with.
    var seen: [String: String] { callers.value }

    @MCPTool(description: "Keeps the context of the call")
    func keep() {
        kept.modify { $0.append(RequestContext.current) }
    }

    @MCPTool(description: "Looks at the context once every caller is here")
    func meet(caller: String) async {
        await meeting.join()
        let forwarded = RequestContext.current.httpHeader("X-Forwarded-For") ?? "nobody"
        let peer = RequestContext.current.peerAddress ?? "nowhere"
        callers.modify { $0[caller] = "\(forwarded) via \(peer)" }
    }

    @MCPTool(description: "Has another server in this process handle a call")
    func callInner() async {
        guard let inner else { return }
        // As an in-process transport does: its tasks inherit those of the tool.
        await Task { _ = await inner.handleMessage(.call("keep")) }.value
    }

    func handleRootsListChanged() async {
        kept.modify { $0.append(RequestContext.current) }
    }
}

/// Lets its members go on once all of them have joined.
private actor Meeting {
    private let size: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(size: Int) { self.size = size }

    func join() async {
        guard waiting.count + 1 < size else {
            waiting.forEach { $0.resume() }
            waiting = []
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}

private extension JSONRPCMessage {
    static func call(_ tool: String, arguments: JSONDictionary = [:]) -> JSONRPCMessage {
        .request(id: 2, method: "tools/call", params: ["name": .string(tool), "arguments": .object(arguments)])
    }
}

private extension HTTPField.Name {
    static let forwardedFor = Self("X-Forwarded-For")!
    static let apiKey = Self("X-API-Key")!
}

@Suite("RequestContext over HTTP", .timeLimit(.minutes(1)))
struct RequestContextHTTPTests {
    /// Sends `message` to `transport` in its own HTTP request, and waits for the reply.
    private static func post(
        _ message: JSONRPCMessage, to transport: HTTPSSETransport, path: String = "/mcp", session: Session,
        headerFields: HTTPFields = [:], peerAddress: String? = nil
    ) async throws {
        var fields = headerFields
        fields[.accept] = "application/json, text/event-stream"
        fields[.mcpProtocolVersion] = "2025-11-25"
        fields[.mcpSessionID] = await session.id.uuidString
        let exchange = await InMemoryHTTPServerAdapter(engine: transport).send(
            method: .post, path: path, headerFields: fields,
            body: try HTTPTransportTestHelpers.encode(message), peerAddress: peerAddress)
        #expect(exchange.status.kind == .successful)
        if case .sse(let stream) = exchange.body {
            for await _ in stream {}
        }
    }

    private static func initializedSession(on transport: HTTPSSETransport) async -> Session {
        let session = await transport.sessionManager.session(id: UUID())
        await session.markInitializeRequestReceived()
        return session
    }

    @Test("A tool call sees the forwarding headers and the peer of its request", arguments: [false, true])
    func toolCall(decoupled: Bool) async throws {
        let server = ContextKeeper()
        let transport = decoupled ? HTTPSSETransport() : HTTPSSETransport(server: server)
        if decoupled { transport.connect(to: MCPServerDispatcher(server: server)) }

        var fields: HTTPFields = [.userAgent: "TestClient/1.0"]
        fields.append(HTTPField(name: .forwardedFor, value: "203.0.113.7"))
        fields.append(HTTPField(name: .forwardedFor, value: "198.51.100.2"))
        try await Self.post(
            .call("keep"), to: transport, session: await Self.initializedSession(on: transport),
            headerFields: fields, peerAddress: "127.0.0.1")

        let context = try #require(server.contexts.first)
        #expect(context.peerAddress == "127.0.0.1")
        #expect(context.httpHeader("x-forwarded-for") == "203.0.113.7, 198.51.100.2")
        #expect(context.httpHeaders?[.userAgent] == "TestClient/1.0")
        #expect(context.httpHeader("Host") == "memory")
        #expect(context.httpHeader("not a name") == nil)
    }

    @Test("Credentials and unknown headers are withheld")
    func withheldHeaders() async throws {
        let server = ContextKeeper()
        let transport = HTTPSSETransport(server: server)
        let session = await Self.initializedSession(on: transport)
        let fields: HTTPFields = [
            .authorization: "Bearer secret", .proxyAuthorization: "Basic secret", .cookie: "login=secret",
            .apiKey: "secret", .forwardedFor: "203.0.113.7"
        ]
        try await Self.post(.call("keep"), to: transport, session: session, headerFields: fields)

        let headers = try #require(server.contexts.first?.httpHeaders)
        #expect(Set(headers.map(\.name)) == [.forwardedFor, HTTPField.Name("Host")!])

        // Naming a field exposes it, but never one that is a credential by definition.
        transport.exposedRequestHeaders = [
            .authorization, .proxyAuthorization, .cookie, .mcpSessionID, .apiKey
        ]
        try await Self.post(.call("keep"), to: transport, session: session, headerFields: fields)
        #expect(server.contexts.last?.httpHeaders == [.apiKey: "secret"])
    }

    @Test("Requests of one session that run at the same time each see their own values")
    func concurrentRequests() async throws {
        let numbers = 1...8
        let server = ContextKeeper(callers: numbers.count)
        let transport = HTTPSSETransport(server: server)
        let session = await Self.initializedSession(on: transport)

        try await withThrowingTaskGroup(of: Void.self) { group in
            for number in numbers {
                group.addTask {
                    try await Self.post(
                        .call("meet", arguments: ["caller": .string("\(number)")]), to: transport, session: session,
                        headerFields: [.forwardedFor: "203.0.113.\(number)"], peerAddress: "192.0.2.\(number)")
                }
            }
            try await group.waitForAll()
        }

        #expect(server.seen.count == numbers.count)
        for number in numbers {
            #expect(server.seen["\(number)"] == "203.0.113.\(number) via 192.0.2.\(number)")
        }
    }

    @Test("Notifications and legacy SSE messages carry their request too", arguments: ["/mcp", "/messages"])
    func notifications(endpoint: String) async throws {
        let server = ContextKeeper()
        let transport = HTTPSSETransport(server: server)
        let session = await Self.initializedSession(on: transport)
        try await Self.post(
            .notification(method: "notifications/roots/list_changed"), to: transport,
            path: endpoint == "/mcp" ? endpoint : "\(endpoint)/\(session.id.uuidString)", session: session,
            headerFields: [.forwardedFor: "203.0.113.7"], peerAddress: "::1")

        let context = try #require(server.contexts.first)
        #expect(context.httpHeader("X-Forwarded-For") == "203.0.113.7")
        #expect(context.peerAddress == "::1")
    }

    @Test("Messages that did not arrive over HTTP have neither")
    func otherTransports() async throws {
        let server = ContextKeeper()
        _ = await server.handleMessage(.call("keep"))

        let context = try #require(server.contexts.first)
        #expect(context.httpHeaders == nil)
        #expect(context.peerAddress == nil)
    }

    @Test("A server that a tool calls in this process does not take over the tool's request")
    func innerServer() async throws {
        let inner = ContextKeeper()
        let transport = HTTPSSETransport(server: ContextKeeper(inner: inner))
        try await Self.post(
            .call("callInner"), to: transport, session: await Self.initializedSession(on: transport),
            headerFields: [.forwardedFor: "203.0.113.7"], peerAddress: "127.0.0.1")

        let context = try #require(inner.contexts.first)
        #expect(context.httpHeaders == nil)
        #expect(context.peerAddress == nil)
    }

    @Test("Over a socket the peer is the address the connection came from", .loopbackShared)
    func socketPeer() async throws {
        let server = ContextKeeper()
        let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport(server: server)
        do {
            let url = baseURL.appendingPathComponent("mcp")
            let (sessionID, _) = try await HTTPTransportTestHelpers.initializeSession(url: url)
            var request = try HTTPTransportTestHelpers.streamablePOSTRequest(
                url: url, message: .call("keep"), sessionID: sessionID)
            request.setValue("203.0.113.7", forHTTPHeaderField: "X-Forwarded-For")
            request.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
            _ = try await HTTPTransportTestHelpers.readFiniteSSEResponse(request)

            let context = try #require(server.contexts.first)
            #expect(context.peerAddress == "127.0.0.1")
            #expect(context.httpHeader("X-Forwarded-For") == "203.0.113.7")
            #expect(context.httpHeader("Host") == "127.0.0.1:\(transport.port)")
            #expect(context.httpHeader("Authorization") == nil)
            try await transport.stop()
        } catch {
            try? await transport.stop()
            throw error
        }
    }

    @Test("An IPv4 peer of an IPv6 listener has its IPv4 address")
    func mappedPeer() throws {
        #expect(try SocketAddress(ipAddress: "::ffff:127.0.0.1", port: 80).peerAddress == "127.0.0.1")
        #expect(try SocketAddress(ipAddress: "127.0.0.1", port: 80).peerAddress == "127.0.0.1")
        #expect(try SocketAddress(ipAddress: "::1", port: 80).peerAddress == "::1")
        #expect(try SocketAddress(unixDomainSocketPath: "/tmp/mcp.sock").peerAddress == nil)
    }

    @Test("A custom route sees the peer")
    func customRoute() async {
        let transport = HTTPSSETransport(server: ContextKeeper())
        transport.addRoute(.get, "/peer", handler: { .text($0.peerAddress ?? "nowhere") })
        let exchange = await InMemoryHTTPServerAdapter(engine: transport).send(
            method: .get, path: "/peer", peerAddress: "192.0.2.1")
        guard case .buffered(let body) = exchange.body else {
            Issue.record("expected a buffered reply, got \(exchange.body)")
            return
        }
        #expect(body == Data("192.0.2.1".utf8))
    }
}
#endif
