#if Server
import Foundation
import HTTPTypes
import Logging
import ServiceLifecycle

/**
 A transport that exposes an HTTP server with Server-Sent Events (SSE) and JSON-RPC endpoints.

 It provides:

 - Server-Sent Events (SSE) for real-time updates
 - JSON-RPC over HTTP for command processing
 - Optional OpenAPI endpoints for API documentation
 - Configurable authorization
 - Keep-alive mechanisms

 The transport is the NIO-free *engine*: it owns routing, sessions, and SSE, and
 conforms to ``MCPHTTPEngine``. The socket, HTTP framing, and read/write loops live
 in a pluggable adapter behind that seam (``NIOHTTPServerAdapter`` for 1.x); the
 engine links no swift-nio. See ``MCPHTTPEngine`` and `Transport/Adapters/`.
 */
public final class HTTPSSETransport: Transport, MCPTransport, Service, MCPHTTPEngine, @unchecked Sendable {
    /// The MCP server instance that this transport exposes in the server-coupled
    /// mode. `nil` in the decoupled mode, where the ``MCPDispatcher`` connected by
    /// ``MCPServer/serve(over:gracefulShutdownSignals:logger:)`` owns dispatch.
    public let server: MCPServer?

    /// The dispatcher `serve` connects in the decoupled mode. `nil` until
    /// ``connect(to:)`` is called (and in the server-coupled mode). Read by the
    /// route handlers in `MCPRoutes.swift` / `LegacySSERoutes.swift`.
    internal var dispatcher: (any MCPDispatcher)?

    /// The server in the server-coupled mode. Routes that introspect the server
    /// (OpenAPI) are only registered when `server != nil`, so this is only reached
    /// in that mode.
    internal var coupledServer: MCPServer {
        guard let server else {
            preconditionFailure("server-coupled route reached without a server")
        }
        return server
    }

    /// The hostname or IP address on which the HTTP server listens.
    public let host: String

    /// The port number on which the HTTP server listens.
    /// If initialized with `0`, the system will select an available port
    /// when the server starts. The actual bound port is then available
    /// via this property after ``start()`` completes.
    public internal(set) var port: Int

    /// Further addresses served on ``port`` beside ``host``; set before
    /// ``start()``. See ``MCPHTTPEngine/additionalHosts``.
    public var additionalHosts: [String] = []

    /// Logger for logging transport events and errors.
    public let logger = Logger(label: "com.cocoanetics.SwiftMCP.HTTPSSETransport")

    /// The socket adapter created in ``start()``. NIO (or any future framework)
    /// lives entirely behind this; the engine never touches it directly.
    /// Guarded by `adapterLock`: ``diagnostics()`` reads it from any task while
    /// ``start()``/``stop()`` assign it.
    private var adapter: NIOHTTPServerAdapter? { adapterLock.withLock { _adapter } }
    private var _adapter: NIOHTTPServerAdapter?
    private let adapterLock = NSLock()
    internal var adapterConnectionCount: Int { adapter?.connectionCount ?? 0 }
    internal var adapterConnectionPeers: (named: [String: Int], unnamed: Int) {
        adapter?.connectionPeers() ?? (named: [:], unnamed: 0)
    }

    public var streamRetentionInterval: TimeInterval = 5 * 60
    /// Optional idle-session lifetime override, configured before `start()`.
    /// `nil` preserves the stream-retention lifetime used by default.
    internal var sessionRetentionInterval: TimeInterval?
    /// Made on first use, which can be several requests at once: a transport also answers
    /// them without ``start()``, through ``InMemoryHTTPServerAdapter``. The same goes for ``router``.
    internal var sessionManager: SessionManager { madeSessionManager.value(orMake: makeSessionManager) }
    private let madeSessionManager = MadeOnce<SessionManager>()
    internal var keepAliveTimer: DispatchSourceTimer?

    /// The HTTP router that dispatches incoming requests to route handlers.
    internal var router: Router { madeRouter.value(orMake: buildRouter) }
    private let madeRouter = MadeOnce<Router>()

    /// Custom routes registered by the user via `addRoute`.
    internal var customRoutes: [HTTPRoute] = []

