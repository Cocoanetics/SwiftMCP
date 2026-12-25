#if Server
import Foundation
import Logging
import ServiceLifecycle

#if !os(Windows)
import NIOCore
import NIOPosix

/// A transport that serves MCP on a Unix-domain socket: newline-delimited
/// JSON-RPC, one session per connection, as ``TCPBonjourTransport`` speaks over TCP.
///
/// Built on swift-nio, so one implementation serves macOS and Linux. It is meant
/// for a daemon and the command-line tool of the same user (or service group) on
/// one machine: nothing leaves the host, the socket file's mode decides who may
/// connect, and the kernel tells the server who did.
///
/// ### Who may connect
///
/// The socket file is created with mode `0600` unless you pass another `mode`, so
/// only the owning user can connect. For a service group, pass `0o660` and the
/// group's ID as `groupID`. The mode and group are set before the socket listens,
/// so there is no moment in which a wider mode applies.
///
/// ### Who did connect
///
/// Each accepted connection's peer credentials — user, group and, where the
/// platform reports it, process — are read from the kernel and stored on its
/// session. A tool reads them as `await Session.current?.peerCredentials`; see
/// ``PeerCredentials``. A connection whose credentials cannot be read is closed,
/// so every session of this transport has them.
///
/// ### The socket file
///
/// At start, a socket file left behind by a server that did not shut down
/// (nothing listens on it) is removed. If another server is listening on the path,
/// or something other than a socket is there, start fails with
/// ``UnixSocketError/addressInUse(path:)`` or ``UnixSocketError/notASocket(path:)``
/// and leaves it alone. A path longer than the platform's `sun_path` allows fails
/// with ``UnixSocketError/pathTooLong(path:length:limit:)``. Stopping the transport
/// removes the socket file — if it is still the one this transport created.
///
/// Like ``TCPBonjourTransport`` it works in two modes:
///
/// - **Server-coupled:** `init(server:path:mode:groupID:)`, run directly.
/// - **Decoupled:** `init(path:mode:groupID:)`, handed to
///   ``MCPServer/serve(over:gracefulShutdownSignals:logger:)``.
public final class UnixSocketTransport: Transport, MCPTransport, Service, @unchecked Sendable {
    /// The MCP server exposed in the server-coupled mode; `nil` in the decoupled mode.
    public let server: MCPServer?

    /// The dispatcher `serve(over:)` connects in the decoupled mode.
    internal var dispatcher: (any MCPDispatcher)?

    public let logger = Logger(label: "com.cocoanetics.SwiftMCP.UnixSocketTransport")

    /// The filesystem path of the socket.
    public let path: String

    /// The permission bits of the socket file. `0o600` by default.
    public let mode: UInt16

    /// The group the socket file is given, or `nil` to keep the process's group.
    public let groupID: UInt32?

    /// How long a clean EOF waits for in-flight request handlers to finish
    /// before the connection is torn down, as ``TCPBonjourTransport`` does.
    /// Internal so tests can shorten the wait.
    internal var eofDrainTimeout: TimeInterval = 30

    /// Test seam: awaited in ``cleanupConnection(id:)`` after the connection
    /// has been claimed as closing and before its channel is closed.
    internal var beforeClosingChannel: (@Sendable () async -> Void)?

    /// Test seam: awaited in ``open(_:)`` after credentials are recorded and
    /// before enabling `autoRead` on the channel.
    internal var beforeEnablingAutoRead: (@Sendable () async -> Void)?

    internal let connections = UnixSocketConnectionRegistry()
    internal let lifecycle = UnixSocketLifecycle()
    internal lazy var sessionManager = SessionManager(transport: self, sessionsAwaitFirstMessage: true)

    /// Creates a server-coupled transport.
    ///
    /// - Parameters:
    ///   - server: The MCP server to expose.
    ///   - path: Where the socket file is created.
    ///   - mode: The socket file's permission bits. Defaults to `0o600`, owner only.
    ///   - groupID: The group to give the socket file, e.g. with `mode: 0o660` for a
    ///     service group. `nil` keeps the process's group.
    public init(server: MCPServer, path: String, mode: UInt16 = 0o600, groupID: UInt32? = nil) {
        self.server = server
        self.path = path
        self.mode = mode
        self.groupID = groupID
        // Force the lazy manager on the constructing thread: `lazy` is not atomic,
        // and its first touch would otherwise race between connection tasks.
        _ = sessionManager
    }

