#if Server
// Reproduces the MissionControl "zombie session" defect: a client that connects
// immediately at server start, subscribes, and holds a general GET stream must
// receive `notifications/resources/updated` broadcasts. See the production
// incident of 2026-08-12 (session healthy for POSTs and keepalives, but no
// pushes for 10+ hours).

import Foundation
import Testing
import SwiftCross
@testable import SwiftMCP

@MCPServer(name: "PushFixtureServer")
final class PushFixtureServer {
    /// A subscribable resource, so `exposesResources` is true and
    /// `resources/subscribe` is accepted.
    @MCPResource("push://status")
    func status() -> String {
        return "ok"
    }
}

@Suite("Broadcast resource-updated delivery", .serialized, .loopbackShared)
struct BroadcastResourceUpdatedTests {

    static let subscribedURIs: [String] = (0..<10).map { "push://resource/\($0)" }

    /// Mirrors the production client: initialize, then fire the general GET
    /// stream and the subscribe POSTs concurrently, then broadcast and assert
    /// the notification arrives on the general stream.
    @Test func clientConnectingAtBootReceivesBroadcasts() async throws {
        for iteration in 0..<3 {
            let (transport, baseURL) = try await HTTPTransportTestHelpers.startTransport(
                server: PushFixtureServer()
            )

            do {
                try await runBootWindowScenario(
                    transport: transport,
                    baseURL: baseURL,
                    iteration: iteration
                )
            } catch {
                try? await transport.stop()
                throw error
            }

            try await transport.stop()
        }
    }

    private func runBootWindowScenario(
        transport: HTTPSSETransport,
        baseURL: URL,
        iteration: Int
    ) async throws {
        let mcpURL = baseURL.appendingPathComponent("mcp")
        let urlSession = URLSession(configuration: .ephemeral)

        // 1. initialize — the first request the server ever sees.
        let (sessionID, initEvents) = try await Self.naming("initialize (iteration \(iteration))", on: transport) {
            try await HTTPTransportTestHelpers.initializeSession(url: mcpURL, urlSession: urlSession)
        }
        #expect(HTTPTransportTestHelpers.responseEvent(initEvents, id: 1) != nil)

        // 2. General GET stream and the 10 subscribe POSTs race, as the real
        //    client does (connect() starts the GET task and returns; the app
        //    then subscribes immediately).
        let streamRequest = HTTPTransportTestHelpers.generalSSERequest(
            url: mcpURL, sessionID: sessionID
        )
        let capture = HTTPTransportTestHelpers.openStreamingRequest(
            streamRequest, urlSession: urlSession
        )

        try await subscribeAll(
            transport: transport, mcpURL: mcpURL, sessionID: sessionID, urlSession: urlSession, iteration: iteration)

        // 3. The general stream must be up before broadcasting: wait for its
        //    priming event (a data event carrying the resume anchor).
        let streamLive = await HTTPTransportTestHelpers.waitForCondition {
            capture.response.value?.statusCode == 200 && !capture.events.value.isEmpty
        }
        #expect(streamLive, "general stream never became live (iteration \(iteration))")

        // 4. Broadcast to one of the subscribed URIs.
        let updatedURI = URL(string: Self.subscribedURIs[iteration % Self.subscribedURIs.count])!
        await transport.broadcastResourceUpdated(uri: updatedURI)

        // 5. The push must arrive on the general stream.
        let received = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 10_000_000_000) {
            HTTPTransportTestHelpers.notificationEvent(
                capture.events.value, method: "notifications/resources/updated"
            ) != nil
        }

        if !received {
            let diagnostics = await Self.dumpRoutingState(transport: transport, sessionID: sessionID)
            Issue.record(
                "notifications/resources/updated never arrived (iteration \(iteration)); \(diagnostics)"
            )
        }

        capture.task.cancel()
        urlSession.invalidateAndCancel()
    }

    /// Subscribe to every URI concurrently, as the real client's requests race
    /// the general GET during connect.
    private func subscribeAll(
        transport: HTTPSSETransport,
        mcpURL: URL,
        sessionID: String,
        urlSession: URLSession,
        iteration: Int
    ) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (index, uri) in Self.subscribedURIs.enumerated() {
                group.addTask {
                    let subscribe = JSONRPCMessage.request(
                        id: 100 + index,
                        method: "resources/subscribe",
                        params: ["uri": .string(uri)]
                    )
                    let request = try HTTPTransportTestHelpers.streamablePOSTRequest(
                        url: mcpURL, message: subscribe, sessionID: sessionID
                    )
                    let step = "subscribe \(uri) (iteration \(iteration))"
                    let (response, events) = try await Self.naming(step, on: transport, sessionID: sessionID) {
                        try await HTTPTransportTestHelpers.readFiniteSSEResponse(request, urlSession: urlSession)
                    }
                    #expect(response.statusCode == 200)
                    guard HTTPTransportTestHelpers.responseEvent(events, id: 100 + index) != nil else {
                        throw TestError("subscribe \(uri) did not return a result (iteration \(iteration))")
                    }
                }
            }
            try await group.waitForAll()
        }
    }

    /// Runs one request. If it fails, the error says which one it was and what the server knew by
    /// then: on Windows a request once got no answer for a minute, and only the URL error was left (#457).
    private static func naming<T: Sendable>(
        _ step: String, on transport: HTTPSSETransport, sessionID: String? = nil,
        _ request: @Sendable () async throws -> T
    ) async throws -> T {
        do {
            return try await request()
        } catch {
            let state = await dumpRoutingState(transport: transport, sessionID: sessionID)
            throw TestError("\(step) failed: \(error); \(state)")
        }
    }

    /// Snapshot the transport and session-manager routing state for a failed iteration.
    static func dumpRoutingState(transport: HTTPSSETransport, sessionID: String? = nil) async -> String {
        let manager = transport.sessionManager
        let listenSubscriptions = await manager.listenSubscriptions
        let attached = Set(await manager.attachedStreamIDs())
        let activeListenStreams = listenSubscriptions.keys.filter { attached.contains($0) }.count
        let listenResources = listenSubscriptions.values.reduce(0) { $0 + $1.filter.resourceSubscriptions.count }
        var parts = [
            "connections=\(transport.adapterConnectionCount)",
            "attachedStreams=\(attached.count)",
            "sessions=\(await manager.sessionIDs.count)",
            "listenStreams=\(listenSubscriptions.count)",
            "listenActive=\(activeListenStreams)",
            "listenResources=\(listenResources)"
        ]
        guard let sessionID, !sessionID.isEmpty else {
            return parts.joined(separator: " ")
        }
        guard let sessionUUID = UUID(uuidString: sessionID) else {
            parts.append("session=malformed(\(sessionID))")
            return parts.joined(separator: " ")
        }
        let hasSession = await manager.hasSession(id: sessionUUID)
        let primary = await manager.primaryGeneralStreamID(for: sessionUUID)
        let active = await manager.hasActivePrimaryGeneralConnection(for: sessionUUID)
        var subscribed: Set<String> = []
        if let session = await manager.existingSession(id: sessionUUID) {
            for uri in subscribedURIs {
                guard await session.isSubscribedToResource(uri: uri) else { continue }
                subscribed.insert(uri)
            }
        }
        parts.append("hasSession=\(hasSession)")
        parts.append("primaryStream=\(String(describing: primary))")
        parts.append("primaryActive=\(active)")
        parts.append("subscriptionsRecorded=\(subscribed.count)/\(subscribedURIs.count)")
        return parts.joined(separator: " ")
    }
}
#endif
