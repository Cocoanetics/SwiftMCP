//
//  NIOSSEConnection.swift
//  SwiftMCP
//
//  The ``SSEConnection`` implementations the NIO adapter binds engine streams
//  to; with `NIOHTTPServerAdapter.swift`, `NIOHTTPChannelHandler.swift` and
//  `NIOConnectionRegistry.swift` the only server-side code linking swift-nio.
//

#if Server
@preconcurrency import NIOCore
import NIOHTTPTypes

/// An ``SSEConnection`` backed by a live NIO `Channel`, for as long as the
/// channel carries the stream's response.
final class NIOSSEConnection: SSEConnection, PeerIdentified {
    private let channel: Channel
    /// Whether the response is complete; used on the channel's loop only.
    private let hasEnded: NIOLoopBoundBox<Bool>

    init(channel: Channel) {
        self.channel = channel
        hasEnded = .makeBoxSendingValue(false, eventLoop: channel.eventLoop)
    }

    var isConnected: Bool { channel.isActive }
    var peerDescription: String? { channel.remoteAddress?.ipAddress }

    /// Completes the response. The client may send its next request on the
    /// connection right away, so the stream has no say over it from here on.
    func endResponse() {
        guard channel.isActive else { return }
        channel.eventLoop.execute {
            self.hasEnded.value = true
            self.channel.writeAndFlush(HTTPResponsePart.end(nil), promise: nil)
        }
    }

    /// Cuts the response off by closing the connection. Dropping a stream both
    /// ends its response and terminates it, in no fixed order: once the response
    /// is complete, closing would hit whatever request the client sent next.
    ///
    /// This schedules onto the channel's loop, and the engine may terminate
    /// a stream's connection (expiry, a stale registration) after the adapter
    /// has shut that loop down. The adapter closes every channel before its
    /// loops, and a closed channel never turns active again, so an inactive
    /// one needs — and gets — no close.
    func terminate() {
        guard channel.isActive else { return }
        channel.eventLoop.execute {
            guard !self.hasEnded.value else { return }
            self.channel.close(promise: nil)
        }
    }
}

/// A never-connected ``SSEConnection``, used to reconcile SSE streams whose
/// response was discarded before any connection could bind.
final class DeadSSEConnection: SSEConnection {
    init() {}
    var isConnected: Bool { false }
    func terminate() {}
}
#endif