    /// Creates a decoupled transport with no server, for
    /// ``MCPServer/serve(over:gracefulShutdownSignals:logger:)``.
    ///
    /// - Parameters:
    ///   - path: Where the socket file is created.
    ///   - mode: The socket file's permission bits. Defaults to `0o600`, owner only.
    ///   - groupID: The group to give the socket file. `nil` keeps the process's group.
    public init(path: String, mode: UInt16 = 0o600, groupID: UInt32? = nil) {
        self.server = nil
        self.path = path
        self.mode = mode
        self.groupID = groupID
        _ = sessionManager
    }

    deinit {
        // A transport released while listening must not leave its event loop
        // running or its socket file behind.
        lifecycle.abandon(path: path)
    }

    /// Connects the dispatcher `serve` routes inbound lines through.
    public func connect(to dispatcher: any MCPDispatcher) {
        self.dispatcher = dispatcher
    }

    /// The number of open client connections.
    public var connectionCount: Int {
        connections.count
    }
}

// MARK: - Broadcasting

extension UnixSocketTransport {
    /// Broadcasts a log message to connected sessions.
    /// - Parameters:
    ///   - message: The log message to broadcast.
    ///   - onlyToSessionsThatAsked: When `true`, only sessions whose client asked for
    ///     log messages via `logging/setLevel` (``Session/hasRequestedLogging``) receive
    ///     the broadcast. Defaults to `false`, sending to every session at or above its
    ///     ``Session/minimumLogLevel``.
    public func broadcastLog(_ message: LogMessage, onlyToSessionsThatAsked: Bool = false) async {
        await sessionManager.broadcastLog(message, onlyToSessionsThatAsked: onlyToSessionsThatAsked)
    }

    /// Broadcasts a tools list-changed notification to all connected sessions.
    public func broadcastToolsListChanged() async {
        await sessionManager.broadcastToolsListChanged()
    }

    /// Broadcasts a resources list-changed notification to all connected sessions.
    public func broadcastResourcesListChanged() async {
        await sessionManager.broadcastResourcesListChanged()
    }

    /// Broadcasts a prompts list-changed notification to all connected sessions.
    public func broadcastPromptsListChanged() async {
        await sessionManager.broadcastPromptsListChanged()
    }

    /// Broadcasts a resource-updated notification to all connected sessions.
    /// - Parameter uri: The URI of the resource that was updated.
    public func broadcastResourceUpdated(uri: URL) async {
        await sessionManager.broadcastResourceUpdated(uri: uri)
    }

    /// Connections and resource subscriptions right now. Each session's `peer` is
    /// its peer credentials, e.g. `uid=501 gid=20 pid=4242`.
    public func diagnostics() async -> TransportDiagnostics {
        let entries = connections.snapshot()
        let sessionIDs = Set(await sessionManager.sessionIDs)
        var sessionPeers: [UUID: String] = [:]
        var sessionless = 0
        for (id, credentials) in entries {
            if sessionIDs.contains(id), let credentials {
                sessionPeers[id] = credentials.description
            } else {
                sessionless += 1
            }
        }
        let extras = sessionless > 0
            ? [SessionlessConnectionDiagnostics(peer: nil, transport: "unix", connections: sessionless)]
            : []
        return await sessionManager.diagnostics(
            connections: entries.count, streams: 0, transport: "unix",
            sessionPeers: sessionPeers, sessionless: extras)
    }
}
#else

/// Unix-domain sockets are not supported on Windows; this stub keeps code that
/// names the transport building there, and fails to start.
public final class UnixSocketTransport: Transport, MCPTransport, Service, @unchecked Sendable {
    public let server: MCPServer?
    public let logger = Logger(label: "com.cocoanetics.SwiftMCP.UnixSocketTransport")
    public let path: String
    public let mode: UInt16
    public let groupID: UInt32?
    public var connectionCount: Int { 0 }

    public init(server: MCPServer, path: String, mode: UInt16 = 0o600, groupID: UInt32? = nil) {
        self.server = server
        self.path = path
        self.mode = mode
        self.groupID = groupID
    }

    public init(path: String, mode: UInt16 = 0o600, groupID: UInt32? = nil) {
        self.server = nil
        self.path = path
        self.mode = mode
        self.groupID = groupID
    }

    public func connect(to dispatcher: any MCPDispatcher) {}

    public func start() async throws {
        throw UnixSocketError.unsupportedPlatform
    }

    public func run() async throws {
        try await start()
    }

    public func stop() async throws {}

    public func send(_ data: Data) async throws {
        throw UnixSocketError.unsupportedPlatform
    }
}
#endif
#endif
