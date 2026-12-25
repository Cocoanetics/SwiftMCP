import Foundation
import Testing
@testable import SwiftMCP

@Suite("Broadcast log audience", .serialized, .timeLimit(.minutes(1)))
struct BroadcastLogAudienceTests {
    @Test("Session.hasRequestedLogging starts false and becomes true even for the default .info level")
    func sessionTracksLogOptIn() async {
        let session = Session(id: UUID())
        #expect(await session.minimumLogLevel == .info)
        #expect(await session.hasRequestedLogging == false)

        await session.setMinimumLogLevel(.info)
        #expect(await session.minimumLogLevel == .info)
        #expect(await session.hasRequestedLogging == true)

        await session.setMinimumLogLevel(.warning)
        #expect(await session.minimumLogLevel == .warning)
        #expect(await session.hasRequestedLogging == true)
    }
}

#if Client
extension BroadcastLogAudienceTests {
    @Test("MCPServerProxy.setLogLevel throws on a modern session without sending anything")
    func setLogLevelThrowsOnModernSessionWithoutSending() async throws {
        let fake = makeModernServer()
        let proxy = await makeModernProxy(fake, preference: .modern)
        try await proxy.establishConnection(clientName: "tester", clientVersion: "1.0")
        #expect(await proxy.negotiatedEra == .modern)

        let countBefore = fake.received.count
        await #expect(throws: MCPServerProxyError.self) {
            try await proxy.setLogLevel(.warning)
        }
        #expect(fake.received.count == countBefore)
        #expect(fake.requests("logging/setLevel").isEmpty)
        await proxy.disconnect()
    }

    @Test("MCPServerProxy.setLogLevel sends logging/setLevel on legacy and throws on server error")
    func setLogLevelSurfacesServerErrorOnLegacySession() async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            switch request.method {
            case "initialize":
                return FakeLineServer.ok(request, FakeLineServer.initializeResult)
            case "logging/setLevel":
                return FakeLineServer.fail(request, -32601)
            default:
                return FakeLineServer.fail(request, -32601)
            }
        }
        let proxy = await makeModernProxy(fake, preference: .legacy)
        try await proxy.establishConnection(clientName: "tester", clientVersion: "1.0")
        #expect(await proxy.negotiatedEra == .legacy)

        await #expect(throws: MCPServerProxyError.self) {
            try await proxy.setLogLevel(.error)
        }
        let sent = try #require(fake.requests("logging/setLevel").first)
        #expect(sent.params?["level"]?.stringValue == "error")
        await proxy.disconnect()
    }
}
#endif

#if Server && Client
private actor AudienceLogCapture: MCPServerProxyLogNotificationHandling {
    private(set) var messages: [String] = []

    func mcpServerProxy(_ proxy: MCPServerProxy, didReceiveLog message: LogMessage) async {
        messages.append(message.data.stringValue ?? "\(message.data)")
    }

    func contains(_ text: String) -> Bool {
        messages.contains(text)
    }
}

private func waitForAudience(_ condition: @Sendable () async -> Bool) async -> Bool {
    let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
    while DispatchTime.now().uptimeNanoseconds < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

private func verifyBroadcastAudience(
    connectProxy: () async throws -> (MCPServerProxy, AudienceLogCapture),
    broadcast: (LogMessage, Bool) async -> Void,
    broadcastDefault: (LogMessage) async -> Void
) async throws {
    let (silentProxy, silentCapture) = try await connectProxy()
    let (warningProxy, warningCapture) = try await connectProxy()
    let (infoProxy, infoCapture) = try await connectProxy()

    func disconnectAll() async {
        await silentProxy.disconnect()
        await warningProxy.disconnect()
        await infoProxy.disconnect()
    }

    do {
        try await warningProxy.setLogLevel(.warning)
        try await infoProxy.setLogLevel(.info)

        // Limited broadcast: only sessions that asked, respecting their minimumLogLevel.
        await broadcast(LogMessage(level: .info, message: "limited-info"), true)
        await broadcast(LogMessage(level: .warning, message: "limited-warning"), true)

        // Unlimited broadcast (default): reaches all three sessions at a level all accept,
        // and also acts as a FIFO sentinel proving the earlier limited messages were skipped.
        await broadcastDefault(LogMessage(level: .warning, message: "unlimited-sentinel"))

        #expect(await waitForAudience { await silentCapture.contains("unlimited-sentinel") })
        #expect(await waitForAudience { await warningCapture.contains("unlimited-sentinel") })
        #expect(await waitForAudience { await infoCapture.contains("unlimited-sentinel") })

        #expect(await silentCapture.messages == ["unlimited-sentinel"])
        #expect(await warningCapture.messages == ["limited-warning", "unlimited-sentinel"])
        #expect(await infoCapture.messages == ["limited-info", "limited-warning", "unlimited-sentinel"])
    } catch {
        await disconnectAll()
        throw error
    }

    await disconnectAll()
}

extension BroadcastLogAudienceTests {
    @Test("HTTP broadcastLog limits audience when onlyToSessionsThatAsked is true")
    func httpBroadcastLogAudience() async throws {
        let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport()
        let mcpURL = baseURL.appendingPathComponent("mcp")

        do {
            try await verifyBroadcastAudience(
                connectProxy: {
                    let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: mcpURL)))
                    await proxy.setEraPreference(.legacy)
                    let capture = AudienceLogCapture()
                    await proxy.setLogNotificationHandler(capture)
                    try await proxy.connect(clientName: "http-log-test", clientVersion: "1.0")
                    return (proxy, capture)
                },
                broadcast: { message, onlyAsked in
                    await transport.broadcastLog(message, onlyToSessionsThatAsked: onlyAsked)
                },
                broadcastDefault: { message in
                    await transport.broadcastLog(message)
                }
            )
            try await transport.stop()
        } catch {
            try? await transport.stop()
            throw error
        }
    }
}

#if !os(Windows)
extension BroadcastLogAudienceTests {
    @Test("Unix socket broadcastLog limits audience when onlyToSessionsThatAsked is true", needsSocketFiles)
    func unixSocketBroadcastLogAudience() async throws {
        let directory = try SocketDirectory()
        defer { directory.remove() }
        let transport = UnixSocketTransport(server: Calculator(), path: directory.socket)
        try await transport.start()

        do {
            try await verifyBroadcastAudience(
                connectProxy: {
                    let proxy = MCPServerProxy(config: .unix(config: MCPServerUnixConfig(path: directory.socket)))
                    await proxy.setEraPreference(.legacy)
                    let capture = AudienceLogCapture()
                    await proxy.setLogNotificationHandler(capture)
                    try await proxy.connect(clientName: "unix-log-test", clientVersion: "1.0")
                    return (proxy, capture)
                },
                broadcast: { message, onlyAsked in
                    await transport.broadcastLog(message, onlyToSessionsThatAsked: onlyAsked)
                },
                broadcastDefault: { message in
                    await transport.broadcastLog(message)
                }
            )
            try await transport.stop()
        } catch {
            try? await transport.stop()
            throw error
        }
    }
}
#endif
#endif
