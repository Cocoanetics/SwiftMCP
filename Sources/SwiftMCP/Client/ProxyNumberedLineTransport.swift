#if Client
import Foundation

/// Wraps the proxy's line transport so it can send requests it numbers itself
/// next to the ``JSONRPCPeer``'s own.
///
/// The peer allocates integer ids and keeps them to itself, but an
/// `events/stream` request must know its id: the server echoes it as the
/// subscription id of every stream notification, and cancelling it needs it for
/// `notifications/cancelled`. The proxy therefore gives those requests string
/// ids, which the peer never allocates, writes them straight to the wire, and
/// this wrapper hands their responses to `onResponse` instead of the peer.
///
/// The inbound stream is pull-based, so a response is handed over only after
/// the peer has delivered every notification that preceded it.
final class ProxyNumberedLineTransport: JSONRPCMessageTransport, @unchecked Sendable {
    private let base: any JSONRPCMessageTransport
    private let onResponse: @Sendable (JSONRPCMessage) async -> Void
    private let onEnd: @Sendable (Error) async -> Void
    private let lock = NSLock()
    private var endError: Error?

    /// - Parameters:
    ///   - onResponse: Receives each response or error response with a string id.
    ///   - onEnd: Called once when the inbound stream ends or fails.
    init(
        wrapping base: any JSONRPCMessageTransport,
        onResponse: @escaping @Sendable (JSONRPCMessage) async -> Void,
        onEnd: @escaping @Sendable (Error) async -> Void
    ) {
        self.base = base
        self.onResponse = onResponse
        self.onEnd = onEnd
    }

    /// Wraps `base` for `proxy`: responses resolve its ``MCPServerProxy/responses``
    /// and the end of the stream fails whatever is still waiting there.
    convenience init(wrapping base: any JSONRPCMessageTransport, for proxy: MCPServerProxy) {
        self.init(
            wrapping: base,
            onResponse: { [weak proxy] message in
                await proxy?.resolveProxyNumberedResponse(message)
            },
            onEnd: { [weak proxy] error in
                await proxy?.failPendingResponseTasks(with: error)
            }
        )
    }

    /// Why the inbound stream ended, once it has. It is set before `onEnd`
    /// runs, so a request registered after `onEnd` failed the pending ones
    /// sees it, even while ``send(_:)`` still succeeds because the peer has not
    /// closed the base transport yet.
    var inboundEndError: Error? {
        lock.withLock { endError }
    }

    func send(_ message: JSONRPCMessage) throws {
        try base.send(message)
    }

    func close() {
        base.close()
    }

    func makeInboundStream() -> AsyncThrowingStream<JSONRPCMessage, Error> {
        let inbound = InboundIterator(base.makeInboundStream().makeAsyncIterator())
        let onResponse = self.onResponse
        let end: @Sendable (Error) async -> Void = { [self] error in
            lock.withLock {
                if endError == nil {
                    endError = error
                }
            }
            await onEnd(error)
        }
        return AsyncThrowingStream {
            do {
                while let message = try await inbound.next() {
                    guard Self.isProxyNumberedResponse(message) else {
                        return message
                    }
                    await onResponse(message)
                }
                await end(JSONRPCPeerError.closed)
                return nil
            } catch {
                await end(error)
                throw error
            }
        }
    }

    private static func isProxyNumberedResponse(_ message: JSONRPCMessage) -> Bool {
        switch message {
        case .response, .errorResponse:
            if case .string = message.id {
                return true
            }
            return false
        case .request, .notification:
            return false
        }
    }
}

/// The wrapped inbound iterator; only the single reader (the peer's read loop)
/// ever advances it.
private final class InboundIterator: @unchecked Sendable {
    private var iterator: AsyncThrowingStream<JSONRPCMessage, Error>.Iterator

    init(_ iterator: AsyncThrowingStream<JSONRPCMessage, Error>.Iterator) {
        self.iterator = iterator
    }

    func next() async throws -> JSONRPCMessage? {
        try await iterator.next()
    }
}
#endif
