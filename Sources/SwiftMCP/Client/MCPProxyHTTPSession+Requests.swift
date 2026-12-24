#if Client
import SwiftCross

/// Requests on a connection's session, and what happens when the server closes
/// the HTTP connection under one.
///
/// Either side may close a kept-alive connection at any time, so a request can
/// go out on a pooled connection the server is closing at that moment, because
/// it restarts or its idle timeout is up. `URLSession` then repeats a GET by
/// itself but fails a POST with `URLError.networkConnectionLost`: the server may
/// have acted on it already. Following RFC 9110, section 9.2.2, such a POST is
/// sent once more in two cases only:
///
/// - The task's metrics show that it never went out in full, so the server
///   cannot have run it.
/// - Its caller says that the server may receive it twice (`isRepeatable`).
///
/// Any other request may have run, a tool call with all its effects. Its error
/// stands, and calling again is the application's decision.
///
/// Off Apple platforms SwiftCross's `bytes(for:)` takes no task delegate that
/// could tell what was sent, so requests pass through unchanged there.
extension MCPProxyHTTPSession {
    func bytes(
        for request: URLRequest,
        isRepeatable: Bool = false
    ) async throws -> (URLSession.AsyncBytes, URLResponse) {
        #if canImport(FoundationNetworking)
        try await start { session in try await session.bytes(for: request) }
        #else
        try await start(request, isRepeatable: isRepeatable) { session, delegate in
            try await session.bytes(for: request, delegate: delegate)
        }
        #endif
    }

    func data(
        for request: URLRequest,
        isRepeatable: Bool = false
    ) async throws -> (Data, URLResponse) {
        #if canImport(FoundationNetworking)
        try await start { session in try await session.data(for: request) }
        #else
        try await start(request, isRepeatable: isRepeatable) { session, delegate in
            try await session.data(for: request, delegate: delegate)
        }
        #endif
    }

    #if !canImport(FoundationNetworking)
    private func start<Value>(
        _ request: URLRequest,
        isRepeatable: Bool,
        _ operation: @escaping @Sendable (URLSession, (any URLSessionTaskDelegate)?) async throws -> Value
    ) async throws -> Value {
        let transmission = RequestTransmission()
        do {
            return try await start { session in try await operation(session, transmission) }
        } catch let error as URLError where error.code == .networkConnectionLost
            && request.httpMethod == "POST"
            && (isRepeatable || transmission.wasCutShort) {
            return try await start { session in
                // The session's other idle connections lead to the same server
                // and may be closing too. `flush()` is documented to drop them
                // but does not (macOS 27.2), so the request gets its new
                // connection from a session of its own.
                let fresh = URLSession(configuration: session.configuration)
                defer { fresh.finishTasksAndInvalidate() }
                return try await operation(fresh, nil)
            }
        }
    }
    #endif
}

#if !canImport(FoundationNetworking)
/// Learns from the task's metrics how far a request got.
private final class RequestTransmission: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var isKnownCutShort = false

    /// Whether the request certainly never went out in full. `false` does not
    /// mean that it did: when a write fails, the metrics record an end for the
    /// cut-off request all the same.
    var wasCutShort: Bool { lock.withLock { isKnownCutShort } }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        // The lookup in the local cache is listed as a transaction of its own.
        let attempts = metrics.transactionMetrics.filter { $0.resourceFetchType != .localCache }
        let cutShort = !attempts.isEmpty && attempts.allSatisfy {
            $0.resourceFetchType == .networkLoad && $0.requestEndDate == nil
        }
        lock.withLock { isKnownCutShort = cutShort }
    }
}
#endif
#endif
