#if Server && Client
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Userinfo recovery transport", .loopbackShared, .timeLimit(.minutes(1)))
struct UserInfoSafeReadTransportTests {
    private func request(port: Int) -> URLRequest {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/userinfo")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    @Test("Successful reads use different TCP connections even on one origin")
    func freshTransport() async throws {
        let server = try KeepAliveTestServer()
        defer { server.stop() }
        let first = try await UserInfoSafeRead.data(for: request(port: server.port), timeLimit: 10)
        let second = try await UserInfoSafeRead.data(for: request(port: server.port), timeLimit: 10)
        #expect(String(data: first.0, encoding: .utf8) == "conn=1:")
        #expect(String(data: second.0, encoding: .utf8) == "conn=2:")
        #expect(server.acceptedConnections == 2)
    }

    @Test("Cancellation of a silent connection does not start recovery")
    func cancelSilentConnection() async throws {
        let server = try KeepAliveTestServer(neverAnswers: true)
        defer { server.stop() }
        let request = request(port: server.port)
        let work = Task { try await UserInfoSafeRead.data(for: request, timeLimit: 10) }
        defer { work.cancel() }
        let connected = await HTTPTransportTestHelpers.waitForCondition { server.acceptedConnections == 1 }
        try #require(connected)
        work.cancel()
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(server.acceptedConnections == 1)
    }
}
#endif
