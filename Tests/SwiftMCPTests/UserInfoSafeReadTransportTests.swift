#if Server && Client
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Isolated userinfo transport", .loopbackShared, .timeLimit(.minutes(1)))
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

    @Test("Redirects follow the target within the original deadline without recovery", arguments: [false, true])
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
        server.addRoute(.get, "/target", handler: { request in
            followed.modify { $0 += 1 }
            #if os(Windows) && compiler(<6.5)
            // SwiftCross preserves Authorization; native Foundation may strip it.
            #expect(request.headerFields[.authorization] == "Bearer redirect-test")
            #endif
            let chunks = AsyncStream<Data>.makeStream()
            bodies.modify { $0.append(chunks.continuation) }
            chunks.continuation.yield(Data("target".utf8))
            if !exceedsDeadline { chunks.continuation.finish() }
            return HTTPRouteResponse(status: .ok, body: chunks.stream)
        })
        try await server.start()
        do {
            // Some platforms wait for the redirect body, others follow early.
            // Neither the redirect nor its target may trigger recovery.
            var initial = request(port: server.port)
            initial.setValue("Bearer redirect-test", forHTTPHeaderField: "Authorization")
            if exceedsDeadline {
                let error = await #expect(throws: URLError.self) {
                    _ = try await UserInfoSafeRead.data(for: initial, timeLimit: 4)
                }
                #expect(error?.code == .timedOut)
            } else {
                let (body, response) = try await UserInfoSafeRead.data(for: initial, timeLimit: 20)
                #expect((response as? HTTPURLResponse)?.statusCode == 200)
                #expect(response.url?.path == "/target")
                #expect(body == Data("target".utf8))
                #expect(followed.value == 1)
            }
            #expect(requests.value <= 1)
            #expect(followed.value <= 1)
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    @Test("fetchUserInfo follows a redirecting userinfo endpoint")
    func fetchRedirect() async throws {
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        let requests = HTTPTransportBox(0)
        server.addRoute(.get, "/userinfo", handler: { _ in
            requests.modify { $0 += 1 }
            return HTTPRouteResponse<Data?>(status: .movedPermanently,
                                            headerFields: [.location: "/profile"], body: nil)
        })
        server.addRoute(.get, "/profile", handler: { request in
            #if os(Windows) && compiler(<6.5)
            // SwiftCross preserves Authorization; native Foundation may strip it.
            #expect(request.headerFields[.authorization] == "Bearer redirect-test")
            #endif
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "application/json"],
                                     body: Data(#"{"sub":"redirected","email":"user@example.com","name":"User"}"#.utf8))
        })
        try await server.start()
        do {
            let issuer = URL(string: "http://127.0.0.1:\(server.port)")!
            let configuration = OAuthConfiguration(
                issuer: issuer, authorizationEndpoint: issuer.appendingPathComponent("authorize"),
                tokenEndpoint: issuer.appendingPathComponent("token"), validationTimeLimit: 20)
            let info = await configuration.fetchUserInfo(token: "redirect-test")
            #expect(info?.sub == "redirected")
            #expect(info?.email == "user@example.com")
            #expect(info?.name == "User")
            #expect(requests.value == 1)
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    @Test("A silent read expires once at the original deadline")
    func silentDeadline() async throws {
        let server = try KeepAliveTestServer(neverAnswers: true)
        defer { server.stop() }
        let error = await #expect(throws: URLError.self) {
            _ = try await UserInfoSafeRead.data(for: request(port: server.port), timeLimit: 1)
        }
        #expect(error?.code == .timedOut)
        #expect(server.acceptedConnections <= 1)
    }

    @Test("Cancellation of a silent connection never replays", arguments: [10.0, .infinity])
    func cancelSilentConnection(limit: TimeInterval) async throws {
        let server = try KeepAliveTestServer(neverAnswers: true)
        defer { server.stop() }
        let request = request(port: server.port)
        let work = Task { try await UserInfoSafeRead.data(for: request, timeLimit: limit) }
        defer { work.cancel() }
        let connected = await HTTPTransportTestHelpers.waitForCondition { server.acceptedConnections == 1 }
        try #require(connected)
        work.cancel()
        await #expect(throws: CancellationError.self) { _ = try await work.value }
        #expect(server.acceptedConnections == 1)

        // The cancelled companion may still be retiring. A later call must
        // establish its own connection instead of leasing that companion.
        let next = Task { try await UserInfoSafeRead.data(for: request, timeLimit: limit) }
        defer { next.cancel() }
        let isolated = await HTTPTransportTestHelpers.waitForCondition { server.acceptedConnections == 2 }
        try #require(isolated)
        next.cancel()
        await #expect(throws: CancellationError.self) { _ = try await next.value }
        #expect(server.acceptedConnections == 2)
    }
}
#endif
