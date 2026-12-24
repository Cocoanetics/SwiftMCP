#if Client
import Foundation
import Testing
@testable import SwiftMCP

@Suite("MCPServerProxy events routing headers", .timeLimit(.minutes(1)))
struct MCPServerProxyEventHeaderTests {
    @Test("events/poll and events/stream carry Mcp-Name and Mcp-Param-* from the events/list inputSchema")
    func routingHeaders() async throws {
        let fake = makeModernServer { request in
            guard request.method == "events/list" else {
                return FakeLineServer.fail(request, -32601)
            }
            return FakeLineServer.ok(request, ["events": .array([.object([
                "name": .string("incident.created"),
                "inputSchema": .object(["type": .string("object"), "properties": .object([
                    "region": .object(["type": .string("string"), "x-mcp-header": .string("Region")]),
                    "team": .object(["type": .string("string"), "x-mcp-header": .bool(true)]),
                    "severity": .object(["type": .string("string")])
                ])])
            ])])])
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let arguments: JSONValue = .object([
            "region": .string("us-west1"), "team": .string("Zürich"), "severity": .string("high")
        ])
        for method in [MCPEventsExtension.pollMethod, MCPEventsExtension.streamMethod] {
            let message = JSONRPCMessage.request(id: 1, method: method, params: .object([
                "name": .string("incident.created"), "arguments": arguments, "cursor": .null
            ]))
            let headers = try await proxy.modernRequestHeaders(for: message)
            #expect(headers["Mcp-Method"] == method)
            #expect(headers["Mcp-Name"] == "incident.created")
            #expect(headers["Mcp-Param-Region"] == "us-west1")
            #expect(headers["Mcp-Param-team"] == "=?base64?\(Data("Zürich".utf8).base64EncodedString())?=")
            #expect(headers["Mcp-Param-severity"] == nil)
        }
        // The annotations are loaded from events/list once and then cached.
        #expect(fake.requests("events/list").count == 1)

        let list = JSONRPCMessage.request(id: 2, method: MCPEventsExtension.listMethod, params: nil)
        let listHeaders = try await proxy.modernRequestHeaders(for: list)
        #expect(listHeaders["Mcp-Name"] == nil)
        await proxy.disconnect()
    }

    @Test("listEvents refreshes the event-header cache")
    func listEventsFillsHeaderCache() async throws {
        let fake = makeModernServer { request in
            FakeLineServer.ok(request, ["events": .array([.object([
                "name": .string("e"),
                "inputSchema": .object(["properties": .object([
                    "region": .object(["x-mcp-header": .bool(true)])
                ])])
            ])])])
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")
        _ = try await proxy.listEvents()
        #expect(await proxy.eventHeaderParameters == ["e": ["region": "region"]])
        await proxy.disconnect()
    }

    @Test("A paginated listEvents does not count as a complete header cache")
    func paginatedListEventsLoadsAllPages() async throws {
        let fake = makeModernServer { request in
            guard request.method == "events/list" else {
                return FakeLineServer.fail(request, -32601)
            }
            let secondPage = request.params?["cursor"]?.stringValue == "p2"
            var page: JSONDictionary = ["events": .array([.object([
                "name": .string(secondPage ? "late" : "early"),
                "inputSchema": .object(["properties": .object([
                    "region": .object(["x-mcp-header": .string("Region")])
                ])])
            ])])]
            if !secondPage {
                page["nextCursor"] = .string("p2")
            }
            return FakeLineServer.ok(request, page)
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        _ = try await proxy.listEvents()
        #expect(await proxy.eventHeaderParameters == nil)

        let poll = JSONRPCMessage.request(id: 1, method: MCPEventsExtension.pollMethod, params: .object([
            "name": .string("late"), "arguments": .object(["region": .string("eu")])
        ]))
        let headers = try await proxy.modernRequestHeaders(for: poll)
        #expect(headers["Mcp-Param-Region"] == "eu")
        #expect(await proxy.eventHeaderParameters?.keys.sorted() == ["early", "late"])
        await proxy.disconnect()
    }

    @Test("A repeated events/list cursor fails the header lookup instead of looping")
    func repeatedEventListCursorThrows() async throws {
        let fake = makeModernServer { request in
            FakeLineServer.ok(request, ["events": .array([]), "nextCursor": .string("same")])
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "t", clientVersion: "1")

        let poll = JSONRPCMessage.request(id: 1, method: MCPEventsExtension.pollMethod, params: .object([
            "name": .string("e"), "arguments": .object(["region": .string("eu")])
        ]))
        await #expect(throws: MCPServerProxyError.self) {
            _ = try await proxy.modernRequestHeaders(for: poll)
        }
        #expect(fake.requests("events/list").count == 2)
        #expect(await proxy.eventHeaderParameters == nil)
        await proxy.disconnect()
    }
}
#endif
