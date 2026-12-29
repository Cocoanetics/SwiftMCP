#if Server && Client
import Foundation
import HTTPTypes
import SwiftCross
import Testing
@testable import SwiftMCP

@Suite("Collected HTTP data", .loopbackShared, .timeLimit(.minutes(1)))
struct CollectedHTTPDataTests {
    @Test("Streaming collection preserves the complete body and response")
    func completeBody() async throws {
        let expected = Data((0..<131_073).map { UInt8($0 % 251) })
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/body", handler: { _ in
            HTTPRouteResponse(
                status: .created, headerFields: [.contentType: "application/octet-stream"], body: expected)
        })
        server.addRoute(.get, "/redirect-body", handler: { _ in
            HTTPRouteResponse<Data?>(status: .found, headerFields: [.location: "/body"], body: nil)
        })
        try await server.start()
        do {
            let url = URL(string: "http://127.0.0.1:\(server.port)/body")!
            let (body, response) = try await URLSession.shared.collectedStreamingData(for: URLRequest(url: url))
            #expect(body == expected)
            #expect((response as? HTTPURLResponse)?.statusCode == 201)
            let redirect = URL(string: "http://127.0.0.1:\(server.port)/redirect-body")!
            let (redirectedBody, redirectedResponse) = try await URLSession.shared.swiftMCPData(
                for: URLRequest(url: redirect))
            #expect(redirectedBody == expected)
            #expect((redirectedResponse as? HTTPURLResponse)?.statusCode == 201)
            #expect(redirectedResponse.url?.path == "/body")
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    @Test("Cancelling the collector stops an open body transfer", arguments: [false, true], [false, true])
    func cancellationDuringBody(retire: Bool, delegated: Bool) async throws {
        let fixture = OpenCollectedBody()
        try await fixture.server.start()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        let connection = MCPProxyHTTPSession(configuration: configuration)
        let reading = Task {
            if retire {
                // The same registered-start lifetime used by Windows data(for:).
                return try await connection.start { session in
                    defer { fixture.readingEnded.modify { $0 = true } }
                    return try await session.collectedStreamingData(
                        for: fixture.request, delegate: delegated ? NoRedirectDelegate() : nil,
                        didReceiveBody: { fixture.received.modify { $0 = true } })
                }
            }
            defer { fixture.readingEnded.modify { $0 = true } }
            return try await connection.session.collectedStreamingData(
                for: fixture.request, delegate: delegated ? NoRedirectDelegate() : nil,
                didReceiveBody: { fixture.received.modify { $0 = true } })
        }
        do {
            let started = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                fixture.received.value
            }
            try #require(started, "The collector must consume part of the body before cancellation")
            if retire { connection.retire() } else { reading.cancel() }
            let ended = await HTTPTransportTestHelpers.waitForCondition(timeoutNanoseconds: 5_000_000_000) {
                fixture.readingEnded.value && fixture.terminated.value
            }
            try #require(ended, "Both the underlying read and producer must end while the body remains open")
            await #expect {
                _ = try await reading.value
            } throws: { error in
                error is CancellationError || (error as? URLError)?.code == .cancelled
            }
            try await fixture.stop()
        } catch {
            connection.retire()
            reading.cancel()
            try? await fixture.stop()
            throw error
        }
    }

    @Test("Collected and time-limited data preserve redirect refusal", arguments: [false, true])
    func redirectDelegate(collectDirectly: Bool) async throws {
        let followed = HTTPTransportBox(0)
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/redirect", handler: { _ in
            HTTPRouteResponse(status: .found, headerFields: [.location: "/target"], body: Data("redirect".utf8))
        })
        server.addRoute(.get, "/target", handler: { _ in
            followed.modify { $0 += 1 }
            return HTTPRouteResponse(status: .ok, headerFields: [:], body: Data())
        })
        try await server.start()
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let url = URL(string: "http://127.0.0.1:\(server.port)/redirect")!
            let result: (Data, URLResponse)
            if collectDirectly {
                result = try await session.collectedStreamingData(
                    for: URLRequest(url: url), delegate: session.delegate as? any URLSessionTaskDelegate)
            } else {
                result = try await session.data(for: URLRequest(url: url), timeLimit: 5)
            }
            #if canImport(FoundationNetworking) && !(os(Windows) && compiler(<6.5))
            // FoundationNetworking's own data(for:) drops the body of a refused redirect.
            let keepsBody = collectDirectly
            #else
            let keepsBody = true
            #endif
            if keepsBody { #expect(result.0 == Data("redirect".utf8)) }
            #expect((result.1 as? HTTPURLResponse)?.statusCode == 302)
            #expect(followed.value == 0)
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    @Test("A challenged request returns the 401 and its body to forwarding")
    func unauthorizedResponse() async throws {
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/challenge", handler: { _ in
            HTTPRouteResponse(
                status: .unauthorized, headerFields: [.wwwAuthenticate: "Basic realm=\"issuer\""],
                body: Data("invalid_client".utf8))
        })
        try await server.start()
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let url = URL(string: "http://127.0.0.1:\(server.port)/challenge")!
            let (body, response) = try await session.collectedStreamingData(
                for: URLRequest(url: url, timeoutInterval: 10),
                delegate: session.delegate as? any URLSessionTaskDelegate)
            #expect((response as? HTTPURLResponse)?.statusCode == 401)
            #expect(body == Data("invalid_client".utf8))
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    @Test("Forwarding's whole-response deadline cancels an unfinished redirect body",
          arguments: [UInt64(0), 750_000_000])
    func unfinishedRedirectDeadline(responseDelay: UInt64) async throws {
        let followed = HTTPTransportBox(0)
        let sent = HTTPTransportBox(0)
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/ready", handler: { _ in
            HTTPRouteResponse(status: .ok, headerFields: [.connection: "close"], body: Data("ready".utf8))
        })
        server.addRoute(.get, "/redirect", handler: { _ in
            // Model a fixture that takes longer than the old 0.5s deadline to respond.
            try await Task.sleep(nanoseconds: responseDelay)
            let chunks = AsyncStream<Data>(unfolding: {
                guard !Task.isCancelled else { return nil }
                try? await Task.sleep(nanoseconds: 20_000_000)
                guard !Task.isCancelled else { return nil }
                sent.modify { $0 += 1 }
                return Data("still redirecting".utf8)
            })
            return HTTPRouteResponse(status: .found, headerFields: [.location: "/target"], body: chunks)
        })
        server.addRoute(.get, "/target", handler: { _ in
            followed.modify { $0 += 1 }
            return HTTPRouteResponse<Data?>(status: .ok, body: nil)
        })
        try await server.start()
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        do {
            let base = "http://127.0.0.1:\(server.port)"
            // start() binds the listener; a complete request also checks the session and
            // route machinery before the shorter, whole-response deadline is measured.
            let readyURL = URL(string: base + "/ready")!
            let (readyBody, readyResponse) = try await session.data(for: URLRequest(url: readyURL), timeLimit: 10)
            try #require((readyResponse as? HTTPURLResponse)?.statusCode == 200)
            try #require(readyBody == Data("ready".utf8))
            let readyClosed = await HTTPTransportTestHelpers.waitForCondition { server.adapterConnectionCount == 0 }
            try #require(readyClosed, "The readiness connection must close before measuring cancellation")

            let url = URL(string: base + "/redirect")!
            // Allow scheduling headroom on loaded runners. The body keeps arriving every
            // 20ms and never finishes, so this still tests a whole-response deadline.
            let start = ProcessInfo.processInfo.systemUptime
            let error = await #expect(throws: URLError.self) {
                _ = try await session.data(for: URLRequest(url: url), timeLimit: 5)
            }
            #expect(error?.code == .timedOut)
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            #expect(elapsed >= 4.5 && elapsed < 15)
            #expect(sent.value > 1, "The deadline must interrupt a response that has already started streaming")
            #expect(followed.value == 0)
            #expect(await HTTPTransportTestHelpers.waitForCondition { server.adapterConnectionCount == 0 })
            try await server.stop()
        } catch { try? await server.stop(); throw error }
    }

    #if os(Windows) && compiler(<6.5)
    @Test("A complete request does not wait behind four open streams")
    func fourOpenStreams() async throws {
        let continuations = HTTPTransportBox<[AsyncStream<Data>.Continuation]>([])
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/stream", handler: { _ in
            let chunks = AsyncStream<Data>.makeStream()
            chunks.continuation.yield(Data(": open\n\n".utf8))
            continuations.modify { $0.append(chunks.continuation) }
            return HTTPRouteResponse(
                status: .ok, headerFields: [.contentType: "text/event-stream"], body: chunks.stream)
        })
        server.addRoute(.get, "/body", handler: { _ in
            HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: Data("done".utf8))
        })
        try await server.start()
        let configuration = URLSessionConfiguration.default
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForRequest = 10
        let session = MCPProxyHTTPSession(configuration: configuration)
        let base = "http://127.0.0.1:\(server.port)"
        let heartbeat = Task {
            while !Task.isCancelled {
                continuations.value.forEach { $0.yield(Data(": alive\n\n".utf8)) }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        defer { heartbeat.cancel() }
        // Each stream has its own consumer; the response bytes stay alive until
        // the complete POST-like request finishes or cleanup cancels them.
        let ready = HTTPTransportBox(0)
        let ended = HTTPTransportBox(0)
        let streams = (0..<4).map { _ in
            Task {
                defer { ended.modify { $0 += 1 } }
                let (bytes, _) = try await session.bytes(for: URLRequest(url: URL(string: base + "/stream")!))
                ready.modify { $0 += 1 }
                for try await _ in bytes { try Task.checkCancellation() }
            }
        }
        do {
            let opened = await HTTPTransportTestHelpers.waitForCondition { ready.value == 4 }
            try #require(opened)
            #expect(ended.value == 0)
            let (body, _) = try await session.data(for: URLRequest(url: URL(string: base + "/body")!))
            #expect(body == Data("done".utf8))
            #expect(ended.value == 0)
            await finish(streams, continuations: continuations, session: session)
            try await server.stop()
        } catch {
            await finish(streams, continuations: continuations, session: session)
            try? await server.stop()
            throw error
        }
    }
    private func finish(
        _ streams: [Task<Void, Error>],
        continuations: HTTPTransportBox<[AsyncStream<Data>.Continuation]>,
        session: MCPProxyHTTPSession
    ) async {
        continuations.value.forEach { $0.finish() }
        streams.forEach { $0.cancel() }
        session.retire()
        for stream in streams { _ = try? await stream.value }
    }

    #endif
}
/// The server never ends this response until test cleanup. Its cancellation
/// callback therefore proves the peer left, independently of the caller's result.
private struct OpenCollectedBody: Sendable {
    let server: HTTPSSETransport
    let received = HTTPTransportBox(false)
    let readingEnded = HTTPTransportBox(false)
    let terminated: HTTPTransportBox<Bool>
    private let continuation: AsyncStream<Data>.Continuation

    var request: URLRequest {
        URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/body")!)
    }

    init() {
        let ended = HTTPTransportBox(false)
        let chunks = AsyncStream<Data>.makeStream()
        chunks.continuation.onTermination = { _ in ended.modify { $0 = true } }
        // Exceed URLSession.AsyncBytes' read-ahead buffer without ending the body.
        chunks.continuation.yield(Data(repeating: 0x61, count: 65_536))
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/body", handler: { _ in
            HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: chunks.stream)
        })
        self.server = server
        terminated = ended
        continuation = chunks.continuation
    }

    func stop() async throws {
        continuation.finish()
        try await server.stop()
    }
}
#endif
