//
//  HTTPTransportFirstUseTests.swift
//  SwiftMCP
//
//  A transport that was never started makes its router and its session manager when the
//  first request needs them, and the first requests can arrive all at once.
//

#if Server
import Foundation
import HTTPTypes
import Testing
@testable import SwiftMCP

@Suite("First use of an HTTP transport that was never started", .tags(.unit), .timeLimit(.minutes(1)))
struct HTTPTransportFirstUseTests {
    /// Each transport has only one first use, and a race there is rare.
    private static let transports = 200
    private static let requestsAtOnce = 8

    /// The transports do not wait for each other. One after another, each step of each of them queued
    /// behind all other tests, and on a busy machine that added up to more than a minute (#458).
    @Test("First requests that arrive at once are all answered by the same session manager")
    func firstRequests() async throws {
        let body = try HTTPTransportTestHelpers.encode(HTTPTransportTestHelpers.initializeRequest())
        await withTaskGroup(of: Void.self) { group in
            for _ in 1...Self.transports {
                group.addTask { await Self.sendFirstRequests(body) }
            }
        }
    }

    /// Sends several `initialize` requests at once to a new transport.
    private static func sendFirstRequests(_ body: Data) async {
        let fields: HTTPFields = [
            .accept: "application/json, text/event-stream", .contentType: "application/json"
        ]
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1")
        let adapter = InMemoryHTTPServerAdapter(engine: transport)
        let opened = await withTaskGroup(of: String?.self) { group in
            for _ in 1...requestsAtOnce {
                group.addTask {
                    await adapter.send(method: .post, path: "/mcp", headerFields: fields, body: body)
                        .headerFields[.mcpSessionID]
                }
            }
            return await group.reduce(into: Set<String?>()) { $0.insert($1) }
        }
        let kept = await transport.sessionManager.sessionIDs.map(\.uuidString)
        #expect(opened.count == requestsAtOnce)
        #expect(opened == Set(kept), "a session that a client was given is gone")
    }

    @Test("Threads that ask at once get the same router and the same session manager")
    func readersAtOnce() {
        for _ in 1...Self.transports {
            let transport = HTTPSSETransport(host: "127.0.0.1")
            let found = HTTPTransportBox<[(router: Router, sessionManager: SessionManager)]>([])
            DispatchQueue.concurrentPerform(iterations: Self.requestsAtOnce) { _ in
                let pair = (transport.router, transport.sessionManager)
                found.modify { $0.append(pair) }
            }
            #expect(found.value.allSatisfy { $0.router === transport.router })
            #expect(found.value.allSatisfy { $0.sessionManager === transport.sessionManager })
        }
    }

    @Test("What is set after init applies to the first request")
    func settingsAfterInit() async {
        let transport = HTTPSSETransport(server: Calculator(), host: "127.0.0.1")
        transport.streamRetentionInterval = 7
        transport.sessionRetentionInterval = 11
        transport.serveOpenAPI = true
        transport.oauthConfiguration = OAuthResourceServerTests.configuration()
        transport.addRoute(.get, "/custom", handler: { _ in .text("custom") })

        var paths = ["/custom", "/.well-known/oauth-protected-resource"]
        #if OpenAPI
        paths.append("/openapi.json")
        #endif
        for path in paths {
            let exchange = await InMemoryHTTPServerAdapter(engine: transport).send(method: .get, path: path)
            #expect(exchange.status == .ok, "\(path)")
        }
        #expect(await transport.sessionManager.retentionInterval == 7)
        #expect(await transport.sessionManager.sessionRetentionInterval == 11)
    }
}
#endif
