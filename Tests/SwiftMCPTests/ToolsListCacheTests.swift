import Foundation
import Testing
@testable import SwiftMCP

/// A place, as the tools below return it.
@Schema
struct ListedPlace: Codable, Sendable {
    /// What the place is called.
    let name: String
    /// How high it lies, in meters.
    let altitude: Double?
}

/// A server whose tools carry everything a listed tool can carry.
@MCPServer(name: "ListedToolsServer", version: "1.0")
struct ListedToolsServer {
    /// Removes a place.
    /// - Parameter name: The place to remove
    @MCPTool(hints: [.destructive])
    func remove(name: String) -> Bool {
        true
    }

    /// Finds a place.
    /// - Parameter name: The name to look for
    /// - Parameter region: Where to look
    @MCPTool(hints: [.readOnly], headerParameters: ["region"])
    func find(name: String, region: String = "alps") -> ListedPlace {
        ListedPlace(name: name, altitude: nil)
    }
}

/// A server that looks up its tools anew for every request, the way a layer does
/// that scopes another server to its caller.
private struct ScopedToolServer: MCPServer, MCPToolProviding {
    let tools: @Sendable () -> [MCPToolMetadata]

    var serverName: String { "ScopedToolServer" }
    var serverVersion: String { "1.0" }
    var mcpToolMetadata: [MCPToolMetadata] { tools() }

    func callTool(_ name: String, arguments: JSONDictionary) async throws -> Encodable & Sendable {
        throw MCPToolError.unknownTool(name: name)
    }
}

/// A parameter type that offers what is available at the moment.
private enum OfferedRegion: CaseIterable, Sendable {
    case alps, coast

    @TaskLocal static var offered: [OfferedRegion] = [.alps]
    static var allCases: [OfferedRegion] { offered }
}

/// Counts what a cache converts to JSON.
private final class ConversionCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    /// A cache for one test, so that the lists of other tests are not counted.
    func makeCache(
        encode: @escaping @Sendable (MCPTool) throws -> JSONValue = { try JSONValue(encoding: $0) }
    ) -> EncodedToolCache {
        EncodedToolCache { tool in
            self.lock.withLock { self.count += 1 }
            return try encode(tool)
        }
    }
}

private func findTool(
    description: String = "Finds a place.",
    region: MCPParameterInfo = regionParameter(),
    returnType: Sendable.Type = ListedPlace.self,
    annotations: MCPToolAnnotations = .readOnly
) -> MCPToolMetadata {
    MCPToolMetadata(
        name: "find",
        description: description,
        parameters: [region],
        returnType: returnType,
        annotations: annotations
    )
}

private func regionParameter(
    type: Sendable.Type = String.self,
    description: String = "Where to look",
    defaultValue: Sendable? = "alps",
    isRequired: Bool = false,
    isMirroredToHeader: Bool = false
) -> MCPParameterInfo {
    MCPParameterInfo(
        name: "region",
        type: type,
        description: description,
        defaultValue: defaultValue,
        isRequired: isRequired,
        isMirroredToHeader: isMirroredToHeader
    )
}

@Suite("tools/list cache", .tags(.unit))
struct ToolsListCacheTests {
    /// Clients that know neither `outputSchema` nor `x-mcp-header`, the former only, and both.
    private static let versions = ["2025-03-26", "2025-11-25", "2026-07-28"]

    // MARK: - An unchanged tool set

    @Test("A second request converts no tool to JSON again", arguments: versions)
    func secondRequestConvertsNothing(version: String) async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache()
        let server = ListedToolsServer()
        let expected = try uncachedList(server.mcpToolMetadata, version: version)

        let first = try await list(server, version: version, cache: cache)
        #expect(first == expected)
        #expect(conversions.value == 2)

