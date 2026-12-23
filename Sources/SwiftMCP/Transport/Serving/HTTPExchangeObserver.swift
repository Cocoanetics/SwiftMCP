//
//  HTTPExchangeObserver.swift
//  SwiftMCP
//
//  An opt-in look at the HTTP exchanges a transport serves, for a server that
//  logs requests and replies while someone investigates a client.
//

#if Server
import Foundation
import HTTPTypes

/// Receives the HTTP exchanges an ``HTTPSSETransport`` serves.
///
/// Set ``HTTPSSETransport/exchangeObserver`` to install one. It is asked about
/// every request, so it can be switched on and off while the server runs.
public protocol HTTPExchangeObserver: Sendable {
    /// How many bytes of the request and of the response body to keep for this
    /// request: `0` observes it without bodies, `nil` does not observe it.
    func bodyCaptureLimit(for head: HTTPRequest) -> Int?

    /// Called once per observed request, when its response ends. A streamed
    /// response ends with its stream, so a held-open one is reported on close.
    func exchangeEnded(_ exchange: HTTPExchange)
}

/// One HTTP request and the response the transport gave it.
///
/// Headers and bodies are as they were on the wire, credentials included:
/// redact them before writing them anywhere. Requests an adapter turns down
/// itself, such as a body over the size limit, are not reported.
public struct HTTPExchange: Sendable {
    /// How the response ended.
    public enum Outcome: String, Sendable {
        /// The whole response was handed to the client's connection.
        case completed
        /// The client went away, or its stream was closed, before the end.
        case interrupted
    }

    /// Part of a body: the first bytes, up to the capture limit, and how many
    /// passed in total. Of a request body only the bytes the route read count.
    public struct Body: Sendable {
        public internal(set) var prefix = Data()
        public internal(set) var byteCount = 0

        /// Whether `prefix` leaves out part of the body.
        public var isTruncated: Bool { prefix.count < byteCount }

        mutating func append(_ data: Data, limit: Int) {
            byteCount += data.count
            let room = limit - prefix.count
            if room > 0 { prefix.append(data.prefix(room)) }
        }
    }

    public let request: HTTPRequest
    public internal(set) var requestBody = Body()
    public let status: HTTPResponse.Status
    public let responseHeaderFields: HTTPFields
    public internal(set) var responseBody = Body()
    /// Whether the response was a stream rather than one buffered body.
    public let isStreamed: Bool
    /// Seconds from the request reaching the transport to the end of its response.
    public let duration: TimeInterval
    public let outcome: Outcome
}

/// Collects one exchange while its bodies pass through, and reports it once.
final class HTTPExchangeRecorder: @unchecked Sendable {
    private struct Response {
        let status: HTTPResponse.Status
        let headerFields: HTTPFields
        let isStreamed: Bool
    }

    private let observer: any HTTPExchangeObserver
    private let request: HTTPRequest
    private let limit: Int
    private let start = ProcessInfo.processInfo.systemUptime
    private let lock = NSLock()
    private var requestBody = HTTPExchange.Body()
    private var responseBody = HTTPExchange.Body()
    private var response: Response?
    private var ended = false

    init?(observer: (any HTTPExchangeObserver)?, request: HTTPRequest) {
        guard let observer, let limit = observer.bodyCaptureLimit(for: request) else { return nil }
        self.observer = observer
        self.request = request
        self.limit = max(0, limit)
    }

    /// Response bytes passed on so far.
    var responseByteCount: Int { lock.withLock { responseBody.byteCount } }

    /// `body`, recording the chunks its reader takes.
    func recordingRequest(_ body: AsyncStream<Data>) -> AsyncStream<Data> {
        let reader = StreamReader(body)
        return AsyncStream { [self] in
            guard let chunk = await reader.next() else { return nil }
            lock.withLock { requestBody.append(chunk, limit: limit) }
            return chunk
        }
    }

    /// `response`, reported when its body ends.
    func recordingResponse(_ response: EngineResponse) -> EngineResponse {
        var recorded = response
        switch response.body {
        case .buffered(let data):
            lock.withLock {
                self.response = Response(
                    status: response.status, headerFields: response.headerFields, isStreamed: false)
                if let data { responseBody.append(data, limit: limit) }
            }
            end(.completed)

        case .sse(let stream, let registration):
            lock.withLock {
                self.response = Response(
                    status: response.status, headerFields: response.headerFields, isStreamed: true)
            }
            // Pulls from `stream` in the adapter's own task, so the adapter being
            // cancelled or dropping the stream still reaches `stream` itself. The
            // guard reports a stream that is dropped before its end.
            let reader = StreamReader(stream)
            let dropped = DropGuard { [self] in end(.interrupted) }
            recorded.body = .sse(stream: AsyncStream { [self] in
                guard let chunk = await withExtendedLifetime(dropped, { reader }).next() else {
                    end(Task.isCancelled ? .interrupted : .completed)
                    return nil
                }
                lock.withLock { responseBody.append(chunk, limit: limit) }
                return chunk
            }, registration: registration)
        }
        return recorded
    }

    private func end(_ outcome: HTTPExchange.Outcome) {
        let exchange: HTTPExchange? = lock.withLock {
            guard !ended, let response else { return nil }
            ended = true
            return HTTPExchange(
                request: request, requestBody: requestBody, status: response.status,
                responseHeaderFields: response.headerFields, responseBody: responseBody,
                isStreamed: response.isStreamed,
                duration: ProcessInfo.processInfo.systemUptime - start, outcome: outcome)
        }
        if let exchange { observer.exchangeEnded(exchange) }
    }
}

/// Runs its action when the stream closure that holds it goes away.
private final class DropGuard: Sendable {
    private let action: @Sendable () -> Void

    init(_ action: @escaping @Sendable () -> Void) { self.action = action }

    deinit { action() }
}

/// An `AsyncStream` iterator a `@Sendable` closure can hold. The stream has one
/// consumer, which asks for one element at a time.
private final class StreamReader: @unchecked Sendable {
    private var iterator: AsyncStream<Data>.Iterator

    init(_ stream: AsyncStream<Data>) { iterator = stream.makeAsyncIterator() }

    func next() async -> Data? { await iterator.next() }
}
#endif
