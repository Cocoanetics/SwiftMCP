import Foundation
import Testing
@testable import SwiftMCP

/// A server whose tool captures `Session.current`, so a test can send
/// notifications through that session after the request has finished.
@MCPServer(name: "LoopbackNotificationServer", version: "1.0.0")
private actor LoopbackNotificationServer {
    private(set) var savedSession: Session?

    /// A subscribable resource, so `resources/subscribe` is accepted.
    @MCPResource("loopback://status")
    func status() -> String {
        "ok"
    }

    /// A prompt, so the server advertises the prompts capability (a modern
    /// listen filter only honors list-changed types the server can produce).
    @MCPPrompt
    func greeting() -> String {
        "Hello"
    }

    /// Captures the calling session.
    @MCPTool
    func saveSession() -> String {
        savedSession = Session.current
        return "saved"
    }
}

/// Records every notification the proxy hands its handlers, in arrival order.
private final class NotificationRecorder: MCPServerProxyResourceNotificationHandling,
    MCPServerProxyToolsListChangedHandling,
    MCPServerProxyResourcesListChangedHandling,
    MCPServerProxyPromptsListChangedHandling,
    @unchecked Sendable {
    let events: AsyncStream<String>
    private let continuation: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private var recordedCount = 0

    init() {
        (events, continuation) = AsyncStream.makeStream()
    }

    func mcpServerProxy(_ proxy: MCPServerProxy, resourceUpdatedAt uri: URL) async {
        lock.withLock { recordedCount += 1 }
        continuation.yield("updated \(uri.absoluteString)")
    }

    var count: Int {
        lock.withLock { recordedCount }
    }

    func mcpServerProxyToolsListDidChange(_ proxy: MCPServerProxy) async {
        continuation.yield("tools")
    }

    func mcpServerProxyResourcesListDidChange(_ proxy: MCPServerProxy) async {
        continuation.yield("resources")
    }

    func mcpServerProxyPromptsListDidChange(_ proxy: MCPServerProxy) async {
        continuation.yield("prompts")
    }
}

/// Sits between a client and an in-process server and keeps `server/discover`
/// back until the client has given up on it and sends `initialize`: what a busy
/// machine does to the era probe, without depending on how busy this one is.
private final class LateProbeRelay: @unchecked Sendable {
    /// The client end: hand this to the proxy's line peer.
    let clientTransport: LoopbackTransport
    private let loopback: InProcessServerLoopback
    private let tasks: [Task<Void, Never>]

    init(server: any MCPServer & Sendable) {
        let pair = LoopbackTransport.pair()
        clientTransport = pair.client
        let relay = pair.server
        loopback = InProcessServerLoopback(server: server)
        loopback.start()
        let upstream = loopback.clientTransport
        tasks = [
            Task {
                var probe: JSONRPCMessage?
                do {
                    for try await message in relay.makeInboundStream() {
                        if message.method == "server/discover" {
                            probe = message
                            continue
                        }
                        try upstream.send(message)
                        if message.method == "initialize", let late = probe {
                            probe = nil
                            try upstream.send(late)
                        }
                    }
                } catch {}
            },
            Task {
                do {
                    for try await message in upstream.makeInboundStream() {
                        try relay.send(message)
                    }
                } catch {}
            }
        ]
    }

    func stop() async {
        tasks.forEach { $0.cancel() }
        clientTransport.close()
        _ = await loopback.stop()
    }
}