        let second = try await list(server, version: version, cache: cache)
        #expect(second == expected)
        #expect(conversions.value == 2)
    }

    @Test("Clients of different abilities share a cache and still get their own form of the list")
    func abilitiesStayApart() async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache()
        let server = ListedToolsServer()

        // The first round fills the cache, the second is answered from it.
        for _ in 1...2 {
            for version in Self.versions {
                let listed = try await list(server, version: version, cache: cache)
                let expected = try uncachedList(server.mcpToolMetadata, version: version)
                #expect(listed == expected)
                #expect(listed.contains("outputSchema") == (version != "2025-03-26"), "\(version)")
                #expect(listed.contains("x-mcp-header") == (version == "2026-07-28"), "\(version)")
            }
        }
        // `find` with and without its output schema, and `remove`, which has none.
        #expect(conversions.value == 3)
    }

    @Test("Requests that reach the server get equal answers")
    func handledRequests() async throws {
        let server = ListedToolsServer()
        let first = try #require(await server.handleMessage(.request(id: 1, method: "tools/list")))
        let second = try #require(await server.handleMessage(.request(id: 1, method: "tools/list")))

        #expect(second == first)
        let listed = try tools(in: first)
        let expected = try uncachedList(server.mcpToolMetadata, version: MCPProtocolVersion.latest)
        #expect(listed == expected)
    }

    // MARK: - Other callers

    @Test("Sessions of one server only ever get their own tools")
    func sessionsStayApart() async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache()
        let all = ListedToolsServer().mcpToolMetadata
        let callers = [
            (session: Session(id: UUID()), tools: all),
            (session: Session(id: UUID()), tools: all.filter { $0.name == "remove" }),
            (session: Session(id: UUID()), tools: [findTool(description: "Finds a place for the third session.")])
        ]
        let server = ScopedToolServer { callers.first { $0.session === Session.current }?.tools ?? [] }

        try await withThrowingTaskGroup(of: Void.self) { group in
            for request in 0..<60 {
                group.addTask {
                    let caller = callers[request % callers.count]
                    let listed = try await caller.session.work { _ in try await list(server, cache: cache) }
                    let expected = try uncachedList(caller.tools)
                    #expect(listed == expected)
                }
            }
            try await group.waitForAll()
        }
        // The first two share `remove`; no tool was converted twice, however the requests met.
        #expect(conversions.value == 3)
    }

    // MARK: - Changes at runtime

    private static let changes: [(String, MCPToolMetadata)] = [
        ("description", findTool(description: "Finds a place by its name.")),
        ("parameter description", findTool(region: regionParameter(description: "The region"))),
        ("parameter type", findTool(region: regionParameter(type: URL.self))),
        ("default value", findTool(region: regionParameter(defaultValue: "coast"))),
        ("no default value", findTool(region: regionParameter(defaultValue: nil))),
        ("required parameter", findTool(region: regionParameter(isRequired: true))),
        ("header parameter", findTool(region: regionParameter(isMirroredToHeader: true))),
        ("return type", findTool(returnType: [ListedPlace].self)),
        ("annotations", findTool(annotations: .destructive))
    ]

    @Test("A changed tool is listed as it is now", arguments: changes)
    func changedTool(change: String, changed: MCPToolMetadata) async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache()
        let original = findTool()

        let before = try await list(ScopedToolServer { [original] }, cache: cache)
        let after = try await list(ScopedToolServer { [changed] }, cache: cache)
        let expected = try uncachedList([changed])
        #expect(after != before, "\(change)")
        #expect(after == expected, "\(change)")

        // Changed back, on yet another server value: nothing is left of the change.
        let converted = conversions.value
        let changedBack = try await list(ScopedToolServer { [original] }, cache: cache)
        #expect(changedBack == before, "\(change)")
        #expect(conversions.value == converted, "\(change)")
    }

    @Test("The cases an enum parameter offers are read for every request")
    func computedCases() async throws {
        let cache = EncodedToolCache()
        let server = ScopedToolServer {
            [findTool(region: regionParameter(type: OfferedRegion.self, defaultValue: nil, isRequired: true))]
        }

        let before = try await list(server, cache: cache)
        #expect(before.contains(#""enum":["alps"]"#))

        let after = try await OfferedRegion.$offered.withValue([.alps, .coast]) {
            try await list(server, cache: cache)
        }
        #expect(after.contains(#""enum":["alps","coast"]"#))
    }

    @Test("A tool registered after the first request is in the next list")
    func registeredTool() async throws {
        let cache = EncodedToolCache()
        let server = ActorBackedServer()
        let before = try await list(server, cache: cache)
        #expect(!before.contains(#""name":"add""#))

        await ActorBackedServer.ActorMath.register(in: server)
        let after = try await list(server, cache: cache)
        let expected = try uncachedList(await server.mcpToolMetadata)
        #expect(after.contains(#""name":"add""#))
        #expect(after == expected)
    }

    // MARK: - What is kept

    @Test("Tools that never come back do not pile up")
    func changingToolsAreDropped() async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache { .string($0.name) }
        let clocks = (0..<2_000).map { time in
            MCPTool(name: "clock", description: "It is \(time).", inputSchema: .object(.init(properties: [:])))
        }
        for clock in clocks {
            _ = try await cache.json(for: [clock])
        }
        #expect(conversions.value == 2_000)

        _ = try await cache.json(for: [clocks[1_999]])
        #expect(conversions.value == 2_000)
        _ = try await cache.json(for: [clocks[0]])
        #expect(conversions.value == 2_001)
    }

    @Test("A long list is kept whole")
    func longListIsKept() async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache { .string($0.name) }
        let tools = (0..<1_500).map { MCPTool(name: "tool\($0)", inputSchema: .object(.init(properties: [:]))) }

        let first = try await cache.json(for: tools)
        let second = try await cache.json(for: tools)
        #expect(first == .array(tools.map { .string($0.name) }))
        #expect(second == first)
        #expect(conversions.value == 1_500)
    }

    @Test("A tool that cannot be converted fails its request only")
    func failedConversion() async throws {
        let conversions = ConversionCount()
        let cache = conversions.makeCache { tool in
            guard conversions.value > 1 else { throw TestError("Cannot be converted") }
            return try JSONValue(encoding: tool)
        }
        let server = ListedToolsServer()

        guard case .errorResponse(let failure) = await server.createToolsListResponse(id: 1, cache: cache) else {
            Issue.record("A failed conversion was not reported")
            return
        }
        #expect(failure.error.code == -32603)

        let listed = try await list(server, cache: cache)
        let expected = try uncachedList(server.mcpToolMetadata)
        #expect(listed == expected)
    }

    // MARK: - Helpers

    /// The tools a client of `version` gets, as they go over the wire.
    private func list(
        _ server: some MCPServer,
        version: String = "2026-07-28",
        cache: EncodedToolCache
    ) async throws -> String {
        let meta: JSONValue = .object([MCPMetaKey.protocolVersion: .string(version)])
        let request = JSONRPCMessage.request(id: 1, method: "tools/list", params: ["_meta": meta])
        return try tools(in: await RequestContext(message: request).work { _ in
            await server.createToolsListResponse(id: 1, cache: cache)
        })
    }

    private func tools(in response: JSONRPCMessage) throws -> String {
        guard case .response(let data) = response, let tools = data.result?["tools"] else {
            throw TestError("No list of tools in \(response)")
        }
        return try wire(tools)
    }

    /// The same list without a cache: converted as a whole, for one request.
    private func uncachedList(_ metadata: [MCPToolMetadata], version: String = "2026-07-28") throws -> String {
        let profile = try #require(MCPProtocolVersion.profile(for: version))
        let sorted = metadata.sorted { $0.name < $1.name }
        let tools = sorted.convertedToTools(includeOutputSchema: profile.has(.structuredToolOutput))
        let encoded = try JSONValue(encoding: tools)
        guard profile.has(.xMcpHeader) else { return try wire(encoded) }
        return try wire(ListedToolsServer.annotatingHeaderParameters(encoded, metadata: sorted))
    }

    private func wire(_ value: JSONValue) throws -> String {
        let data = try JSONCoding.makeWireEncoder().encode(value)
        return try #require(String(bytes: data, encoding: .utf8))
    }
}
