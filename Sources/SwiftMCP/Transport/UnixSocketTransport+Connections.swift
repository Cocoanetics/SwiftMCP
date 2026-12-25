//
//  UnixSocketTransport+Connections.swift
//  SwiftMCP
//
//  Accepted connections: their registry, the channel handler that frames lines,
//  the peer credentials read on accept, and per-connection teardown.
//

#if Server && !os(Windows)
import Foundation
import Logging
import NIOCore
import NIOPosix
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#elseif canImport(Android)
import Android
#endif

/// The open connections, by session ID. Lock-protected rather than an actor
/// because registration runs synchronously in the child-channel initializer, on
/// the event loop.
final class UnixSocketConnectionRegistry: @unchecked Sendable {
    struct Entry {
        let channel: Channel
        let tasks: ConnectionTaskTracker
        var credentials: PeerCredentials?
    }

    private let lock = NSLock()
    private var entries: [UUID: Entry] = [:]
    private var isClosed = false

    var count: Int {
        lock.withLock { entries.count }
    }

    /// Accepts connections again, for a transport that is (re)starting.
    func open() {
        lock.withLock { isClosed = false }
    }

    /// Tracks a new connection. `false` once the transport is shutting down: the
    /// caller closes the channel instead of serving it.
    func register(id: UUID, channel: Channel, tasks: ConnectionTaskTracker) -> Bool {
        lock.withLock {
            guard !isClosed else { return false }
            entries[id] = Entry(channel: channel, tasks: tasks, credentials: nil)
            return true
        }
    }

    /// Records the connection's credentials. `false` when it is already gone.
    func setCredentials(_ credentials: PeerCredentials, for id: UUID) -> Bool {
        lock.withLock {
            guard entries[id] != nil else { return false }
            entries[id]?.credentials = credentials
            return true
        }
    }

    func channel(for id: UUID) -> Channel? {
        lock.withLock { entries[id]?.channel }
    }

    func remove(id: UUID) -> Entry? {
        lock.withLock { entries.removeValue(forKey: id) }
    }

    /// Refuses new connections and hands back every open one, for shutdown.
    func closeAll() -> [UUID: Entry] {
        lock.withLock {
            isClosed = true
            let open = entries
            entries.removeAll()
            return open
        }
    }

    /// Each connection with its credentials, `nil` while still being opened.
    func snapshot() -> [(id: UUID, credentials: PeerCredentials?)] {
        lock.withLock { entries.map { ($0.key, $0.value.credentials) } }
    }
}

/// One accepted connection: its session once opened, and the line framer its
/// reads go through.
///
/// Reading is off until the session is open, but that does not hold everything
/// back: NIO on Linux still reads a socket whose peer has already half-closed, to
/// find the EOF. Lines and an EOF that arrive before the session are therefore
/// kept, and handled as soon as it is attached.
final class UnixSocketServerConnection: @unchecked Sendable {
    let id: UUID
    let channel: Channel
    let tasks: ConnectionTaskTracker
    private weak var transport: UnixSocketTransport?

    /// Touched only on the channel's event loop, where reads arrive in order.
    private let framer = LineFramer()

    private let lock = NSLock()
    private var session: Session?
    private var pendingLines: [String] = []
    private var pendingEOF = false

    init(id: UUID, channel: Channel, tasks: ConnectionTaskTracker, transport: UnixSocketTransport) {
        self.id = id
        self.channel = channel
        self.tasks = tasks
        self.transport = transport
    }

    /// The channel went active: read the peer's credentials, open the session, then read.
    func activate() {
        guard let transport else { return }
        Task { await transport.open(self) }
    }

    /// The session is open: handle what arrived before it, and everything after.
    /// On the event loop, serialized with ``received(_:)`` and ``inputClosed()``.
    func attach(_ session: Session) {
        let (lines, sawEOF): ([String], Bool) = lock.withLock {
            self.session = session
            defer { pendingLines = [] }
            return (pendingLines, pendingEOF)
        }
        dispatch(lines, session: session)
        if sawEOF {
            drainAndClose()
        }
    }