    /// Whether this server also serves the legacy (session-based) era. A
    /// modern-only server answers `GET`/`DELETE /mcp` with `405` regardless of
    /// the request's declared version; a dual-era server keeps them for legacy
    /// clients. Defaults to whether any negotiable revision is a legacy one.
    public var servesLegacyEra: Bool = !MCPProtocolVersion.legacySupported.isEmpty

    /// Flag to determine whether to serve OpenAPI endpoints.
    public var serveOpenAPI: Bool = false

    /// Maximum allowed HTTP message size in bytes (defaults to 4 MB).
    public var maxMessageSize: Int = 4 * 1024 * 1024

    /// Authorization handler for bearer tokens.
    public var authorizationHandler: AuthorizationHandler = { _ in return .authorized }

    /// Asynchronous authorization handler for bearer tokens. When set it replaces ``authorizationHandler``,
    /// so a server can await its checks, e.g. ``JWTTokenValidator``, without ``oauthConfiguration``.
    public var asyncAuthorizationHandler: AsyncAuthorizationHandler?

    /// Optional OAuth configuration. When set, incoming bearer tokens are
    /// validated using the provided settings and `.well-known` endpoints are
    /// served with the corresponding metadata.
    public var oauthConfiguration: OAuthConfiguration?

    /// Chooses the `WWW-Authenticate` challenge of each `401` for want of a valid token,
    /// given the request and whether it presented a token; `nil` sends none. When set it
    /// replaces the challenge ``oauthConfiguration`` derives and works without it, so a
    /// server can, for example, challenge only requests that reached its public host.
    public var bearerChallengeProvider: (@Sendable (HTTPRouteRequest<Data?>, Bool) -> String?)?

    /// Opt-in `Origin` allowlist (DNS-rebinding protection, per the MCP
    /// streamable-HTTP spec). `nil` (the default) disables validation. When set,
    /// any request on any route — including CORS preflights — whose `Origin`
    /// header is not in the set is rejected with `403`; requests *without* an
    /// `Origin` header (curl, native clients) always pass.
    public var allowedOrigins: Set<String>?

    /// Watches the HTTP exchanges this transport serves, e.g. to log them while
    /// investigating a client. Set it before `start()`; the observer itself
    /// decides per request whether it wants it. `nil` (the default) costs nothing.
    public var exchangeObserver: (any HTTPExchangeObserver)?

    /// The request header fields that server code can read as
    /// ``RequestContext/httpHeaders`` while it handles a message.
    ///
    /// Every other field is withheld, because any custom header can carry a credential.
    /// Before adding one to the ``defaultExposedRequestHeaders``, make sure that its
    /// values may appear in logs. `Authorization`, `Proxy-Authorization`, `Cookie` and
    /// `Mcp-Session-Id` are withheld even when listed here. Set it before `start()`.
    public var exposedRequestHeaders = HTTPSSETransport.defaultExposedRequestHeaders

    /// Further header fields, of requests and responses, whose values the log leaves out.
    ///
    /// At `trace` the transport logs whole HTTP messages. Name every header here that
    /// authenticates a client and that the log does not leave out anyway: `Authorization`,
    /// `Proxy-Authorization`, `Cookie`, `Set-Cookie`, and headers with `api-key`, `apikey`,
    /// `token`, `secret` or `password` in their name. Of `Mcp-Session-Id` the log shows eight
    /// characters. Set it before `start()`.
    public var redactedLogHeaders: Set<HTTPField.Name> = []

    /// The current keep-alive mode for the transport.
    public var keepAliveMode: KeepAliveMode = .ping {
        didSet {
            if oldValue != keepAliveMode {
                if keepAliveMode == .none {
                    stopKeepAliveTimer()
                } else {
                    startKeepAliveTimer()
                }
            }
        }
    }

    /// The number of active SSE channels currently connected to the server.
    var sseChannelCount: Int {
        get async { await sessionManager.channelCount }
    }

    // MARK: - Initialization

    public init(server: MCPServer, host: String = ProcessInfo.processInfo.hostName, port: Int = 8080) {
        self.server = server
        self.host = host
        self.port = port
    }

    public convenience init(server: MCPServer) {
        self.init(server: server, host: ProcessInfo.processInfo.hostName, port: 8080)
    }

