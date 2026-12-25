//
//  ListChangesBeforeFirstMessageTests.swift
//  SwiftMCP
//
//  A client on a TCP or Unix socket has a session from the moment it connects, so a
//  broadcast finds it before it has sent anything. It asked for nothing until then.
//

#if Server && Client && !os(Windows)
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

/// Answers every request itself, `initialize` included, as a relay to another server does.
private struct AnsweringServer: MCPServer, Sendable {
    let serverName = "Answering"
    let serverVersion = "1.0"
    let serverDescription: String? = nil

    func handleMessage(_ message: JSONRPCMessage) async -> JSONRPCMessage? {
        message.id.map { .response(id: $0, result: [:]) }
    }
}

/// A client on a socket that reads the wire itself, and the sessions of its server.
private struct SocketClient {
    enum Socket: CaseIterable {
        case unix
        #if canImport(Network)
        case tcp
        #endif
    }

    /// Who answers the client's requests.
    enum Answerer: CaseIterable {
        case swiftMCP, ownServer, ownDispatcher
    }

    let transport: any Transport
    let sessions: SessionManager
    private let line: LineConnectionTransport
    private var inbound: AsyncThrowingStream<JSONRPCMessage, Error>.AsyncIterator
    private var lastID = 0

    /// Connects to a new transport, and waits until that has a session for the client.
    init(_ socket: Socket, to answerer: Answerer, in directory: SocketDirectory) async throws {
        let connection: any StdioConnection
        let diagnostics: () async -> TransportDiagnostics
        let server: any MCPServer = answerer == .swiftMCP ? Calculator() : AnsweringServer()
        switch socket {
        case .unix:
            let unix = answerer == .ownDispatcher
                ? UnixSocketTransport(path: directory.socket)
                : UnixSocketTransport(server: server, path: directory.socket)
            if answerer == .ownDispatcher { unix.connect(to: BarrierDispatcher()) }
            try await unix.start()
            connection = UnixSocketClientConnection(path: directory.socket)
            (transport, sessions, diagnostics) = (unix, unix.sessionManager, unix.diagnostics)
        #if canImport(Network)
        case .tcp:
            let name = "SwiftMCPTest-\(UUID().uuidString.prefix(8))"
            let tcp = answerer == .ownDispatcher
                ? TCPBonjourTransport(instanceName: name) : TCPBonjourTransport(server: server, instanceName: name)
            if answerer == .ownDispatcher { tcp.connect(to: BarrierDispatcher()) }
            try await tcp.start()
            while tcp.port == nil { try await Task.sleep(nanoseconds: 5_000_000) }
            connection = TCPConnection(
                config: MCPServerTcpConfig(host: "127.0.0.1", port: try #require(tcp.port), timeout: 5))
            (transport, sessions, diagnostics) = (tcp, tcp.sessionManager, tcp.diagnostics)
        #endif
        }
        try await connection.start()
        line = LineConnectionTransport(connection: connection)
        inbound = line.makeInboundStream().makeAsyncIterator()
        var hasSession = false
        while !hasSession {
            try await Task.sleep(nanoseconds: 5_000_000)
            let now = await diagnostics()
            hasSession = now.connections == 1 && now.sessionlessConnections == []
        }
    }

    func stop() async throws {
        line.close()
        try await transport.stop()
    }

    /// Reports the lists of tools, resources and prompts as changed to every client.
    func changeLists() async {
        await sessions.broadcastToolsListChanged()
        await sessions.broadcastResourcesListChanged()
        await sessions.broadcastPromptsListChanged()
    }

    /// Sends a request and returns the notifications that came before its answer: the line
    /// keeps its order, so these are all that the server sent until then.
    mutating func request(_ method: String, _ params: JSONDictionary = [:]) async throws -> [String] {
        lastID += 1
        try line.send(.request(id: lastID, method: method, params: .object(params)))
        var notifications: [String] = []
        while let message = try await inbound.next(), message.id != .integer(lastID) {
            notifications.append(message.method ?? "\(message)")
        }
        return notifications
    }
}

@Suite("List changes before a client's first message", .timeLimit(.minutes(1)))
struct ListChangesBeforeFirstMessageTests {
    private static let listChanges = ["tools", "resources", "prompts"].map { "notifications/\($0)/list_changed" }

    private static func withClient(
        _ socket: SocketClient.Socket, to answerer: SocketClient.Answerer,
        _ body: (inout SocketClient) async throws -> Void
    ) async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        var client = try await SocketClient(socket, to: answerer, in: directory)
        do {
            try await body(&client)
        } catch {
            try? await client.stop()
            throw error
        }
        try await client.stop()
    }

    @Test("A legacy client hears of them only after its first message, whoever answers it", needsSocketFiles,
          arguments: SocketClient.Socket.allCases, SocketClient.Answerer.allCases)
    private func legacyClient(socket: SocketClient.Socket, answerer: SocketClient.Answerer) async throws {
        try await Self.withClient(socket, to: answerer) { client in
            await client.changeLists()
            let early = try await client.request(
                "initialize", ["protocolVersion": .string(MCPProtocolVersion.latest)])
            #expect(early == [])

            await client.changeLists()
            #expect(try await client.request("ping") == Self.listChanges)
        }
    }

    @Test("A modern client that does not listen never hears of them", needsSocketFiles,
          arguments: SocketClient.Socket.allCases)
    private func modernClient(socket: SocketClient.Socket) async throws {
        let modern: JSONDictionary = [
            "_meta": .object([MCPMetaKey.protocolVersion: .string(MCPProtocolVersion.modern)])
        ]
        try await Self.withClient(socket, to: .swiftMCP) { client in
            for _ in 1...2 {
                await client.changeLists()
                let heard = try await client.request("tools/list", modern)
                #expect(heard == [])
            }
        }
    }

    @Test("An HTTP client that has only opened its event stream hears of them")
    func httpClient() async throws {
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1")
        let exchange = await InMemoryHTTPServerAdapter(engine: transport).send(
            method: .get, path: "/sse", headerFields: [.accept: "text/event-stream"])
        guard case .sse(let stream) = exchange.body else {
            Issue.record("expected an event stream, got \(exchange.status)")
            return
        }
        await transport.broadcastToolsListChanged()
        await transport.broadcastResourcesListChanged()
        await transport.broadcastPromptsListChanged()
        try await transport.stop()

        var text = ""
        for await chunk in stream { text += String(bytes: chunk, encoding: .utf8) ?? "" }
        let received = text.split(separator: "\n").compactMap { line in
            Self.listChanges.first { line.contains($0) }
        }
        #expect(received == Self.listChanges, "\(text)")
    }
}
#endif
