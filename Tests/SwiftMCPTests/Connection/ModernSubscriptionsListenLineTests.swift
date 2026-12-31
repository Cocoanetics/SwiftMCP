#if Server
import Testing
import Foundation
@testable import SwiftMCP

extension ModernSubscriptionsListenTests {
    @Test("A line server that would apply listens out of order keeps the newest filter", .timeLimit(.minutes(1)))
    func lineListenReorderKeepsNewestFilter() async throws {
        let server = ListenReorderTestServer()
        let relay = ReorderingListenRelay(server: server)
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        let recorder = ListenResourceRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        await proxy.setNotificationHandler("notifications/tools/list_changed", as: JSONValue.self) { _ in }
        await proxy.setEraPreference(.modern)
        await proxy.disableModernTimeouts()
        await proxy.startLinePeer(transport: relay.clientTransport)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                await relay.stop()
            }
        }
        try await proxy.establishConnection(clientName: "tester", clientVersion: "1")
        #expect(await proxy.negotiatedEra == .modern)

        // The connect-time listen is out and held back by the relay.
        let firstSent = await HTTPTransportTestHelpers.waitForCondition { relay.listenCount == 1 }
        try #require(firstSent, "The connect-time listen reached the relay")

        let uri = ListenReorderTestServer.statusURI
        try await proxy.subscribeResource(uri: uri)
        #expect(await proxy.subscribedResourceURIs == [uri])

        _ = try await proxy.callTool("touch")
        let delivered = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
            recorder.uris.contains(uri)
        }
        #expect(delivered, "The server keeps the newest filter, so the resource update arrives")
    }

    @Test("A line listen the server never acknowledges does not hold back later filters", .timeLimit(.minutes(1)))
    func unacknowledgedLineListenReleasesTurn() async throws {
        let fake = FakeLineServer { message in
            guard case .request(let request) = message else { return nil }
            switch request.method {
            case "server/discover":
                return FakeLineServer.ok(request, FakeLineServer.discoverResult(
                    [MCPProtocolVersion.modern],
                    capabilities: ["resources": .object(["subscribe": .bool(true)])]
                ))
            default:
                return nil   // subscriptions/listen stays open, never acknowledged
            }
        }
        let proxy = await makeModernProxy(fake, preference: .modern)
        await proxy.setListenAcknowledgementTimeout(200_000_000)
        try await proxy.establishConnection(clientName: "tester", clientVersion: "1")

        let uri = try #require(URL(string: "fake://status"))
        await #expect(throws: MCPServerProxyError.self) {
            try await proxy.subscribeResource(uri: uri)
        }
        // The failed subscription is withdrawn with a successor listen, which
        // must still reach the server although its predecessor was never answered.
        let followed = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 3_000_000_000) {
            fake.requests("subscriptions/listen").count >= 2
        }
        #expect(followed, "The successor listen was sent after the acknowledgement timeout")
        await proxy.disconnect()
    }
}

private extension MCPServerProxy {
    func setListenAcknowledgementTimeout(_ nanoseconds: UInt64) {
        listenAcknowledgementTimeout = nanoseconds
    }
}
#endif
