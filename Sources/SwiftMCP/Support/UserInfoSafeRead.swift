#if Server
import SwiftCross

/// This isolated read is private to the internal, buffered OIDC GET. Never use this for
/// forwarded OAuth requests, token exchange, tools, webhooks or event streams.
internal enum UserInfoSafeRead {
    typealias Attempt = @Sendable (TimeInterval) async throws -> (Data, URLResponse)

    /// One attempt only: Foundation can hide redirect headers until the body
    /// completes, so a silent connection cannot be distinguished from progress.
    /// Production uses monotonic uptime, never the wall clock.
    static func run(
        timeLimit: TimeInterval,
        now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        attempt: Attempt
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard timeLimit == .infinity || (timeLimit.isFinite && timeLimit > 0) else {
            throw URLError(.timedOut)
        }
        let deadline = timeLimit == .infinity ? .infinity : now() + timeLimit
        guard timeLimit == .infinity || deadline.isFinite else { throw URLError(.timedOut) }
        let result = try await attempt(deadline)
        try Task.checkCancellation()
        guard now() < deadline else { throw URLError(.timedOut) }
        return result
    }

    static func data(for request: URLRequest, timeLimit: TimeInterval) async throws -> (Data, URLResponse) {
        // Defence in depth: only the request built by requestUserInfo is eligible.
        guard request.httpMethod == "GET", request.url?.lastPathComponent == "userinfo",
              request.httpBody == nil, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "Accept") == "application/json" else {
            throw URLError(.unsupportedURL)
        }
        return try await run(timeLimit: timeLimit) { deadline in
            try await load(request, deadline: deadline)
        }
    }

    /// Each read has a distinct cache identity, which SwiftCross 1.5's pool
    /// includes in its matching key. A new facade session alone would reuse the
    /// old companion! No caller can lease this companion again. Cancellation
    /// ends its task; the pool retains it through completion and the quiet period
    /// before retiring it, preserving the separate curl close-order workaround.
    static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = URLCache(memoryCapacity: 0, diskCapacity: 0, diskPath: nil)
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return configuration
    }

    private static func load(
        _ request: URLRequest, deadline: TimeInterval
    ) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: makeConfiguration())
        let (events, continuation) = AsyncThrowingStream<(Data, URLResponse), any Error>.makeStream()
        let transfer = Task {
            defer { session.finishTasksAndInvalidate() }
            do {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < deadline else { throw URLError(.timedOut) }
                // Follow the proposed redirect as the ordinary user-info read does.
                // SwiftCross copies this call's isolated configuration to each hop.
                let (bytes, response) = try await session.bytes(for: request, delegate: RedirectDelegate())
                defer { bytes.task.cancel() }
                var body = Data()
                for try await byte in bytes {
                    try Task.checkCancellation()
                    body.append(byte)
                }
                continuation.yield((body, response))
                continuation.finish()
            } catch { continuation.finish(throwing: error) }
        }
        let timer = Task {
            guard deadline.isFinite else { return }
            try await wait(until: deadline)
            continuation.finish(throwing: URLError(.timedOut))
        }
        defer { transfer.cancel(); timer.cancel() }
        var iterator = events.makeAsyncIterator()
        guard let result = try await iterator.next() else { throw CancellationError() }
        return result
    }

    private final class RedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(request)
        }
    }

    private static func wait(until deadline: TimeInterval) async throws {
        // Recompute after scheduling/setup delays; those consume the same budget.
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        try await Task.sleep(nanoseconds: UInt64(min(remaining, 31_536_000) * 1_000_000_000))
    }
}
#endif