struct InProcessLoopbackNotificationTests {
    @Test("STDIO in-process: a captured session delivers notifications outside a request",
          .timeLimit(.minutes(1)), arguments: [MCPClientEraPreference.legacy, .modern])
    func capturedSessionDeliversNotifications(era: MCPClientEraPreference) async throws {
        let server = LoopbackNotificationServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await proxy.setEraPreference(era)
        await proxy.disableModernTimeouts()
        let recorder = NotificationRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        await proxy.setToolsListChangedHandler(recorder)
        await proxy.setResourcesListChangedHandler(recorder)
        await proxy.setPromptsListChangedHandler(recorder)
        try await proxy.connect()
        #expect(await proxy.negotiatedEra == (era == .legacy ? .legacy : .modern))

        let uri = try #require(URL(string: "loopback://status"))
        try await proxy.subscribeResource(uri: uri)
        _ = try await proxy.callTool("saveSession")
        let session = try #require(await server.savedSession)

        try await session.work { session in
            try await session.sendResourceUpdated(uri: uri)
            try await session.sendToolListChanged()
            try await session.sendResourceListChanged()
            try await session.sendPromptListChanged()
        }

        var received: [String] = []
        for await event in recorder.events {
            received.append(event)
            if received.count == 4 { break }
        }
        #expect(Set(received) == ["updated loopback://status", "tools", "resources", "prompts"])

        await proxy.disconnect()
    }

    /// A resource a client subscribes to and one the server then reports as updated: the same,
    /// one below it, and the same with the ü decomposed, as in a `URL` made from a file path.
    static let updates = [
        ("loopback://status", "loopback://status"),
        ("file:///project/", "file:///project/a.swift"),
        ("file:///tmp/M%C3%BCller.txt", "file:///tmp/Mu%CC%88ller.txt")
    ]

    @Test("STDIO in-process: resource updates arrive while subscribed, not before or after",
          .timeLimit(.minutes(1)), arguments: [MCPClientEraPreference.legacy, .modern], updates)
    func updatesFollowTheSubscription(era: MCPClientEraPreference, resources: (String, String)) async throws {
        let server = LoopbackNotificationServer()
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        await proxy.setEraPreference(era)
        await proxy.disableModernTimeouts()
        let recorder = NotificationRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        try await proxy.connect()
        #expect(await proxy.negotiatedEra == (era == .legacy ? .legacy : .modern))

        try await expectUpdatesOnlyWhileSubscribed(proxy, to: resources, server: server, recorder: recorder)

        await proxy.disconnect()
    }

    @Test("STDIO in-process: a probe answered too late leaves a legacy session with the same guarantees",
          .timeLimit(.minutes(1)))
    func lateProbeFallsBackToLegacy() async throws {
        let server = LoopbackNotificationServer()
        let relay = LateProbeRelay(server: server)
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        #expect(await proxy.eraPreference == .auto)
        await proxy.setEraProbeTimeout(0.05)
        let recorder = NotificationRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        await proxy.startLinePeer(transport: relay.clientTransport)
        try await proxy.establishConnection(clientName: "tester", clientVersion: "1")
        #expect(await proxy.negotiatedEra == .legacy)

        try await expectUpdatesOnlyWhileSubscribed(proxy, to: Self.updates[0], server: server, recorder: recorder)

        await proxy.disconnect()
        await relay.stop()
    }

    /// Reports a resource as updated before, during and after a subscription,
    /// and expects the client to hear only of the one in between. The line keeps
    /// its order, so once a ping is answered, the client has handled whatever the
    /// server sent before it.
    private func expectUpdatesOnlyWhileSubscribed(
        _ proxy: MCPServerProxy, to resources: (subscribed: String, updated: String),
        server: LoopbackNotificationServer, recorder: NotificationRecorder
    ) async throws {
        let uri = try #require(URL(string: resources.subscribed))
        let updated = try #require(URL(string: resources.updated))
        _ = try await proxy.callTool("saveSession")
        let session = try #require(await server.savedSession)
        func reportUpdate() async throws {
            try await session.work { try await $0.sendResourceUpdated(uri: updated) }
            try await proxy.ping()
        }

        try await reportUpdate()
        #expect(recorder.count == 0)

        try await proxy.subscribeResource(uri: uri)
        #expect(await session.isSubscribedToResource(uri: uri.absoluteString))
        try await reportUpdate()
        #expect(recorder.count == 1)

        try await proxy.unsubscribeResource(uri: uri)
        #expect(!(await session.isSubscribedToResource(uri: uri.absoluteString)))
        try await reportUpdate()
        #expect(recorder.count == 1)
    }
}
