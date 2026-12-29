#if Server
import SwiftCross

/// Recovery is private to the internal, buffered OIDC GET. Never use this for
/// forwarded OAuth requests, token exchange, tools, webhooks or event streams.
internal enum UserInfoSafeRead {
    enum Failure: Error { case stalled }

    final class Progress: @unchecked Sendable {
        private let lock = NSLock()
        private var received = false
        private var abandoned = false

        @discardableResult
        func markResponse() -> Bool {
            lock.withLock {
                guard !abandoned else { return false }
                received = true
                return true
            }
        }

        /// The timer and header delivery compete under one lock. After the
        /// timer wins, a late response must not start delivering a partial body.
        func abandonIfWaiting() -> Bool {
            lock.withLock {
                guard !received else { return false }
                abandoned = true
                return true
            }
        }

        var hasResponse: Bool { lock.withLock { received } }
    }

    struct Window: Sendable {
        let stallDeadline: TimeInterval
        let deadline: TimeInterval
    }

    typealias Attempt = @Sendable (Window, Progress) async throws -> (Data, URLResponse)

    /// The injected clock/attempt keep deadline and retry decisions deterministic
    /// in tests. Production uses monotonic uptime, never the wall clock.
    static func run(
        timeLimit: TimeInterval,
        now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        attempt: Attempt
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        // Unlimited validation has no stall threshold and never recovers.
        if timeLimit == .infinity {
            let result = try await attempt(Window(stallDeadline: .infinity, deadline: .infinity), Progress())
            try Task.checkCancellation()
            return result
        }
        guard timeLimit.isFinite, timeLimit > 0 else { throw URLError(.timedOut) }
        let start = now()
        let deadline = start + timeLimit
        guard deadline.isFinite else { throw URLError(.timedOut) }
        for index in 0..<2 {
            try Task.checkCancellation()
            let remaining = deadline - now()
            guard remaining > 0 else { throw URLError(.timedOut) }
            let progress = Progress()
            do {
                let window = Window(stallDeadline: index == 0 ? start + timeLimit / 2 : deadline,
                                    deadline: deadline)
                let result = try await attempt(window, progress)
                try Task.checkCancellation()
                guard now() < deadline else { throw URLError(.timedOut) }
                return result
            } catch Failure.stalled {
                try Task.checkCancellation()
                guard index == 0, !progress.hasResponse, now() < deadline else {
                    throw URLError(.timedOut)
                }
            }
        }
        throw URLError(.timedOut)
    }

    static func data(for request: URLRequest, timeLimit: TimeInterval) async throws -> (Data, URLResponse) {
        // Defence in depth: only the request built by requestUserInfo is eligible.
        guard request.httpMethod == "GET", request.url?.lastPathComponent == "userinfo",
              request.httpBody == nil, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "Accept") == "application/json" else {
            throw URLError(.unsupportedURL)
        }
        return try await run(timeLimit: timeLimit) { window, progress in
            try await load(request, window: window, progress: progress)
        }
    }

    /// Each attempt has a distinct cache identity, which SwiftCross 1.5's pool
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
        _ request: URLRequest, window: Window, progress: Progress
    ) async throws -> (Data, URLResponse) {
        let session = URLSession(configuration: makeConfiguration())
        let (events, continuation) = AsyncThrowingStream<(Data, URLResponse), any Error>.makeStream()
        let transfer = Task {
            defer { session.finishTasksAndInvalidate() }
            do {
                try Task.checkCancellation()
                guard ProcessInfo.processInfo.systemUptime < window.deadline else { throw URLError(.timedOut) }
                // Refuse redirects: recovery must not replay a different endpoint.
                let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirectDelegate {
                    // SwiftCross buffers refused redirect bodies before bytes(for:)
                    // returns. Headers already forbid recovery at this point.
                    progress.markResponse()
                })
                defer { bytes.task.cancel() }
                guard progress.markResponse() else { throw CancellationError() }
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
            guard window.deadline.isFinite else { return }
            try await wait(until: window.stallDeadline)
            if !progress.abandonIfWaiting() { try await wait(until: window.deadline) }
            continuation.finish(throwing: Failure.stalled)
        }
        defer { transfer.cancel(); timer.cancel() }
        var iterator = events.makeAsyncIterator()
        guard let result = try await iterator.next() else { throw CancellationError() }
        return result
    }

    private static func wait(until deadline: TimeInterval) async throws {
        // Recompute after scheduling/setup delays; those consume the same budget.
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        try await Task.sleep(nanoseconds: UInt64(min(remaining, 31_536_000) * 1_000_000_000))
    }
}
#endif
