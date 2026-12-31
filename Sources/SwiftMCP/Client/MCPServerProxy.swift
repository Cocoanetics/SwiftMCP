#if Client
import SwiftCross
import Logging

/// A proxy for interacting with an MCP server over stdio, TCP, or SSE.
public final actor MCPServerProxy {
    internal struct NotificationHandlerBox: Sendable {
        let payloadTypeDescription: String
        let handle: @Sendable (
            MCPServerProxy,
            JSONRPCMessage.JSONRPCNotificationData
        ) async throws -> Void
    }

    internal struct ToolsListResult: Decodable, Sendable {
        let tools: [MCPTool]
    }

    internal struct ResourcesListResult: Decodable, Sendable {
        let resources: [SimpleResource]
    }

    internal struct ResourceTemplatesListResult: Decodable, Sendable {
        let resourceTemplates: [SimpleResourceTemplate]
    }

    internal struct ResourceReadResult: Decodable, Sendable {
        let contents: [GenericResourceContent]
    }

    internal struct PromptsListResult: Decodable, Sendable {
        let prompts: [Prompt]
    }

    internal struct ResourceUpdatedParams: Decodable, Sendable {
        let uri: String
    }

    internal enum NotificationMethod {
        static let log = "notifications/message"
        static let progress = "notifications/progress"
        static let toolsListChanged = "notifications/tools/list_changed"
        static let resourcesListChanged = "notifications/resources/list_changed"
        static let promptsListChanged = "notifications/prompts/list_changed"
        static let resourceUpdated = "notifications/resources/updated"
        static let subscriptionsAcknowledged = "notifications/subscriptions/acknowledged"
    }

    public let logger = Logger(label: "com.cocoanetics.SwiftMCP.MCPServerProxy")

    /// The configuration for the MCP server.
    public let config: MCPServerConfig

    /// Optional Bonjour service name to prefer during discovery.
    public var service: String?

    /// Specifies whether the list of tools from the server should be cached.
    public let cacheToolsList: Bool

    /// Base metadata included in _meta for ALL requests (e.g., accessToken).
    public var meta: JSONDictionary = [:]

    internal var cachedTools: [MCPTool]?
    private var requestIdSequence: Int = 0

    internal func nextRequestID() -> JSONRPCID {
        defer { requestIdSequence += 1 }
        return .integer(requestIdSequence)
    }

    /// Correlates the SSE / streamable-HTTP path's outbound requests to their
    /// replies, by id — JSONFoundation's ``RequestCorrelator``, held in this actor.
    /// (The stdio / TCP / in-process paths correlate inside their `JSONRPCPeer`.)
    internal let responses = RequestCorrelator<JSONRPCID, JSONRPCMessage>()
    internal var streamFailure: Error?
    internal var isDisconnecting = false
    internal var connectedSessionGeneration: Int?

    /// Whether the server ended the current Streamable HTTP session. Reset by `connect()`.
    /// A handler installed after invalidation can read this state; events are not replayed.
    public internal(set) var isSessionInvalidated = false

    /// Receives session invalidation once per established connection, in a separate task.
    /// Not called for local disconnects, failed connects, or other transport failures.
    public var sessionInvalidationHandler: (any MCPServerProxySessionInvalidationHandler)?
    /// The shared HTTP connection pool for every SSE / streamable-HTTP request
    /// made by this proxy. Created lazily per connection and retired by
    /// `disconnect()`; a request keeps the one it started on.
    internal var httpSession: MCPProxyHTTPSession?

    /// The current connection's `URLSession`, if one has been created.
    internal var urlSession: URLSession? {
        httpSession?.session
    }

    public internal(set) var endpointURL: URL?
    public internal(set) var sessionID: String?
    internal var streamTask: Task<Void, Error>?
    /// The notifications of ``streamTask``'s stream. Kept past the stream's end, so
    /// that retiring the stream also reaches the handlers that outlive it.
    internal var streamNotifications: NotificationQueue?
    /// Identifies the currently-active stream. Bumped whenever a stream is
    /// retired (reconnect / disconnect) so a late `handleStreamTermination`
    /// from a now-stale stream task is ignored instead of failing the requests
    /// of the connection that replaced it.
    internal var streamGeneration: Int = 0

    public internal(set) var serverName: String?
    public internal(set) var serverVersion: String?
    public internal(set) var serverDescription: String?
    /// The server's human-friendly display title, if it advertised one (2025-06-18+).
    public internal(set) var serverTitle: String?
    /// The server's website URL, if it advertised one (2025-06-18+).
    public internal(set) var serverWebsiteUrl: URL?
    /// The server's display icons (2025-06-18+); empty when none were advertised.
    public internal(set) var serverIcons: [Icon] = []
    /// Instructions describing how to use the server and its tools, if it advertised any.
    public internal(set) var serverInstructions: String?
    public internal(set) var serverCapabilities: ServerCapabilities?

    /// The most recent `server/discover` result, cached by ``discover()`` for
    /// introspection (supported versions, capabilities, server identity). `nil`
    /// until ``discover()`` is called.
    public internal(set) var lastDiscover: DiscoverResult?

    /// The protocol revision negotiated with the server during `initialize`
    /// (the value the server echoed back, which may be older than the `latest`
    /// the client proposed). `nil` until the handshake completes. The client
    /// honors this when acting on the connection — notably the
    /// `MCP-Protocol-Version` header it sends on subsequent streamable-HTTP
    /// requests.
    public internal(set) var negotiatedProtocolVersion: String?

    /// Which era `connect()` should negotiate. Defaults to ``MCPClientEraPreference/auto``:
    /// probe `server/discover`, falling back to `initialize` for legacy servers.
    /// Set ``MCPClientEraPreference/legacy`` to skip the probe.
    public var eraPreference: MCPClientEraPreference = .auto

    /// The protocol revision `connect()` proposes; `nil` (the default) proposes the
    /// newest one this client implements.
    ///
    /// - A legacy revision (`2025-03-26`, `2025-06-18`, `2025-11-25`) is proposed in
    ///   `initialize` without a `server/discover` probe. The server may still answer
    ///   with an older revision it supports; ``negotiatedProtocolVersion`` holds the
    ///   result.
    /// - A modern revision (`2026-07-28`) is selected from `server/discover` when the
    ///   server offers it; under ``MCPClientEraPreference/auto`` a server without it
    ///   falls back to the legacy handshake.
    ///
    /// `connect()` throws before opening a transport when this is not in
    /// ``MCPProtocolVersion/supported``. It also throws when this contradicts
    /// ``eraPreference`` (a legacy revision with ``MCPClientEraPreference/modern``,
    /// or the reverse).
    public var preferredProtocolVersion: String?

    /// The era of the current connection; `nil` before `connect()` completes.
    public internal(set) var negotiatedEra: MCPClientEra?

    /// The modern revision selected from `server/discover`, when ``negotiatedEra``
    /// is ``MCPClientEra/modern``.
    public internal(set) var modernProtocolVersion: String?

    /// How long the era probe waits for a line-transport server to answer
    /// `server/discover` before falling back to the legacy handshake.
    public var eraProbeTimeout: TimeInterval = 3

    /// The log level sent as `_meta` on every modern request; omitted when `nil`.
    public var requestLogLevel: LogLevel?

    /// **Experimental.** Answers MRTR `input_required` rounds from modern servers.
    public var inputHandler: (any MCPClientInputHandler)?

    /// The most `input_required` rounds a single request may take before failing.
    public var maxInputRounds: Int = 10

    /// Client identity sent as `_meta` on modern requests (set by `connect`).
    internal var clientIdentity: (name: String, version: String) = ("swiftmcp-client", "1.0.0")

    /// Mirrored-header parameters per tool, read from the raw `tools/list`
    /// `inputSchema` (`x-mcp-header`) — the typed schema model drops vendor keys.
    internal var headerParameters: [String: [String: String]]?

    /// Mirrored-header parameters per event type, read from the raw `events/list`
    /// `inputSchema` (`x-mcp-header`), for `events/poll`, `events/stream`,
    /// `events/subscribe` and `events/unsubscribe`.
    internal var eventHeaderParameters: [String: [String: String]]?

    internal var notificationHandlers: [String: NotificationHandlerBox] = [:]

    /// The desired set of subscribed resource URIs. `subscribeResource` adds to
    /// this set and `unsubscribeResource` removes from it. After any successful
    /// `initialize` the proxy replays all recorded URIs so subscriptions survive
    /// session resets without every caller having to implement its own reconnect
    /// dance. Cleared by `disconnect()` — an intentional teardown starts fresh.
    internal var subscribedResourceURIs: Set<URL> = []

    /// The task holding the modern `subscriptions/listen` request open, and the
    /// generation that invalidates superseded ones (`MCPServerProxy+Listen.swift`).
    internal var listenTask: Task<Void, Never>?
    internal var listenAcknowledgementTimers: [Int: Task<Void, Never>] = [:]
    internal var lineListenTurnTimer: Task<Void, Never>?
    internal var listenGeneration: Int = 0
    /// Waiters must not follow a successor across an explicit cancellation.
    internal var listenCancellationGeneration: Int = 0
    /// The generation each in-flight listen request belongs to, by request id.
    internal var listenRequestGenerations: [JSONRPCID: Int] = [:]
    /// Line transports re-number requests in their peer, and their servers apply
    /// listens in arrival-task order. So at most one line listen is sent without
    /// its acknowledgement: this generation, which the next acknowledgement is for.
    internal var lineListenAwaitingAcknowledgement: Int?
    /// Line listen tasks waiting for ``lineListenAwaitingAcknowledgement`` to clear.
    internal var lineListenTurnWaiters: [CheckedContinuation<Void, Never>] = []
    /// How long a caller waits for the server to acknowledge a new filter, and
    /// how long an unacknowledged line listen holds back the next one.
    internal var listenAcknowledgementTimeout: UInt64 = 10_000_000_000
    /// Callers waiting for a generation's `notifications/subscriptions/acknowledged`.
    internal var listenAcknowledgementWaiters: [
        Int: [CheckedContinuation<ListenAcknowledgement, Error>]
    ] = [:]
    /// An acknowledgement that arrived before its caller began waiting. Kept
    /// per generation so the caller still observes the honored filter or error.
    internal var listenAcknowledgementResults: [
        Int: Result<ListenAcknowledgement, Error>
    ] = [:]

    /// The in-flight `events/stream` attempts, by the string form of their
    /// request id — the subscription id the server echoes in the `_meta` of every
    /// `notifications/events/*` (`MCPServerProxy+EventStream.swift`).
    internal var eventStreamRoutes: [String: AsyncStream<EventStreamInboxItem>.Continuation] = [:]

    /// Optional handler for log notifications from the server.
    public var logNotificationHandler: (any MCPServerProxyLogNotificationHandling)? {
        didSet {
            updateLogNotificationRegistration()
        }
    }

    /// Optional handler for progress notifications from the server.
    public var progressNotificationHandler: (any MCPServerProxyProgressNotificationHandling)? {
        didSet {
            updateProgressNotificationRegistration()
        }
    }

    /// Optional handler for resource-updated notifications from the server.
    /// Installing this handler enables the client to receive `notifications/resources/updated`
    /// for subscribed resources. The client automatically advertises subscription support
    /// during initialization when this handler is set before `connect()`.
    public var resourceNotificationHandler: (any MCPServerProxyResourceNotificationHandling)? {
        didSet {
            updateResourceNotificationRegistration()
        }
    }

    /// Optional handler for tools list-changed notifications.
    /// When set, the client advertises support during initialization
    /// (if set before `connect()`).
    public var toolsListChangedHandler: (any MCPServerProxyToolsListChangedHandling)? {
        didSet {
            updateToolsListChangedRegistration()
            refreshListenSubscription()
        }
    }

    /// Optional handler for resources list-changed notifications.
    /// When set, the client advertises support during initialization
    /// (if set before `connect()`).
    public var resourcesListChangedHandler: (any MCPServerProxyResourcesListChangedHandling)? {
        didSet {
            updateResourcesListChangedRegistration()
            refreshListenSubscription()
        }
    }

    /// Optional handler for prompts list-changed notifications.
    /// When set, the client advertises support during initialization
    /// (if set before `connect()`).
    public var promptsListChangedHandler: (any MCPServerProxyPromptsListChangedHandling)? {
        didSet {
            updatePromptsListChangedRegistration()
            refreshListenSubscription()
        }
    }

    /// The shared JSON-RPC correlator driving the line-based transports
    /// (stdio / TCP / in-process), in pull mode over ``lineTransport``. The
    /// SSE / streamable-HTTP path keeps its own request-scoped flow (it needs
    /// cross-channel typed termination errors the peer doesn't model), but its
    /// id→reply bookkeeping now also rides ``RequestCorrelator`` (``responses``).
    internal var linePeer: JSONRPCPeer?
    /// The line transport the ``linePeer`` owns; retained so it can be closed on
    /// `disconnect`.
    internal var lineTransport: (any JSONRPCMessageTransport)?
    /// The in-process server runner for `.stdioHandles`, retained so its loopback
    /// server end keeps running and can be torn down on `disconnect`.
    internal var inProcessLoopback: InProcessServerLoopback?
    internal var retiringLoopbacks: [InProcessServerLoopback] = []
    internal var inProcessShutdownGrace: TimeInterval = 5
    internal var endpointContinuation: CheckedContinuation<URL, Error>?
    /// The first general GET attempt's outcome, retained if it beats the waiter.
    internal var generalSSEResult: Result<Void, Error>?
    internal var generalSSEContinuation: CheckedContinuation<Void, Error>?

    public init(config: MCPServerConfig, cacheToolsList: Bool = false) {
        self.config = config
        self.service = nil
        self.cacheToolsList = cacheToolsList
    }
}

extension JSONRPCID {
    internal var stringValue: String {
        switch self {
        case .integer(let value):
            return String(value)
        case .string(let value):
            return value
        }
    }
}
#endif
