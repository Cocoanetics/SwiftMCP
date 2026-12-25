//
//  NIOSSEConnection.swift
//  SwiftMCP
//
//  The ``SSEConnection`` implementations the NIO adapter binds engine streams
//  to; with `NIOHTTPServerAdapter.swift`, `NIOHTTPChannelHandler.swift` and
//  `NIOConnectionRegistry.swift` the only server-side code linking swift-nio.
//

#if Server
import Foundation
@preconcurrency import NIOCore
import NIOHTTPTypes

/// An ``SSEConnection`` backed by a live NIO `Channel`, for as long as the
/// channel carries the stream's response.
final class NIOSSEConnection: SSEConnection, PeerIdentified, @unchecked Sendable {
    private let channel: Channel
    private let connections: NIOConnectionRegistry
    /// Whether the response is complete; used on the channel's loop only.
    private let hasEnded: NIOLoopBoundBox<Bool>
    private let hookLock = NSLock()
    private var beforeScheduling: (@Sendable () -> Void)?

    /// Test seam: runs after `channel.isActive` and before the event-loop
    /// schedule, so a test can stop the adapter in that window.
    internal var beforeSchedulingOnEventLoop: (@Sendable () -> Void)? {
        get { hookLock.withLock { beforeScheduling } }
        set { hookLock.withLock { beforeScheduling = newValue } }
    }

    init(channel: Channel, connections: NIOConnectionRegistry) {
        self.channel = channel
        self.connections = connections
        hasEnded = .makeBoxSendingValue(false, eventLoop: channel.eventLoop)
    }

    var isConnected: Bool { channel.isActive }
    var peerDescription: String? { channel.remoteAddress?.ipAddress }

    /// Completes the response. The client may send its next request on the
    /// connection right away, so the stream has no say over it from here on.
    ///
    /// Goes through the registry so shutdown waits for this schedule, and a
    /// call that arrives after quiesce does nothing.
    func endResponse() {
        connections.withChannel(channel) { channel in
            guard channel.isActive else { return }
            beforeSchedulingOnEventLoop?()
            channel.eventLoop.execute {
                self.hasEnded.value = true
                self.channel.writeAndFlush(HTTPResponsePart.end(nil), promise: nil)
            }
        }
    }

    /// Cuts the response off by closing the connection. Dropping a stream both
    /// ends its response and terminates it, in no fixed order: once the response
    /// is complete, closing would hit whatever request the client sent next.
    ///
    /// This schedules onto the channel's loop, and the engine may terminate
    /// a stream's connection (expiry, a stale registration) while the adapter
    /// is shutting that loop down. The registry pins the loops until the
    /// schedule returns, and refuses the call once quiesce has begun.
    func terminate() {
        connections.withChannel(channel) { channel in
            guard channel.isActive else { return }
            beforeSchedulingOnEventLoop?()
            channel.eventLoop.execute {
                guard !self.hasEnded.value else { return }
                self.channel.close(promise: nil)
            }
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