    /// Initializes a decoupled HTTP+SSE transport with no server.
    ///
    /// Pass the transport to ``MCPServer/serve(over:gracefulShutdownSignals:logger:)``,
    /// which connects an ``MCPDispatcher`` and runs it. Each POST binds its
    /// `Mcp-Session-Id` session and its per-request SSE stream, then calls
    /// `handle`. OpenAPI endpoints are unavailable in this mode (they introspect
    /// the server's tools, which the decoupled transport does not hold).
    public init(host: String = ProcessInfo.processInfo.hostName, port: Int = 8080) {
        self.server = nil
        self.host = host
        self.port = port
    }

    /// Connects the dispatcher `serve` routes inbound POSTs through.
    public func connect(to dispatcher: any MCPDispatcher) {
        self.dispatcher = dispatcher
    }

    // MARK: - Server Lifecycle

    public func start() async throws {
        // Keyed off a successful bind: `self.adapter` is only ever a *bound*
        // adapter. Assigning before binding would strand the previous adapter's
        // listener (and its event-loop group) unreachable on a repeated start,
        // while the new bind fails with EADDRINUSE against it.
        guard self.adapter == nil else { return }

        // Made here rather than in `init`, because both are built from what is set
        // between `init` and `start()` (`serveOpenAPI`, custom routes,
        // `streamRetentionInterval`, `sessionRetentionInterval`). From now on such
        // a setting has no effect, also if no request has come yet.
        _ = router
        _ = sessionManager

        let adapter = NIOHTTPServerAdapter(engine: self, logger: logger)
        // Binding resolves an ephemeral `0` to the actual port. On failure the
        // adapter has shut its own event-loop group down before rethrowing.
        self.port = try await adapter.start()
        adapterLock.withLock { _adapter = adapter }
        startKeepAliveTimer()
    }

    /// Runs the transport and blocks until it is stopped.
    ///
    /// When executed inside a `ServiceGroup`, a graceful shutdown signal (e.g.
    /// `SIGINT`/`SIGTERM`) stops the adapter via ``stop()`` so this method returns
    /// and the group can drain. When called standalone, it returns once the
    /// listener closes — and, when `stop()` closed it, once the event loops are
    /// down too.
    public func run() async throws {
        try await start()
        try await withGracefulShutdownHandler {
            try await adapter?.waitUntilClosed()
        } onGracefulShutdown: { [weak self] in
            // `onGracefulShutdown` is synchronous; bridge to the async `stop()`.
            Task { [weak self] in try? await self?.stop() }
        }
    }

    public func stop() async throws {
        logger.info("Stopping server...")
        stopKeepAliveTimer()
        await sessionManager.closeListenStreams()
        await sessionManager.removeAllSessions()
        // Cleared before the throwing shutdown: if shutdown throws, the adapter
        // must not linger as if it were still serving.
        let adapter = adapterLock.withLock {
            defer { _adapter = nil }
            return _adapter
        }
        try await adapter?.shutdown()
        logger.info("Server stopped")
    }

    // MARK: - Transport

    /// Cancels the session's requests — in flight, and any that register later — and removes
    /// it, closing its SSE streams: the client has to initialize again.
    public func disconnect(_ session: Session) async {
        await sessionManager.disconnectSession(session)
    }

    /// Send raw data to the client associated with the current `Session`.
    public func send(_ data: Data) async throws {
        precondition(Session.current != nil, "Attempted to send without an active session")
        let session = Session.current!

        let string = (String(data: data, encoding: .utf8) ?? "").escapingUnicodeLineBreaksForSSE
        let message = SSEMessage(data: string)
        let routed = await sessionManager.routeSSEMessage(
            message,
            sessionID: session.id,
            preferredStreamID: Session.currentStreamContext?.streamID
        )
        if !routed {
            throw TransportError.bindingFailed("No routable SSE stream for session \(session.id.abbreviated)")
        }
    }

    // MARK: - MCPHTTPEngine

    public var configuredHost: String { host }
    public var configuredPort: Int { port }

    /// The maximum request-body size for the route matching `head`.
    public func maxBodySize(for head: HTTPRequest) -> Int {
        let (path, _) = Self.parseURI(head.path ?? "/")
        if let match = router.match(method: head.method, path: path),
           let perRoute = match.route.maxBodySize {
            return perRoute
        }
        return maxMessageSize
    }