    /// Bytes from the client, on the event loop.
    func received(_ data: Data) {
        framer.append(data)
        let lines = framer.extractLines()
        guard !lines.isEmpty, let session = sessionOrPending(lines, eof: false) else { return }
        dispatch(lines, session: session)
    }

    /// The client closed its sending side, on the event loop.
    ///
    /// A clean EOF is a half-close, not an abort: the peer may keep reading
    /// replies still being computed. The final unterminated line dispatches like
    /// every other, the tracked handlers drain (bounded), and only then is the
    /// connection torn down.
    func inputClosed() {
        let lines = framer.remainder().map { [$0] } ?? []
        guard let session = sessionOrPending(lines, eof: true) else { return }
        dispatch(lines, session: session)
        drainAndClose()
    }

    /// The session, or `nil` after keeping `lines` (and the EOF) for ``attach(_:)``.
    private func sessionOrPending(_ lines: [String], eof: Bool) -> Session? {
        lock.withLock {
            if let session { return session }
            pendingLines += lines
            pendingEOF = pendingEOF || eof
            return nil
        }
    }

    private func drainAndClose() {
        guard let transport else { return }
        let (tasks, id, timeout) = (self.tasks, self.id, transport.eofDrainTimeout)
        Task {
            await tasks.drain(timeout: timeout)
            await transport.cleanupConnection(id: id)
        }
    }

    /// Dispatches lines on a task the connection tracks, so teardown can cancel
    /// whatever they started; cancellations first, as on TCP.
    private func dispatch(_ lines: [String], session: Session) {
        guard !lines.isEmpty, let transport else { return }
        let route = transport.lineRoute
        tasks.spawn {
            let (cancellations, rest) = LineDispatch.partitionCancellations(lines)
            for line in cancellations + rest {
                await LineDispatch.handle(line, session: session, route: route)
            }
        }
    }
}

/// Feeds a connection's bytes to its ``UnixSocketServerConnection``.
final class UnixSocketChannelHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let connection: UnixSocketServerConnection
    private let logger: Logger

    init(connection: UnixSocketServerConnection, logger: Logger) {
        self.connection = connection
        self.logger = logger
    }

    func channelActive(context: ChannelHandlerContext) {
        connection.activate()
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        connection.received(Data(buffer.readableBytesView))
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let event = event as? ChannelEvent, event == .inputClosed {
            connection.inputClosed()
            return
        }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        logger.error("Unix socket connection error (\(connection.id.abbreviated)): \(error)")
        context.close(promise: nil)
    }
}

extension UnixSocketTransport {
    /// How decoded lines reach the server and how replies come back.
    var lineRoute: LineDispatch.Route {
        LineDispatch.Route(
            dispatcher: dispatcher, server: server, logger: logger, label: "Unix socket",
            reply: { [weak self] replies in try await self?.send(replies) }
        )
    }

    /// Sets up an accepted channel, on its event loop. Reading stays off until
    /// ``open(_:)`` has the session ready.
    func initializeChannel(_ channel: Channel) -> EventLoopFuture<Void> {
        let id = UUID()
        let tasks = ConnectionTaskTracker()
        guard connections.register(id: id, channel: channel, tasks: tasks) else {
            return channel.close()
        }
        channel.closeFuture.whenComplete { [weak self] _ in
            guard let self else { return }
            Task { await self.cleanupConnection(id: id) }
        }
        let connection = UnixSocketServerConnection(id: id, channel: channel, tasks: tasks, transport: self)
        do {
            try channel.pipeline.syncOperations.addHandler(
                UnixSocketChannelHandler(connection: connection, logger: logger)
            )
        } catch {
            return channel.eventLoop.makeFailedFuture(error)
        }
        return channel.eventLoop.makeSucceededVoidFuture()
    }

