#if Server
import Testing
import Foundation
import HTTPTypes
@testable import SwiftMCP

/// Reports whatever resource it is told to as updated, or its lists as changed, to the client
/// that calls it.
@MCPServer(name: "Touching", version: "1.0")
private actor TouchServer {
    /// A resource, so that the server supports subscriptions.
    @MCPResource("line://status")
    func status() -> String {
        "ok"
    }

    /// A prompt, so that the server has a list of them.
    @MCPPrompt
    func greeting() -> String {
        "Hello"
    }

    /// Reports a resource as updated.
    /// - Parameter uri: The resource's URI, percent-encoded.
    @MCPTool(description: "Reports a resource as updated")
    func touch(uri: String) async throws {
        try await Session.current?.sendResourceUpdated(uri: try #require(URL(string: uri)))
    }

    /// Reports all three lists as changed.
    @MCPTool(description: "Reports the lists as changed")
    func changeLists() async throws {
        try await Session.current?.sendToolListChanged()
        try await Session.current?.sendResourceListChanged()
        try await Session.current?.sendPromptListChanged()
    }
}

/// Answers its clients' subscription requests itself, as a relay to another server does, so
/// SwiftMCP never learns what a client subscribed to.
private struct RelayingServer: MCPServer, Sendable {
    /// Whether it also answers everything else itself, `initialize` included.
    let answersEverything: Bool
    let inner = TouchServer()

    let serverName = "Relaying"
    let serverVersion = "1.0"
    let serverDescription: String? = nil

    func handleMessage(_ message: JSONRPCMessage) async -> JSONRPCMessage? {
        guard case .request(let request) = message else {
            return nil
        }
        switch request.method {
        case "resources/subscribe", "subscriptions/listen":
            // The other server may report an update before this request is answered.
            await report("line://early")
        case "initialize" where answersEverything:
            await Session.current?.markInitializeRequestReceived()
            await Session.current?.setNegotiatedProtocolVersion(MCPProtocolVersion.latest)
        case "tools/call" where answersEverything && request.params?["name"] == "changeLists":
            try? await inner.changeLists()
        case "tools/call" where answersEverything:
            await report(request.params?["arguments"]?["uri"]?.stringValue ?? "")
        default:
            return await inner.handleMessage(message)
        }
        return .response(id: request.id, result: [:])
    }

    private func report(_ uri: String) async {
        guard let uri = URL(string: uri) else { return }
        try? await Session.current?.sendResourceUpdated(uri: uri)
    }
}

/// A line client that reads the wire itself: what it gets is what the server sent, where a proxy
/// would filter once more.
private struct LineClient {
    private let era: MCPClientEraPreference
    private let loopback: InProcessServerLoopback
    private var inbound: AsyncThrowingStream<JSONRPCMessage, Error>.AsyncIterator
    private var lastID = 0

    init(_ era: MCPClientEraPreference, server: any MCPServer & Sendable) async throws {
        self.era = era
        loopback = InProcessServerLoopback(server: server)
        inbound = loopback.clientTransport.makeInboundStream().makeAsyncIterator()
        loopback.start()
        if era == .legacy {
            try await request("initialize", ["protocolVersion": .string(MCPProtocolVersion.latest)])
        }
    }

    func stop() {
        let loopback = self.loopback
        LoopbackTeardown.run { _ = await loopback.stop() }
    }

    @discardableResult
    mutating func subscribe(_ uri: String) async throws -> [String] {
        guard era == .modern else {
            return try await request("resources/subscribe", ["uri": .string(uri)])
        }
        return try await listen(["resourceSubscriptions": .array([.string(uri)])])
    }

    mutating func unsubscribe(_ uri: String) async throws {
        guard era == .modern else {
            try await request("resources/unsubscribe", ["uri": .string(uri)])
            return
        }
        try await listen([:])
    }

    mutating func touch(_ uri: String) async throws -> [String] {
        try await request("tools/call", ["name": "touch", "arguments": .object(["uri": .string(uri)])])
    }

    mutating func changeLists() async throws -> [String] {
        try await request("tools/call", ["name": "changeLists", "arguments": .object([:])])
    }

    @discardableResult
    mutating func listen(_ filter: JSONDictionary) async throws -> [String] {
        try await request("subscriptions/listen", ["notifications": .object(filter)])
    }

    /// Sends a request and returns what was reported until its answer, the URIs of the updated
    /// resources and the methods for the changed lists: the line keeps its order, so this is all
    /// the server sent before that. A listen is answered by its acknowledgement.
    @discardableResult
    private mutating func request(_ method: String, _ params: JSONDictionary) async throws -> [String] {
        lastID += 1
        var params = params
        if era == .modern {
            params["_meta"] = .object([MCPMetaKey.protocolVersion: .string(MCPProtocolVersion.modern)])
        }
        try loopback.clientTransport.send(.request(id: lastID, method: method, params: .object(params)))

        var reported: [String] = []
        while let message = try await inbound.next() {
            if let method = message.method, method.hasSuffix("/updated") || method.hasSuffix("/list_changed") {
                reported.append(message.params?["uri"]?.stringValue ?? method)
            } else if message.id == .integer(lastID)
                        || message.params?["_meta"]?[MCPMetaKey.subscriptionId]?.intValue == lastID {
                #expect(message.error == nil)
                break
            }
        }
        return reported
    }
}

@Suite("Which resource updates and list changes the server sends a client", .timeLimit(.minutes(1)))
struct ResourceUpdateFilterTests {
    static let eras: [MCPClientEraPreference] = [.legacy, .modern]

    @Test("Those of the resources it is subscribed to, none before or after", arguments: eras)
    func onlyWhileSubscribed(era: MCPClientEraPreference) async throws {
        var client = try await LineClient(era, server: TouchServer())
        defer { client.stop() }

        #expect(try await client.touch("line://status") == [])

        try await client.subscribe("line://status")
        #expect(try await client.touch("line://status") == ["line://status"])
        #expect(try await client.touch("line://other") == [])

        try await client.unsubscribe("line://status")
        #expect(try await client.touch("line://status") == [])
    }

    @Test("Those of a subscribed resource's sub-resources", arguments: eras, ["file:///project/", "file:///project"])
    func subResources(era: MCPClientEraPreference, folder: String) async throws {
        var client = try await LineClient(era, server: TouchServer())
        defer { client.stop() }

        try await client.subscribe(folder)
        #expect(try await client.touch("file:///project/Sources/a.swift") == ["file:///project/Sources/a.swift"])
        #expect(try await client.touch("file:///project.txt") == [])
        #expect(try await client.touch("file:///") == [])
    }

    /// `file:///tmp/Müller 1.txt` as a `URL` encodes it, and as one made from a file path does,
    /// which decomposes the ü first.
    static let encoded = ["file:///tmp/M%C3%BCller%201.txt", "file:///tmp/Mu%CC%88ller%201.txt"]

    @Test("However the client spells the URI", arguments: eras, ["file:///tmp/M\u{FC}ller 1.txt"] + encoded)
    func spelling(era: MCPClientEraPreference, subscribed: String) async throws {
        var client = try await LineClient(era, server: TouchServer())
        defer { client.stop() }

        try await client.subscribe(subscribed)
        for uri in Self.encoded {
            #expect(try await client.touch(uri) == [uri])
        }
        // Another resource: an encoded slash separates nothing.
        #expect(try await client.touch("file:///tmp%2FM%C3%BCller%201.txt") == [])

        try await client.unsubscribe(Self.encoded[0])
        #expect(try await client.touch(Self.encoded[0]) == [])
    }

    @Test("All that a server reports which answers subscriptions itself", arguments: eras, [true, false])
    func serverDecides(era: MCPClientEraPreference, answersEverything: Bool) async throws {
        var client = try await LineClient(era, server: RelayingServer(answersEverything: answersEverything))
        defer { client.stop() }

        #expect(try await client.subscribe("line://status") == ["line://early"])
        #expect(try await client.touch("line://status") == ["line://status"])
        #expect(try await client.touch("line://other") == ["line://other"])
        #expect(try await client.changeLists() == Self.listChanges)
    }

    static let lists = ["tools", "resources", "prompts"]
    static let listChanges = lists.map { "notifications/\($0)/list_changed" }

    @Test("Of the lists that change, a modern client hears of the one its listen names", arguments: lists)
    func modernListChanges(list: String) async throws {
        var client = try await LineClient(.modern, server: TouchServer())
        defer { client.stop() }

        #expect(try await client.changeLists() == [])

        try await client.listen(["\(list)ListChanged": true])
        #expect(try await client.changeLists() == ["notifications/\(list)/list_changed"])

        try await client.listen([:])
        #expect(try await client.changeLists() == [])
    }

    @Test("Of the lists that change, a legacy client hears unasked")
    func legacyListChanges() async throws {
        var client = try await LineClient(.legacy, server: TouchServer())
        defer { client.stop() }

        #expect(try await client.changeLists() == Self.listChanges)
    }

    @Test("Over HTTP, those its own modern request reports: its listen is another request")
    func modernHTTPRequest() async throws {
        let adapter = InMemoryHTTPServerAdapter(engine: HTTPSSETransport(server: TouchServer()))
        let request = JSONRPCMessage.request(id: 1, method: "tools/call", params: .object([
            "name": "touch",
            "arguments": .object(["uri": "line://status"]),
            "_meta": .object([MCPMetaKey.protocolVersion: .string(MCPProtocolVersion.modern)])
        ]))
        let exchange = await adapter.send(
            method: .post, path: "/mcp",
            headerFields: [
                .accept: "application/json, text/event-stream", .contentType: "application/json",
                .mcpProtocolVersion: MCPProtocolVersion.modern, .mcpMethod: "tools/call", .mcpName: "touch"
            ],
            body: try HTTPTransportTestHelpers.encode(request)
        )
        guard case .sse(let stream) = exchange.body else {
            Issue.record("expected an SSE body, got \(exchange.status)")
            return
        }
        var text = ""
        for await chunk in stream {
            text += String(bytes: chunk, encoding: .utf8) ?? ""
        }
        #expect(text.contains("notifications/resources/updated"), "\(text)")
    }
}
#endif
