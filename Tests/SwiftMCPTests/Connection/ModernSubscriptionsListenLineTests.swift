#if Server
import Testing
import Foundation
@testable import SwiftMCP

extension ModernSubscriptionsListenTests {
    @Test("A line server that would apply listens out of order keeps the newest filter")
    func lineListenReorderKeepsNewestFilter() async throws {
        let server = ListenReorderTestServer()
        let relay = ReorderingListenRelay(server: server)
        let proxy = MCPServerProxy(config: .stdioHandles(server: server))
        let recorder = ListenResourceRecorder()
        await proxy.setResourceNotificationHandler(recorder)
        await proxy.setNotificationHandler("notifications/tools/list_changed", as: JSONValue.self) { _ in }
        await proxy.setEraPreference(.modern)
        await proxy.startLinePeer(transport: relay.clientTransport)
        defer {
            LoopbackTeardown.run {
                await proxy.disconnect()
                relay.stop()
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
}
#endif
