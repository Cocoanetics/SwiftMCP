#if Client
import Testing
import SwiftCross
@testable import SwiftMCP

@Suite("MCPServerProxy typed cancellation")
struct MCPServerProxyCancellationTests {
    enum Failure: CaseIterable, Sendable {
        case swiftCancellation
        case urlCancellation
        case connection

        var error: Error {
            switch self {
            case .swiftCancellation: return CancellationError()
            case .urlCancellation: return URLError(.cancelled)
            case .connection: return URLError(.networkConnectionLost)
            }
        }

        func matches(_ error: Error) -> Bool {
            if self == .connection {
                guard case MCPServerProxyError.communicationError(let description) = error else { return false }
                return description == self.error.localizedDescription
            }
            return error is CancellationError
        }
    }

    private let url = URL(string: "http://127.0.0.1:9/mcp")!

    @Test("SSE body failures preserve cancellation and connection errors", arguments: Failure.allCases)
    func streamFailure(failure: Failure) async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        let session = MCPProxyHTTPSession(configuration: .ephemeral)
        defer { session.retire() }
        let bytes = AsyncThrowingStream<UInt8, Error> { $0.finish(throwing: failure.error) }

        await #expect {
            try await proxy.readStreamableSSE(
                asyncBytes: bytes, session: session, endpointURL: url,
                sseConfig: MCPServerSseConfig(url: url), requestID: 1,
                lastEventID: nil, retryMilliseconds: 0
            )
        } throws: { failure.matches($0) }
    }

    @Test("Cancellation never resumes an SSE stream with an event ID", arguments: [
        Failure.swiftCancellation, .urlCancellation
    ])
    func cancellationDoesNotResume(failure: Failure) async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        let session = MCPProxyHTTPSession(configuration: .ephemeral)
        defer { session.retire() }
        let bytes = AsyncThrowingStream<UInt8, Error> { continuation in
            for byte in "id: resume-point\ndata:\n\n".utf8 {
                continuation.yield(byte)
            }
            continuation.finish(throwing: failure.error)
        }

        await #expect(throws: CancellationError.self) {
            try await proxy.readStreamableSSE(
                asyncBytes: bytes, session: session, endpointURL: url,
                sseConfig: MCPServerSseConfig(url: url), requestID: 1,
                lastEventID: nil, retryMilliseconds: 0
            )
        }
        #expect(session.startedTasks == 0)
    }

    @Test("A cancelled task sees cancellation even when the stream ends normally")
    func cancelledTaskAtEndOfStream() async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        let session = MCPProxyHTTPSession(configuration: .ephemeral)
        defer { session.retire() }
        let bytes = AsyncThrowingStream<UInt8, Error> { $0.finish() }
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await proxy.readStreamableSSE(
                asyncBytes: bytes, session: session, endpointURL: url,
                sseConfig: MCPServerSseConfig(url: url), requestID: 1,
                lastEventID: nil, retryMilliseconds: 0
            )
        }
        await #expect(throws: CancellationError.self) { try await request.value }
        #expect(session.startedTasks == 0)
    }

    @Test("Stream termination preserves typed cancellation", arguments: Failure.allCases)
    func lifecycleFailure(failure: Failure) async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        await proxy.handleStreamTermination(failure.error, generation: 0)
        let error = try #require(await proxy.streamFailure)
        #expect(failure.matches(error))
    }

    @Test("Task cancellation takes precedence over a connection failure")
    func cancelledTaskWithConnectionFailure() async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await proxy.handleStreamTermination(URLError(.networkConnectionLost), generation: 0)
        }.value
        #expect(await proxy.streamFailure is CancellationError)
    }

    @Test("Listen acknowledgement preserves cancellation and connection errors", arguments: Failure.allCases)
    func listenFailure(failure: Failure) async throws {
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        await #expect {
            try await proxy.listenWithFailure(failure.error)
        } throws: { failure.matches($0) }
        await proxy.disconnect()
    }

    @Test("Existing typed proxy failures remain unchanged")
    func typedProxyFailure() {
        let error = MCPServerProxy.communicationFailure(MCPServerProxyError.sessionInvalidated)
        guard case MCPServerProxyError.sessionInvalidated = error else {
            Issue.record("Expected sessionInvalidated, got \(error)")
            return
        }
    }
}

private extension MCPServerProxy {
    func listenWithFailure(_ error: Error) async throws -> SubscriptionFilter {
        negotiatedEra = .modern
        streamFailure = error
        subscribedResourceURIs.insert(URL(string: "test://pending")!)
        refreshListenSubscription()
        return try await awaitListenAcknowledgement()
    }
}
#endif
