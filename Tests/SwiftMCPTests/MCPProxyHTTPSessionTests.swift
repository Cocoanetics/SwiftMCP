#if Client
import Testing
import SwiftCross
@testable import SwiftMCP

/// `retire()` must end work even when the Foundation call behind it ignores
/// cancellation, as SwiftCross's `bytes(for:)` shim does until headers arrive
/// off Apple platforms. (#277)
@Suite("MCPProxyHTTPSession retirement", .timeLimit(.minutes(1)))
struct MCPProxyHTTPSessionTests {
    @Test("Retiring fails a start whose Foundation call ignores cancellation")
    func retireFailsUncancellableStart() async throws {
        let session = MCPProxyHTTPSession(configuration: .default)
        let call = StartGate()
        let request = Task {
            try await session.start { _ in
                // Stands in for a call that neither returns nor observes cancellation.
                await call.pass()
                return 1
            }
        }
        await call.waitForArrival()

        session.retire()
        await #expect(throws: CancellationError.self) {
            _ = try await request.value
        }
        await call.release()
    }

    @Test("Retiring cancels an operation still reading its response")
    func retireCancelsRunningOperation() async throws {
        let session = MCPProxyHTTPSession(configuration: .default)
        let running = StartGate()
        let operation = Task {
            try await session.run {
                await running.pass()
                // Reading a body until cancelled.
                while true {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
            }
        }
        await running.waitForArrival()
        await running.release()

        session.retire()
        await #expect(throws: CancellationError.self) {
            try await operation.value
        }
    }

    @Test("A retired session refuses new starts and operations")
    func retiredSessionRefusesWork() async throws {
        let session = MCPProxyHTTPSession(configuration: .default)
        session.retire()

        await #expect(throws: CancellationError.self) {
            _ = try await session.start { _ in 1 }
        }
        await #expect(throws: CancellationError.self) {
            _ = try await session.run { 1 }
        }
        #expect(session.startedTasks == 0)
    }

    #if canImport(FoundationNetworking)
    @Test("Off Apple, connections share one Foundation session that retiring never invalidates")
    func connectionsShareFoundationSession() async throws {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForResource = 1234
        let first = MCPProxyHTTPSession(configuration: configuration)
        for _ in 0..<20 {
            // Reconnecting must not create (and later release) a session each time.
            let next = MCPProxyHTTPSession(configuration: configuration)
            #expect(next.session === first.session)
            next.retire()
        }
        first.retire()

        // Still usable: corelibs traps on creating a task in an invalidated session.
        let task = first.session.dataTask(with: URL(string: "http://127.0.0.1:9/")!)
        task.cancel()

        let other = URLSessionConfiguration.default
        other.timeoutIntervalForResource = 4321
        #expect(MCPProxyHTTPSession(configuration: other).session !== first.session)
    }
    #endif

    /// The answer to a request that waited for a connection can get lost on Windows (#457).
    @Test("On Windows, the client's requests never wait for a connection")
    func requestsDoNotWaitForConnections() async throws {
        let url = try #require(URL(string: "http://127.0.0.1:9/mcp"))
        let proxy = MCPServerProxy(config: .sse(config: MCPServerSseConfig(url: url)))
        let limit = try await proxy.sharedURLSession().session.configuration.httpMaximumConnectionsPerHost
        #if os(Windows)
        #expect(limit == 0)
        #else
        #expect(limit == URLSessionConfiguration.default.httpMaximumConnectionsPerHost)
        #endif
    }
}
#endif
