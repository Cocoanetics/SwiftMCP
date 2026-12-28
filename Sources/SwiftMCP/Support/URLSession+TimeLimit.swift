//
//  URLSession+TimeLimit.swift
//  SwiftMCP
//
//  A request that is over after a fixed time, whatever the server does.
//

#if Server
import SwiftCross

extension URLSession {
    /// Loads `request`, throwing `URLError.timedOut` if the whole response is not there
    /// within `timeLimit` seconds: because the host does not answer the connection
    /// attempt, the server stays silent, or its body only trickles in.
    ///
    /// The timeouts of `URLSession` itself do not limit that. `timeoutInterval` starts
    /// over with each byte that arrives, and `timeoutIntervalForResource` has no effect
    /// in FoundationNetworking.
    ///
    /// The time limit cancels the transfer but does not wait for it to end, as a task
    /// group would: on Linux that can take several seconds more while a host name is
    /// being resolved or a connection attempted.
    ///
    /// - Parameters:
    ///   - request: The request to send
    ///   - timeLimit: The limit in seconds, `.infinity` for none
    ///   - invalidate: Whether this is the session's only request. The session is then
    ///     invalidated as soon as the transfer has ended, which can be after this returns.
    func data(
        for request: URLRequest, timeLimit: TimeInterval, thenInvalidate invalidate: Bool = false
    ) async throws -> (Data, URLResponse) {
        let (outcome, continuation) = AsyncThrowingStream<(Data, URLResponse), any Error>.makeStream()
        let transfer = Task {
            // Not up to the caller: after a cancellation it can get here before the transfer has
            // begun, and beginning one in an invalidated session aborts the process.
            defer { if invalidate { finishTasksAndInvalidate() } }
            do {
                #if os(Windows) && compiler(<6.5)
                continuation.yield(try await swiftMCPData(for: request))
                #else
                continuation.yield(try await data(for: request))
                #endif
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            // Neither negative nor more than a year, because the conversion traps if it overflows.
            try await Task.sleep(nanoseconds: UInt64(max(0, min(timeLimit, 31_536_000)) * 1_000_000_000))
            continuation.finish(throwing: URLError(.timedOut, userInfo: [
                NSLocalizedDescriptionKey: "No complete response within \(timeLimit) seconds"
            ]))
        }
        defer {
            transfer.cancel()
            timer.cancel()
        }

        var results = outcome.makeAsyncIterator()
        guard let result = try await results.next() else {
            // The stream ends without a result when the calling task is cancelled.
            throw CancellationError()
        }
        return result
    }
}
#endif
