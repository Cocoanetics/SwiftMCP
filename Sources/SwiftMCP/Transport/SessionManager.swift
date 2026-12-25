#if Server
import Foundation
import Logging

actor SessionManager {
    /// The per-stream MCP metadata the generic ``SSEStreamHub`` does not track:
    /// which session a stream belongs to, and its MCP kind (general vs request).
    struct StreamMeta {
        let sessionID: UUID
        let kind: SSEStreamKind
        /// When the stream last started waiting for a live connection to bind —
        /// stamped at open and refreshed on resume. The hub only starts its
        /// retention clock on disconnect/finish, so a stream whose connection
        /// never binds has no expiry at all; `cleanupExpiredState` reclaims it
        /// once this is a full retention interval in the past.
        let attachGraceStart: Date

        init(sessionID: UUID, kind: SSEStreamKind, attachGraceStart: Date = Date()) {
            self.sessionID = sessionID
            self.kind = kind
            self.attachGraceStart = attachGraceStart
        }
    }

    enum StreamResumeError: Error {
        case malformedEventID
        case unknownStream
        case sessionMismatch
        case resumePointUnavailable
        /// The session is no longer the one kept under its id: its client disconnected.
        case sessionGone
    }

    internal let logger = Logger(label: "com.cocoanetics.SwiftMCP.SessionManager")

    // Sweep state is set before any suspension, preventing overlapping scans.
    internal var expirySweepInProgress = false
    internal var nextExpirySweepAt = Date.distantPast
    internal var expirySweepCount = 0
    internal var attachmentSnapshotCount = 0
    internal var expirySweepWaiters: [CheckedContinuation<Void, Never>] = []

    internal var sessions: [UUID: Session] = [:]
    internal weak var transport: (any Transport)?
    internal let retentionInterval: TimeInterval
    /// Idle-session lifetime; defaults to stream retention for existing callers.
    internal let sessionRetentionInterval: TimeInterval
    /// Whether a client has its session as soon as it connects, before its first message.
    internal let sessionsAwaitFirstMessage: Bool

    /// Sessions whose most recent resource-updated broadcast could not be
    /// routed, so the outage is logged once instead of once per broadcast.
    internal var sessionsWithUndeliverableBroadcast: Set<UUID> = []

    /// Total resource-updated notifications dropped because a subscribed
    /// session had no routable general stream. Diagnostic counter.
    internal var undeliverableBroadcastCount = 0

    /// The transport-agnostic SSE registry — replay buffer, resume-after-disconnect,
    /// and retention — shared with LSP/ACP via JSONFoundation. It is *synchronous*
    /// and lives inside this actor, so a compound operation that reads
    /// ``SSEStreamHub/info(streamID:)`` and then mutates never interleaves with
    /// another. SessionManager layers MCP policy (sessions, stream kinds, the
    /// primary general stream) on top via ``streamMeta``.
    internal let hub: SSEStreamHub
    internal var streamMeta: [UUID: StreamMeta] = [:]
    internal var sessionStreams: [UUID: Set<UUID>] = [:]
    /// Remote host recorded when a stream's connection was attached, so a later
    /// socket snapshot can tell which connections already belong to a session.
    internal var streamPeers: [UUID: String] = [:]
    internal var primaryGeneralStreamIDs: [UUID: UUID] = [:]
    /// Modern `subscriptions/listen` streams, by stream id.
    internal var listenSubscriptions: [UUID: ListenSubscription] = [:]
    /// Request streams that carry an `events/stream` push subscription. The
    /// client holds each one open until the subscription ends, so they count as
    /// connections. Noted before the SSE response is returned: the adapter binds
    /// the connection, and chooses the log level, only after the route returns.
    internal var eventPushStreamIDs: Set<UUID> = []

    /// Bound streams whose registration was logged as a connection. Cleared when the
    /// matching removal is logged, which may be while the TCP connection stays
    /// up (`Connection: keep-alive`).
    internal var announcedConnectionIDs: Set<UUID> = []
    private var announcedSessionIDs: [UUID: UUID] = [:]
    /// Removals already logged, whose socket has not closed yet. The later
    /// close must not log them again as request streams. Capped: one keep-alive
    /// socket can outlive many ended streams.
    internal var retiredConnectionIDs: Set<UUID> = []
    private let retiredConnectionLimit = 1024

    /// Debug log for a connection bind. Runs synchronously inside the actor, so
    /// it cannot land after the matching removal.
    private let onConnectionRegistered: (@Sendable (Int) -> Void)?
    /// Debug log for a connection ending. Same ordering constraint as the bind.
    private let onConnectionRemoved: (@Sendable (Int) -> Void)?

    init(
        transport: (any Transport)? = nil,
        retentionInterval: TimeInterval = 5 * 60,
        sessionRetentionInterval: TimeInterval? = nil,
        sessionsAwaitFirstMessage: Bool = false,
        onConnectionRegistered: (@Sendable (Int) -> Void)? = nil,
        onConnectionRemoved: (@Sendable (Int) -> Void)? = nil
    ) {
        self.transport = transport
        self.retentionInterval = retentionInterval
        self.sessionRetentionInterval = sessionRetentionInterval ?? retentionInterval
        self.sessionsAwaitFirstMessage = sessionsAwaitFirstMessage
        self.onConnectionRegistered = onConnectionRegistered
        self.onConnectionRemoved = onConnectionRemoved
        self.hub = SSEStreamHub(bufferCapacity: 256, retentionInterval: retentionInterval)
    }

    /// Centralize attachment enumeration so regression tests count every call,
    /// including calls made outside the expiry sweep.
    internal func attachedStreamIDs() -> [UUID] {
        attachmentSnapshotCount += 1
        return hub.attachedStreamIDs()
    }

    /// Bound connections a client holds open. Does not sweep expiry: callers are
    /// already inside a mutation, and a sweep would re-enter stream removal.
    func openConnectionCount() -> Int {
        attachedStreamIDs().filter { isConnectionStream($0) }.count
    }

    /// The bind succeeded for a stream `isConnectionStream` already classifies
    /// as a connection. Logs the registration before this returns.
    /// - Returns: Whether `streamID` is an announced connection after the call.
    @discardableResult
    func announceConnection(_ streamID: UUID) -> Bool {
        guard isConnectionStream(streamID), let sessionID = streamMeta[streamID]?.sessionID else { return false }
        guard announcedConnectionIDs.insert(streamID).inserted else { return true }
        announcedSessionIDs[streamID] = sessionID
        onConnectionRegistered?(openConnectionCount())
        logger.info(
            "connect session=\(sessionID.abbreviated) stream=\(streamID) connections=\(openConnectionCount())")
        return true
    }

    /// The announced connection is no longer attached. Logs the removal once.
    /// `remember` keeps the id so a later socket close does not log a request
    /// removal; the socket-close path itself passes `false`.
    func retireAnnouncedConnection(_ streamID: UUID, remember: Bool) {
        guard announcedConnectionIDs.remove(streamID) != nil else { return }
        let sessionID = announcedSessionIDs.removeValue(forKey: streamID)
        if remember {
            retiredConnectionIDs.insert(streamID)
            if retiredConnectionIDs.count > retiredConnectionLimit, let extra = retiredConnectionIDs.first {
                retiredConnectionIDs.remove(extra)
            }
        }
        onConnectionRemoved?(openConnectionCount())
        logger.info("disconnect stream=\(streamID)", metadata: [
            "session": "\(sessionID?.abbreviated ?? "unknown")", "connections": "\(openConnectionCount())"
        ])
    }

    /// Whether `connectionDisconnected` should skip the request-stream debug
    /// line: this stream is a connection, or its info removal was already logged.
    func suppressesRequestRemovalLog(_ streamID: UUID) -> Bool {
        if retiredConnectionIDs.remove(streamID) != nil {
            return true
        }
        return announcedConnectionIDs.contains(streamID) || isConnectionStream(streamID)
    }

    /// Drops a removal recorded for `streamID`. The socket-close path calls this
    /// after it has handled the close, so a keep-alive that ends many streams
    /// does not retain their ids past the close that belongs to them.
    func forgetRetiredConnection(_ streamID: UUID) {
        retiredConnectionIDs.remove(streamID)
    }

    /// Get all session IDs.
    var sessionIDs: [UUID] {
        Array(sessions.keys)
    }
}

/// Bridges the SwiftMCP ``SSEConnection`` seam (a transport adapter's live
/// connection) to JSONFoundation's ``SSEStreamSink`` (what the hub uses to test
/// liveness and force a connection closed).
struct SSEConnectionSink: SSEStreamSink {
    let connection: any SSEConnection
    var isLive: Bool { connection.isConnected }
    func close() { connection.terminate() }
}
#endif
