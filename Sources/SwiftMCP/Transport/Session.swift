//
//  Session.swift
//  SwiftMCP
//
//  Part of the always-on server *runtime* (not behind the `Server` trait): the
//  `@MCPServer` macro is core, and the `MCPServer` request-dispatch layer it
//  relies on accesses `Session.current`, so `Session` must compile without
//  swift-nio. Only the HTTP/SSE-specific members (the NIO `channel`, SSE
//  continuation, stream context) are gated behind `#if Server`.
//

import Foundation

/// Represents a connection session.
///
/// A session tracks the client identifier and the transport that should be used
/// for sending responses back to this client.
public actor Session {
    /// Unique identifier of the session/client.
    public let id: UUID

    /// The transport associated with this session. Weak to avoid retain cycles.
    public weak var transport: (any Transport)?

    #if Server
    /// The live SSE connection associated with this session, if any.
    ///
    /// Backed by whichever transport adapter is in use (NIO, in-memory, …) via the
    /// ``SSEConnection`` seam — `Session` holds no swift-nio type.
    public var connection: (any SSEConnection)?

    /// Continuation for the SSE response stream.
    /// When set, `sendSSE` yields formatted event data into this stream.
    var sseContinuation: AsyncStream<Data>.Continuation?
    #endif

    // MARK: - Request/Response Tracking
    /// Correlates the server→client requests this session sent (sampling /
    /// elicitation / roots / ping) to their replies, by id — JSONFoundation's
    /// generic JSON-RPC caller primitive, held inside this actor and called
    /// synchronously. See ``RequestCorrelator``.
    internal let responses = RequestCorrelator<JSONRPCID, JSONRPCMessage>()

    // MARK: - OAuth token (light-weight session storage)
    /// Access-token issued for this session (if any).
    public var accessToken: String?

    /// Absolute expiry date for `accessToken`.
    public var accessTokenExpiry: Date?

    /// ID token from OAuth response (if any).
    public var idToken: String?

    /// User information fetched from the OAuth provider (if any).
    public var userInfo: UserInfo?

    /// The subject OAuth validation named for `accessToken`, such as an introspected opaque token's `sub`.
    internal var accessTokenSubject: String?

    /// While the issuer owes an answer to the request for `userInfo`: the token, and when to ask again.
    internal var userInfoRetry: (token: String, date: Date)?

    /// The kernel-reported identity of the client process, for a session that
    /// came over a ``UnixSocketTransport``; `nil` for every other transport.
    ///
    /// Read once when the connection was accepted and never changed after, so
    /// server code can authorize on it inside a tool call:
    /// `await Session.current?.peerCredentials?.uid`. A client cannot set it:
    /// only the transport does. See ``PeerCredentials``.
    public internal(set) var peerCredentials: PeerCredentials?

    /// Convenience accessors for common user info fields
    public var userID: String? { userInfo?.sub }
    public var email: String? { userInfo?.email }
    public var name: String? { userInfo?.name }
    public var givenName: String? { userInfo?.givenName }
    public var familyName: String? { userInfo?.familyName }
    public var picture: String? { userInfo?.picture }
    public var emailVerified: Bool? { userInfo?.emailVerified }

    /// The minimum log level for this session (default: .info)
    public var minimumLogLevel: LogLevel = .info

    /// Client capabilities received during initialization (if any).
    public var clientCapabilities: ClientCapabilities?

    /// Client info received during initialization (if any).
    public var clientInfo: Implementation?

    /// The protocol version negotiated during initialize.
    public var negotiatedProtocolVersion: String?

    /// Whether this session has received an MCP initialize request.
    public var hasReceivedInitializeRequest: Bool = false

    /// URIs that this session has subscribed to for resource-updated notifications.
    internal var subscribedResourceURIs: Set<ResourceURI> = []

    /// Modern `subscriptions/listen` on a line transport; see `Session+Listen.swift`.
    internal var lineListen: LineListenSubscription?

    /// How many subscription requests the server did not pass on to SwiftMCP's own dispatch, or
    /// `nil` while that has answered nothing; see `Session+Subscriptions.swift`.
    internal var subscriptionsKeptByServer: Int?
    internal var awaitsFirstMessage = false // the client connected to a socket but sent nothing yet

    /// Cancellation hooks for the requests currently being processed on this
    /// session, keyed by JSON-RPC id. Fired by `notifications/cancelled`.
    private var inFlightRequests: [JSONRPCID: @Sendable () -> Void] = [:]

    /// Ids whose in-flight request was explicitly cancelled; consumed on
    /// unregister so the now-unwanted response can be suppressed.
    private var cancelledRequestIDs: Set<JSONRPCID> = []

    /// Cancellations that raced ahead of their request's registration
    /// (dispatch tasks are unordered); consumed on registration so the
    /// request is cancelled the moment it registers.
    internal var pendingCancellations: Set<JSONRPCID> = []

    /// Live `events/stream` push streams of this session, keyed by request id:
    /// they outlive their request's dispatch (see `MCPServer+EventStream.swift`),
    /// so `notifications/cancelled` has to find them here.
    internal var eventStreams: [JSONRPCID: EventStreamRegistration] = [:]

    /// Streamable HTTP request streams whose client already went, so a push
    /// stream that registers on one late is cancelled at once.
    internal var closedRequestStreams: Set<UUID> = []

    /// Marked once the client is disconnected (``Transport/disconnect(_:)``) —
    /// from any isolation, so that the session manager marks it before anything
    /// else of the disconnect, and every check sees it at once: a request that
    /// registers after is cancelled the moment it does, work does not begin
    /// (``workUnlessDisconnected(onStream:_:)``), and no stream opens.
    internal nonisolated let disconnection = DisconnectMark()

    /// Timestamp of the most recent activity associated with this session.
    public var lastActivityAt: Date = Date()

    /// How often the client sent something: a sign of life, which ``lastActivityAt``
    /// is not, since what the server sends moves that too.
    internal var receivedMessageCount = 0

    /// Optional expiry deadline used for retained sessions after disconnect.
    public var expiresAt: Date?

    #if Server
    /// Creates a new session.
    /// - Parameters:
    ///   - id: The unique session identifier.
    ///   - connection: The SSE connection associated with this session, if any.
    public init(id: UUID, connection: (any SSEConnection)? = nil) {
        self.id = id
        self.connection = connection
    }
    #else
    /// Creates a new session.
    /// - Parameter id: The unique session identifier.
    public init(id: UUID) {
        self.id = id
    }
    #endif

    @TaskLocal
    internal static var taskSession: Session?

    /// Accessor for the current session stored in task local storage.
    public static var current: Session! {
        taskSession
    }

    #if Server
    @TaskLocal
    internal static var taskStreamContext: OutboundStreamContext?

    internal static var currentStreamContext: OutboundStreamContext? {
        taskStreamContext
    }
    #endif

    /// Runs `operation` with this session bound to `Session.current`.
    public func work<T: Sendable>(_ operation: @Sendable (Session) async throws -> T) async rethrows -> T {
        try await Self.$taskSession.withValue(self) {
            try await operation(self)
        }
    }

    #if Server
    /// Runs `operation` with this session and an outbound stream context bound.
    internal func work<T: Sendable>(
        onStream streamContext: OutboundStreamContext?,
        _ operation: @Sendable (Session) async throws -> T
    ) async rethrows -> T {
        try await Self.$taskSession.withValue(self) {
            try await Self.$taskStreamContext.withValue(streamContext) {
                try await operation(self)
            }
        }
    }

    /// Runs `operation` as ``work(onStream:_:)`` does — unless the client was disconnected
    /// (``disconnectRequests()``), then `nil`. Checked on the session as the work begins, so a
    /// disconnect comes either before, and nothing runs, or after, and the work was admitted
    /// as a request in flight is.
    internal func workUnlessDisconnected<T: Sendable>(
        onStream streamContext: OutboundStreamContext? = nil,
        _ operation: @Sendable (Session) async throws -> T
    ) async rethrows -> T? {
        guard !disconnection.isMarked else { return nil }
        return try await work(onStream: streamContext, operation)
    }

    /// Indicates whether this session currently has an active SSE connection.
    public var hasActiveConnection: Bool {
        sseContinuation != nil && (connection?.isConnected ?? false)
    }

    /// Send an SSE message through the session's stream continuation.
    /// - Parameter message: The message to send.
    func sendSSE(_ message: SSEMessage) async {
        guard let transport = transport as? HTTPSSETransport else { return }
        await transport.routeSSEMessage(
            message,
            sessionID: id,
            preferredStreamID: Self.currentStreamContext?.streamID
        )
    }

    /// Set the SSE stream continuation for this session.
    func setSSEContinuation(_ continuation: AsyncStream<Data>.Continuation?) {
        self.sseContinuation = continuation
    }
    #endif

    // MARK: - Convenience Mutators

    /// Update the access token stored for this session.
    /// - Parameter token: The new access token value.
    public func setAccessToken(_ token: String?) {
        self.accessToken = token
    }

    /// Update the expiry date for the stored access token.
    /// - Parameter date: The new expiry date.
    public func setAccessTokenExpiry(_ date: Date?) {
        self.accessTokenExpiry = date
    }

    /// Update the associated transport (weak reference) for this session.
    public func setTransport(_ transport: (any Transport)?) {
        self.transport = transport
    }

    #if Server
    /// Update the connection associated with this session.
    public func setConnection(_ connection: (any SSEConnection)?) {
        self.connection = connection
    }
    #endif

    /// Update the userInfo stored for this session.
    public func setUserInfo(_ info: UserInfo?) {
        self.userInfo = info
    }

    /// Update the ID token stored for this session.
    public func setIDToken(_ token: String?) {
        self.idToken = token
    }

    /// Update the expiry deadline used for retained sessions.
    public func setExpiresAt(_ date: Date?) {
        expiresAt = date
    }

    /// Sends a JSON-RPC message to the client and waits for the response.
    /// - Parameter message: The JSON-RPC message to send
    /// - Returns: The response message from the client
    /// - Throws: An error if the message fails to send or if no response is received
    @discardableResult public func send(_ message: JSONRPCMessage) async throws -> JSONRPCMessage {
        guard !disconnection.isMarked else { throw CancellationError() }
        guard let messageId = message.id else {
            preconditionFailure("Message requires an id")
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<JSONRPCMessage, Error>) in
            responses.register(messageId, continuation)

            // Send the message via the transport, activating the session context.
            Task {
                do {
                    try await self.work { _ in
                        try await transport?.send(message)
                    }
                } catch {
                    // A no-op if a reply already resolved this id.
                    _ = self.responses.fail(messageId, with: error)
                }
            }
        }
    }

    /// Handles an incoming JSON-RPC response by matching it with a waiting continuation.
    /// - Parameter response: The response message to handle
    internal func handleResponse(_ response: JSONRPCMessage) {
        guard let messageId = response.id else { return }
        responses.resolve(messageId, with: response)
    }

    /// Sends a JSON-RPC request with an auto-generated ID and waits for the response.
    /// - Parameters:
    ///   - method: The method name to call
    ///   - params: Optional parameters for the request
    /// - Returns: The response message from the client
    /// - Throws: An error if the request fails or if no response is received
    public func request(method: String, params: JSONDictionary? = nil) async throws -> JSONRPCMessage {
        let message = JSONRPCMessage.request(
            id: .string(UUID().uuidString),
            method: method,
            params: params.map(JSONValue.object)
        )
        return try await send(message)
    }

    public func request<T: Encodable & Sendable>(method: String, params value: T) async throws -> JSONRPCMessage {
        try await request(method: method, params: JSONDictionary(encoding: value))
    }

    /// Cancels all waiting continuations when the session is being removed.
    /// This prevents continuation leaks when sessions are disconnected.
    internal func cancelAllWaitingTasks() {
        responses.failAll()
        cancelEventStreams()
    }

    // MARK: - In-Flight Request Cancellation

    /// Registers a cancellation hook for a request this session is currently
    /// processing, so a later `notifications/cancelled` can reach it. A
    /// cancellation that raced ahead of this registration fires immediately.
    /// See `MCPServer.processCancellableRequest`.
    internal func registerInFlightRequest(id: JSONRPCID, cancel: @escaping @Sendable () -> Void) {
        if pendingCancellations.remove(id) != nil || disconnection.isMarked {
            cancelledRequestIDs.insert(id)
            cancel()
            return
        }
        inFlightRequests[id] = cancel
    }

    /// Removes the hook once processing finished. Returns `true` when the
    /// request was explicitly cancelled while in flight, so the caller can
    /// suppress the response the client stopped listening for.
    internal func unregisterInFlightRequest(id: JSONRPCID) -> Bool {
        inFlightRequests.removeValue(forKey: id)
        // A cancellation that arrived after completion lost the race the spec
        // allows; drop it rather than let it linger against a finished id.
        pendingCancellations.remove(id)
        return cancelledRequestIDs.remove(id) != nil
    }

    /// Cancels every request this session is processing, and every one that
    /// registers from now on, as when its client goes: each task sees
    /// cooperative cancellation, and its response is suppressed. See
    /// ``Transport/disconnect(_:)``.
    internal func disconnectRequests() {
        disconnection.mark()
        let hooks = inFlightRequests
        inFlightRequests = [:]
        for (id, cancel) in hooks {
            cancelledRequestIDs.insert(id)
            cancel()
        }
        cancelEventStreams()
    }

    /// Cancels the in-flight request with the given id. The request's task
    /// sees ordinary Swift cooperative cancellation. An id that has not
    /// registered yet is retained briefly (dispatch tasks are unordered, so
    /// the notification can overtake its request); ids are never legitimately
    /// reused within a session, so retention cannot misfire. A completed id
    /// is a no-op, as the MCP cancellation spec requires.
    public func cancelInFlightRequest(id: JSONRPCID) {
        if let stream = eventStreams.removeValue(forKey: id) {
            stream.cancel()
            return
        }
        if let cancel = inFlightRequests.removeValue(forKey: id) {
            cancelledRequestIDs.insert(id)
            cancel()
            return
        }
        // Bounded: only a peer streaming cancellations for requests that never
        // existed could grow this, and such a peer gets no cancellation
        // guarantees anyway.
        guard pendingCancellations.count < 128 else { return }
        pendingCancellations.insert(id)
    }
}
