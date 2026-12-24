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
    func data(for request: URLRequest, timeLimit: TimeInterval) async throws -> (Data, URLResponse) {
        let (outcome, continuation) = AsyncThrowingStream<(Data, URLResponse), any Error>.makeStream()
        let transfer = Task {
            do {
                continuation.yield(try await data(for: request))
            } catch {
                continuation.finish(throwing: error)
            }
        }
        let timer = Task {
            try await Task.sleep(nanoseconds: UInt64(timeLimit * 1_000_000_000))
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