    /// Route and dispatch one request from an unknown peer.
    public func handle(head: HTTPRequest, bodyStream: AsyncStream<Data>) async -> EngineResponse {
        await handle(head: head, bodyStream: bodyStream, peerAddress: nil)
    }

    /// Route and dispatch one request, returning the response the adapter writes.
    public func handle(
        head: HTTPRequest,
        bodyStream: AsyncStream<Data>,
        peerAddress: String?
    ) async -> EngineResponse {
        guard let recorder = HTTPExchangeRecorder(observer: exchangeObserver, request: head) else {
            return await route(head: head, bodyStream: bodyStream, peerAddress: peerAddress)
        }
        let recorded = recorder.recordingRequest(bodyStream)
        return recorder.recordingResponse(await route(head: head, bodyStream: recorded, peerAddress: peerAddress))
    }

    private func route(
        head: HTTPRequest,
        bodyStream: AsyncStream<Data>,
        peerAddress: String?
    ) async -> EngineResponse {
        let uri = head.path ?? "/"
        let (path, queryParams) = Self.parseURI(uri)

        // Origin allowlist: enforced before route matching so it covers every
        // route — MCP, legacy SSE, OAuth, OpenAPI, custom, and the OPTIONS CORS
        // preflight. Only requests that *carry* an Origin header are checked.
        // Comparison is case-insensitive (RFC 6454: scheme and host compare
        // case-insensitively, and intermediaries may re-case what browsers send
        // lowercase).
        if let allowedOrigins,
           let origin = head.headerFields[.origin]?.lowercased(),
           !allowedOrigins.contains(where: { $0.lowercased() == origin }) {
            logger.warning("Rejected request from disallowed Origin \(origin)")
            return EngineResponse(
                status: .forbidden,
                headerFields: [.contentType: "text/plain; charset=utf-8"],
                body: .buffered(Data("Origin not allowed.".utf8))
            )
        }

        guard let routeMatch = router.match(method: head.method, path: path) else {
            return EngineResponse(status: .notFound, headerFields: [:], body: .buffered(nil))
        }

        let request = HTTPRouteRequest<AsyncStream<Data>>(
            method: head.method, uri: uri, path: path,
            headerFields: Self.requestHeaderFields(from: head), body: bodyStream,
            pathParams: routeMatch.pathParams, queryParams: queryParams, peerAddress: peerAddress
        )

        do {
            let response = try await routeMatch.route.handler(self, request)
            return response.engineResponse
        } catch {
            logger.error("Route handler error: \(error.redactedDescription)")
            return EngineResponse(
                status: .internalServerError,
                headerFields: [:],
                body: .buffered(Data("Internal Server Error".utf8))
            )
        }
    }

    /// Bind a live connection to an SSE stream the engine just opened.
    public func registerConnection(
        _ connection: any SSEConnection,
        for registration: SSERegistration
    ) async -> SSEConnectionToken? {
        guard let bound = await sessionManager.register(
            connection: connection,
            sessionID: registration.sessionID,
            streamID: registration.streamID
        ) else {
            return nil
        }
        // A held-open stream logs its own connection line from `register`, before that
        // call returns. Every other bind is one POST's reply.
        if !bound.connection {
            logger.debug("Request SSE stream registered")
        }
        return SSEConnectionToken(streamID: registration.streamID, connectionToken: bound.token)
    }

    /// Mark an SSE stream disconnected when the adapter reports its socket closed.
    public func connectionDisconnected(_ token: SSEConnectionToken) async {
        // A connection's removal line is logged where the stream stops counting:
        // here, when the socket closes first, or from finish/remove when the
        // SSE response ends and this socket stays up. A removal already logged
        // must not be repeated as a request-stream debug line.
        let suppressDebug = await sessionManager.suppressesRequestRemovalLog(token.streamID)
        await sessionManager.markStreamDisconnected(
            streamID: token.streamID,
            connectionToken: token.connectionToken
        )
        await sessionManager.forgetRetiredConnection(token.streamID)
        if !suppressDebug {
            logger.debug("Request SSE stream removed")
        }
    }
}
#endif
