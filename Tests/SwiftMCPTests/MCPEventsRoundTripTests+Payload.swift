#if Client && Server
import Foundation
import Testing
@testable import SwiftMCP

extension RoundTripSession {
    static func connection<Server: MCPServer & Sendable>(
        _ link: RoundTripLink, server: Server
    ) async throws -> (MCPServerProxy, HTTPSSETransport?) {
        switch link {
        case .stdio:
            let proxy = MCPServerProxy(config: .stdioHandles(server: server))
            try await connect(proxy)
            return (proxy, nil)
        case .http:
            let transport = HTTPSSETransport(server: server, host: "127.0.0.1", port: 0)
            try await transport.start()
            let url = try #require(URL(string: "http://127.0.0.1:\(transport.port)/mcp"))
            let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
            try await connect(proxy)
            return (proxy, transport)
        }
    }
}

extension MCPEventsRoundTripTests {
    @Test("Wrapped payloads round trip through poll and the log", arguments: RoundTripLink.allCases)
    func pollPayloadRoundTrips(_ link: RoundTripLink) async throws {
        let server = PayloadContractServer()
        let (proxy, http) = try await RoundTripSession.connection(link, server: server)
        defer { LoopbackTeardown.run { await proxy.disconnect(); try? await http?.stop() } }
        let schemas = try await payloadSchemas(proxy)
        for fixture in EventPayloadFixture.allCases {
            let origin = try #require(try await proxy.pollEvents(name: fixture.rawValue).cursor)
            try await fixture.emit(server, id: fixture.rawValue)
            let page = try await proxy.pollEvents(name: fixture.rawValue, cursor: origin)
            #expect(page.events.count == 1)
            let occurrence = try #require(page.events.first)
            try fixture.check(occurrence, schema: schemas[fixture.rawValue])
            #expect(occurrence.eventId == fixture.rawValue)
            #expect(occurrence.cursor == nil)
            #expect(occurrence.meta == nil)
            let log = try await server.eventLog.read(
                name: fixture.rawValue, after: origin, maxAge: nil, limit: 10, now: Date()
            )
            let recorded = try #require(log.events.first?.occurrence)
            #expect(recorded.data == occurrence.data)
            #expect(recorded.timestamp == occurrence.timestamp)
            #expect(recorded.cursor == page.cursor)
        }
    }

    @Test("Wrapped payloads round trip through live push, replay and poll", arguments: RoundTripLink.allCases)
    func pushPayloadRoundTrips(_ link: RoundTripLink) async throws {
        let server = PayloadContractServer()
        let (proxy, http) = try await RoundTripSession.connection(link, server: server)
        defer { LoopbackTeardown.run { await proxy.disconnect(); try? await http?.stop() } }
        let schemas = try await payloadSchemas(proxy)
        for fixture in EventPayloadFixture.allCases {
            let origin = try #require(try await proxy.pollEvents(name: fixture.rawValue).cursor)
            let live = LiveStream.start(proxy.streamEvents(name: fixture.rawValue, reconnect: holdingReconnect()))
            defer { LoopbackTeardown.run { await live.stop() } }
            expectActive(try await live.next(), truncated: false)
            try await fixture.emit(server, id: fixture.rawValue)
            let pushed = try event(try await live.next())
            try fixture.check(pushed, schema: schemas[fixture.rawValue])
            #expect(pushed.cursor != nil)
            #expect(pushed.meta?[MCPMetaKey.subscriptionId] != nil)
            await live.stop()

            let replay = LiveStream.start(proxy.streamEvents(
                name: fixture.rawValue, cursor: origin, reconnect: holdingReconnect()
            ))
            defer { LoopbackTeardown.run { await replay.stop() } }
            expectActive(try await replay.next(), truncated: false)
            let replayed = try event(try await replay.next())
            try fixture.check(replayed, schema: schemas[fixture.rawValue])
            #expect(replayed.eventId == pushed.eventId)
            #expect(replayed.timestamp == pushed.timestamp)
            #expect(replayed.cursor == pushed.cursor)
            #expect(replayed.meta?[MCPMetaKey.subscriptionId] != pushed.meta?[MCPMetaKey.subscriptionId])
            let page = try await proxy.pollEvents(name: fixture.rawValue, cursor: origin)
            #expect(page.events.first?.data == pushed.data)
            #expect(page.events.first?.meta == nil)
            #expect(page.cursor == pushed.cursor)
            await replay.stop()
        }
    }

    private func payloadSchemas(_ proxy: MCPServerProxy) async throws -> [String: JSONSchema] {
        let result = try await proxy.requestResult(method: "events/list", params: nil)
        let events = try #require(result["events"]?.arrayValue)
        for descriptor in events {
            #expect(descriptor["payloadSchema"]?["type"] == .string("object"))
        }
        return try Dictionary(uniqueKeysWithValues: events.map {
            (try #require($0["name"]?.stringValue), try #require($0["payloadSchema"]).decoded(JSONSchema.self))
        })
    }

    @Test("Wrapped fallback filters and explicit overrides agree in poll, live push and replay",
          arguments: RoundTripLink.allCases)
    func wrappedFiltersAcrossDelivery(_ link: RoundTripLink) async throws {
        let server = PayloadContractServer()
        let (proxy, http) = try await RoundTripSession.connection(link, server: server)
        defer { LoopbackTeardown.run { await proxy.disconnect(); try? await http?.stop() } }
        for fixture in EventFilterFixture.allCases {
            let origin = try #require(try await proxy.pollEvents(name: fixture.rawValue).cursor)
            let live = LiveStream.start(proxy.streamEvents(
                name: fixture.rawValue, arguments: fixture.matching, reconnect: holdingReconnect()
            ))
            defer { LoopbackTeardown.run { await live.stop() } }
            expectActive(try await live.next(), truncated: false)
            try await fixture.emitSequence(server)
            for id in EventFilterFixture.receivedIDs {
                let pushed = try event(try await live.next())
                #expect(pushed.eventId == id)
                if id == "override-match" { #expect(pushed.data == fixture.nonmatching) }
            }
            await live.stop()
            let page = try await proxy.pollEvents(
                name: fixture.rawValue, arguments: fixture.matching, cursor: origin
            )
            #expect(page.events.map(\.eventId) == EventFilterFixture.receivedIDs)
            let second = try #require(page.events.dropFirst().first)
            #expect(second.data == fixture.nonmatching)
            let replay = LiveStream.start(proxy.streamEvents(
                name: fixture.rawValue, arguments: fixture.matching, cursor: origin, reconnect: holdingReconnect()
            ))
            defer { LoopbackTeardown.run { await replay.stop() } }
            expectActive(try await replay.next(), truncated: false)
            for occurrence in page.events {
                let replayed = try event(try await replay.next())
                #expect(replayed.eventId == occurrence.eventId)
                #expect(replayed.data == occurrence.data)
            }
            await replay.stop()
        }
    }

    private func event(_ element: EventStreamElement) throws -> MCPEventOccurrence {
        guard case .event(let occurrence) = element else {
            throw MCPEventEmitError.invalidPayload("expected event, got \(element)")
        }
        return occurrence
    }
}
#endif