    /// Reads the peer's credentials, opens its session, and starts reading.
    ///
    /// A connection whose credentials cannot be read is closed: a session of this
    /// transport always has them, so `nil` keeps meaning "another transport".
    func open(_ connection: UnixSocketServerConnection) async {
        let credentials: PeerCredentials
        do {
            credentials = try await Self.peerCredentials(of: connection.channel)
        } catch {
            // A client that is already gone, typically: a liveness probe that
            // connects and closes at once.
            logger.notice("Could not read the peer credentials of a Unix socket client; closing it: \(error)")
            connection.channel.close(promise: nil)
            return
        }

        let session = await sessionManager.session(id: connection.id)
        await session.setPeerCredentials(credentials)
        guard connections.setCredentials(credentials, for: connection.id) else {
            // Closed while the session was being created.
            await sessionManager.removeSession(id: connection.id)
            return
        }
        // On the event loop, so no read or EOF can slip in between publishing the
        // session and tracking the pending lines' dispatch: an EOF drain must see it.
        do {
            try await connection.channel.eventLoop.submit { connection.attach(session) }.get()
        } catch {
            await cleanupConnection(id: connection.id)
            return
        }
        logger.info("Unix socket client connected (\(connection.id.abbreviated), \(credentials))")
        do {
            try await connection.channel.setOption(ChannelOptions.autoRead, value: true).get()
        } catch {
            await cleanupConnection(id: connection.id)
        }
    }

    /// Tears one connection down: its in-flight handlers cancelled, its channel
    /// closed, its session removed. Reached from EOF, a channel error and
    /// ``disconnect(_:)``, so it is idempotent.
    func cleanupConnection(id: UUID) async {
        if let entry = connections.remove(id: id) {
            entry.tasks.cancelAll()
            entry.channel.close(promise: nil)
            logger.info("Unix socket client disconnected (\(id.abbreviated))")
        }
        await sessionManager.removeSession(id: id)
    }

    // MARK: - Peer credentials

    /// The kernel's account of who is at the other end of `channel`.
    ///
    /// Not public, not inlinable: NIO asks that `unsafeGetSocketOption` with a C
    /// struct be called only from such methods.
    static func peerCredentials(of channel: Channel) async throws -> PeerCredentials {
        guard let provider = channel as? SocketOptionProvider else {
            throw UnixSocketError.unsupportedPlatform
        }
        #if canImport(Darwin)
        let credentials: xucred = try await provider.unsafeGetSocketOption(
            level: SocketOptionLevel(SOL_LOCAL), name: SocketOptionName(LOCAL_PEERCRED)
        ).get()
        guard credentials.cr_version == UInt32(XUCRED_VERSION) else {
            throw UnixSocketError.unsupportedPlatform
        }
        let pid: pid_t? = try? await provider.unsafeGetSocketOption(
            level: SocketOptionLevel(SOL_LOCAL), name: SocketOptionName(LOCAL_PEERPID)
        ).get()
        // The first group is the effective one.
        return PeerCredentials(uid: credentials.cr_uid, gid: credentials.cr_groups.0, pid: pid)
        #elseif os(Linux) || os(Android)
        let credentials: LinuxPeerCredentials = try await provider.unsafeGetSocketOption(
            level: SocketOptionLevel(SOL_SOCKET), name: SocketOptionName(SO_PEERCRED)
        ).get()
        return PeerCredentials(uid: credentials.uid, gid: credentials.gid, pid: credentials.pid)
        #else
        throw UnixSocketError.unsupportedPlatform
        #endif
    }
}

#if os(Linux) || os(Android)
/// The layout of Linux's `struct ucred`, which Glibc only declares under
/// `_GNU_SOURCE` and Swift therefore does not see.
struct LinuxPeerCredentials: Sendable {
    var pid: Int32 = 0
    var uid: UInt32 = 0
    var gid: UInt32 = 0
}
#endif
#endif
