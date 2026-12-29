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

    @Test("Unlimited validation reaches the transport")
    func unlimited() async throws {
        let server = try KeepAliveTestServer()
        defer { server.stop() }
        let (body, _) = try await UserInfoSafeRead.data(for: request(port: server.port), timeLimit: .infinity)
        #expect(String(data: body, encoding: .utf8) == "conn=1:")
        #expect(server.acceptedConnections == 1)
    }

    #if canImport(Darwin) || (os(Windows) && compiler(<6.5))
    // Production selects recovery only on affected Windows builds. Darwin also
    // delivers redirect callbacks before the body completes, so it can exercise
    // this regression locally. FoundationNetworking on Linux buffers redirects
    // before notifying the caller and cannot model that early progress signal.
    @Test("Redirect headers forbid recovery while the body stalls", arguments: [false, true])
    func stalledRedirect(exceedsDeadline: Bool) async throws {
        let requests = HTTPTransportBox(0)
        let bodies = HTTPTransportBox<[AsyncStream<Data>.Continuation]>([])
        defer { for body in bodies.value { body.finish() } }
        let followed = HTTPTransportBox(0)
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/userinfo", handler: { _ in
            requests.modify { $0 += 1 }
            let chunks = AsyncStream<Data>.makeStream()
            bodies.modify { $0.append(chunks.continuation) }
            chunks.continuation.yield(Data("redirect".utf8))
            if !exceedsDeadline {
                let finish = Task {
                    defer { chunks.continuation.finish() }
                    do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                }
                chunks.continuation.onTermination = { _ in finish.cancel() }
            }
            return HTTPRouteResponse(status: .found, headerFields: [.location: "/target"], body: chunks.stream)
        })
        server.addRoute(.get, "/target", handler: { _ in
            followed.modify { $0 += 1 }
            return HTTPRouteResponse<Data?>(status: .ok, body: nil)
        })
        try await server.start()
        do {
            // A refused redirect is buffered by SwiftCross on affected Windows
            // builds. Native Foundation may return it without waiting for its body.
            if exceedsDeadline {
                let error = await #expect(throws: URLError.self) {
                    _ = try await UserInfoSafeRead.data(for: request(port: server.port), timeLimit: 4)
                }
                #expect(error?.code == .timedOut)
            } else {
                let (body, response) = try await UserInfoSafeRead.data(for: request(port: server.port), timeLimit: 4)
                #expect((response as? HTTPURLResponse)?.statusCode == 302)
                #if os(Windows) && compiler(<6.5)
                #expect(body == Data("redirect".utf8))
                #else
                _ = body
                #endif
            }
            #expect(requests.value == 1)
            #expect(followed.value == 0)
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    #endif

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
