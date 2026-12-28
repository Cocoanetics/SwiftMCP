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

    @Test("Retiring a data request cancels a body already being collected")
    func retirementDuringBody() async throws {
        let chunks = AsyncStream<Data>.makeStream()
        let arrived = AsyncStream<Void>.makeStream()
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/body", handler: { _ in
            arrived.continuation.yield(())
            return HTTPRouteResponse(status: .ok, headerFields: [.contentType: "text/plain"], body: chunks.stream)
        })
        try await server.start()
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 10
        let connection = MCPProxyHTTPSession(configuration: configuration)
        let url = URL(string: "http://127.0.0.1:\(server.port)/body")!
        let reading = Task { try await connection.data(for: URLRequest(url: url)) }
        do {
            for await _ in arrived.stream { break }
            chunks.continuation.yield(Data("partial".utf8))
            let nativeTasks = await withCheckedContinuation { continuation in
                connection.session.getAllTasks { continuation.resume(returning: $0.count) }
            }
            #if os(Windows) && compiler(<6.5)
            // Fails with native data(for:): that task belongs to the original
            // session, rather than SwiftCross's protected companion pool.
            #expect(nativeTasks == 0)
            #else
            #expect(nativeTasks == 1)
            #endif
            connection.retire()
            await #expect(throws: CancellationError.self) { _ = try await reading.value }
            chunks.continuation.finish()
            try await server.stop()
        } catch {
            connection.retire()
            chunks.continuation.finish()
            reading.cancel()
            try? await server.stop()
            throw error
        }
    }

    @Test("Time-limited data collection preserves the session's redirect delegate")
    func redirectDelegate() async throws {
        let followed = HTTPTransportBox(0)
        let server = HTTPSSETransport(host: "127.0.0.1", port: 0)
        server.addRoute(.get, "/redirect", handler: { _ in
            HTTPRouteResponse<Data?>(status: .found, headerFields: [.location: "/target"], body: nil)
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
            let (_, response) = try await session.data(for: URLRequest(url: url), timeLimit: 5)
            #expect((response as? HTTPURLResponse)?.statusCode == 302)
            #expect(followed.value == 0)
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
#endif
