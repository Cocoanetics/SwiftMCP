#if Client
import SwiftCross

extension MCPServerProxy {
    /// Connects to the MCP server over SSE, TCP, a Unix-domain socket, or stdio. Legacy streamable HTTP
    /// waits up to 10 seconds for the general notification GET response; unsupported
    /// GETs and initial transport errors allow connecting while the stream retries.
    /// - Parameters:
    ///   - clientName: The client name sent during the MCP handshake.
    ///   - clientVersion: The client version sent during the MCP handshake.
    public func connect(
        clientName: String = "swiftmcp-client",
        clientVersion: String = "1.0.0"
    ) async throws {
        if let preferred = preferredProtocolVersion, !MCPProtocolVersion.supported.contains(preferred) {
            throw MCPServerProxyError.communicationError(
                "Unsupported preferredProtocolVersion: \(preferred). "
                    + "Supported versions: \(MCPProtocolVersion.supportedDescending.joined(separator: ", "))"
            )
        }

        connectedSessionGeneration = nil
        isSessionInvalidated = false
        isDisconnecting = false
        streamFailure = nil
        endpointURL = nil
        // Clear any version carried over from a previous connection so the
        // re-`initialize` below proposes `latest` afresh rather than echoing a
        // stale negotiated version in its `MCP-Protocol-Version` header.
        negotiatedProtocolVersion = nil

        // Reset the session identity so a reconnect after `.sessionInvalidated`
        // starts clean. The stdio/TCP cases immediately assign a fresh
        // client-side UUID below; the SSE case must NOT send a stale
        // `Mcp-Session-Id` on the initialize POST, because a server that has
        // forgotten the session rejects it as "Unknown session" before it can
        // create a new one. (#125)
        sessionID = nil

        // Retire any stream left over from a previous connection: cancel it and
        // advance the generation so reconnecting on the same proxy neither leaves
        // a second general-SSE loop running nor lets that stale loop's eventual
        // `handleStreamTermination` fail this connection's requests. (#125)
        retireStream()

        let connectionGeneration = streamGeneration
        switch config {
        case .stdio(let stdioConfig):
            #if os(macOS) || os(Linux) || os(Windows)
                sessionID = UUID().uuidString
                await startLinePeer(transport: makeStdioTransport(stdioConfig))
                try await establishConnection(
                    clientName: clientName,
                    clientVersion: clientVersion,
                    reconnect: { [weak self] in
                        // Re-spawn rather than reuse: a legacy server may have
                        // wedged on the unknown pre-`initialize` probe.
                        guard let self else { return }
                        await self.restartStdioPeer(stdioConfig)
                    }
                )
            #else
                throw MCPServerProxyError.unsupportedPlatform(
                    "Stdio-based MCP servers require Process support."
                )
            #endif

        case .stdioHandles(let server):
            sessionID = UUID().uuidString
            // Talk to the embedded server over JSONFoundation's in-memory loopback
            // pair — no OS pipes — with the same peer driving the client end.
            let loopback = InProcessServerLoopback(server: server)
            loopback.start()
            inProcessLoopback = loopback
            await startLinePeer(transport: loopback.clientTransport)
            try await establishConnection(clientName: clientName, clientVersion: clientVersion)

        case .tcp(let tcpConfig):
            try await connectTCP(tcpConfig: tcpConfig, clientName: clientName, clientVersion: clientVersion)

        case .unix(let unixConfig):
            try await connectUnix(unixConfig, clientName: clientName, clientVersion: clientVersion)

        case .sse(let sseConfig):
            try await connectSSE(sseConfig: sseConfig, clientName: clientName, clientVersion: clientVersion)
        }
        guard connectionGeneration == streamGeneration, !isDisconnecting else { return }
        if let streamFailure { throw streamFailure }
        connectedSessionGeneration = connectionGeneration
    }

    private func connectTCP(
        tcpConfig: MCPServerTcpConfig,
        clientName: String,
        clientVersion: String
    ) async throws {
        sessionID = UUID().uuidString
        let resolvedConfig = resolveTcpConfig(tcpConfig)
        let transport = try await makeTCPTransport(resolvedConfig)
        await startLinePeer(transport: transport)
        try await establishConnection(clientName: clientName, clientVersion: clientVersion)
    }

    /// Builds the line transport for a TCP connection. A direct host:port uses
    /// JSONFoundation's POSIX-socket ``TCPClientTransport`` (no Network framework,
    /// so it works on Linux too); Bonjour discovery stays on the Network-framework
    /// ``TCPConnection``, wrapped onto the shared transport seam.
    private func makeTCPTransport(
        _ config: MCPServerTcpConfig
    ) async throws -> any JSONRPCMessageTransport {
        switch config.endpoint {
        case .direct(let host, let port):
            #if os(Windows)
                throw MCPServerProxyError.unsupportedPlatform(
                    "Direct TCP connections are not supported on this platform."
                )
            #else
                // `TCPClientTransport.init` blocks while it resolves and connects,
                // so run it off the actor to avoid stalling the proxy.
                return try await Task.detached {
                    try TCPClientTransport(host: host, port: port, framing: LineFraming())
                }.value
            #endif
        case .bonjour:
            #if canImport(Network)
                let connection = TCPConnection(config: config)
                try await connection.start()
                return LineConnectionTransport(connection: connection)
            #else
                throw MCPServerProxyError.unsupportedPlatform(
                    "Bonjour TCP discovery requires the Network framework."
                )
            #endif
        }
    }

    private func connectSSE(
        sseConfig: MCPServerSseConfig,
        clientName: String,
        clientVersion: String
    ) async throws {
        try await connectSSEStream(
            sseConfig: sseConfig,
            clientName: clientName,
            clientVersion: clientVersion
        )
    }

    /// Disconnects from the MCP server.
    public func disconnect() async {
        connectedSessionGeneration = nil
        isDisconnecting = true
        let disconnectError = CancellationError()
        streamFailure = disconnectError
        failPendingResponseTasks(with: disconnectError)
        if let endpointContinuation {
            self.endpointContinuation = nil
            endpointContinuation.resume(throwing: disconnectError)
        }

        retireStream()
        cancelListenSubscription()
        httpSession?.retire()
        httpSession = nil
        endpointURL = nil

        switch config {
        case .stdio, .stdioHandles, .tcp, .unix:
            // Closing the peer fails its in-flight requests and tears down the
            // transport it owns (which stops the underlying connection).
            await linePeer?.close()
            linePeer = nil
            lineTransport = nil
            inProcessLoopback?.stop()
            inProcessLoopback = nil
        case .sse:
            break
        }

        sessionID = nil
        subscribedResourceURIs = []
    }

    /// Drives a line-based transport (stdio / TCP / in-process) through the shared
    /// ``JSONRPCPeer`` in pull mode: the peer owns the read loop, correlates our
    /// requests with their responses by id, dispatches inbound notifications to
    /// our handlers, and replies to inbound requests (e.g. `ping`).
    internal func startLinePeer(transport base: any JSONRPCMessageTransport) async {
        // Requests the proxy numbers itself (`events/stream`) bypass the peer.
        let transport = ProxyNumberedLineTransport(wrapping: base, for: self)
        let peer = JSONRPCPeer(transport: transport)
        await peer.setHandlers(
            request: { [weak self] method, params in
                guard let self else {
                    return .failure(.internalError("client released"))
                }
                return await self.handleLinePeerRequest(method: method, params: params)
            },
            notification: { [weak self] method, params in
                await self?.handleNotification(method: method, params: params)
            }
        )
        lineTransport = transport
        linePeer = peer
        await peer.start()
    }

    /// Handles a server-initiated request arriving over a line transport. The MCP
    /// client answers `ping`; anything else it does not implement is rejected with
    /// method-not-found (rather than silently leaving the server waiting).
    internal func handleLinePeerRequest(
        method: String,
        params: JSONValue?
    ) async -> Result<JSONValue, JSONRPCError> {
        switch method {
        case "ping":
            return .success(.object([:]))
        default:
            logger.debug("[MCP DEBUG] Unhandled client request: \(method)")
            return .failure(.methodNotFound(method))
        }
    }

    /// Routes a notification delivered by the line peer through the same handler
    /// stack the SSE path uses.
    internal func handleNotification(method: String, params: JSONValue?) async {
        await handleNotification(
            JSONRPCMessage.JSONRPCNotificationData(method: method, params: params)
        )
    }

    internal func failPendingResponseTasks(with error: Error) {
        responses.failAll(with: error)
    }

    /// Creates the notification queue of the stream about to open.
    internal func openStreamNotificationQueue() -> NotificationQueue {
        let queue = NotificationQueue(for: self)
        streamNotifications = queue
        return queue
    }

    /// Retire the active stream task: cancel it and its notifications, and advance the generation so a
    /// late `handleStreamTermination` from the now-stale task is ignored.
    internal func retireStream() {
        completeGeneralSSEReadiness(.failure(CancellationError()), generation: streamGeneration)
        generalSSEResult = nil
        streamTask?.cancel()
        streamTask = nil
        streamNotifications?.cancel()
        streamNotifications = nil
        streamGeneration += 1
    }

    internal func handleStreamTermination(_ error: Error, generation: Int) {
        // Ignore terminations from a stream that has since been retired by a
        // reconnect or disconnect. Without this, a leftover general-SSE loop that
        // hits the server's "unknown session" 404 would fail the requests of the
        // connection that replaced it (e.g. a reconnect's `initialize`). (#125)
        guard generation == streamGeneration else {
            return
        }
        guard !isDisconnecting else {
            return
        }

        let failure = Self.communicationFailure(error)

        if streamFailure == nil {
            streamFailure = failure
        }

        recordSessionInvalidationIfNeeded(error, generation: generation)
        let terminalError = streamFailure ?? failure
        failPendingResponseTasks(with: terminalError)
        completeGeneralSSEReadiness(.failure(terminalError), generation: generation)

        if let endpointContinuation {
            self.endpointContinuation = nil
            endpointContinuation.resume(throwing: terminalError)
        }
    }

    internal func initialize(clientName: String, clientVersion: String) async throws {
        let requestId = nextRequestID()
        var params: JSONDictionary = [
            "protocolVersion": .string(proposedLegacyProtocolVersion),
            "clientInfo": .object([
                "name": .string(clientName),
                "version": .string(clientVersion)
            ]),
            "capabilities": .object(buildClientCapabilities())
        ]

        // Add base metadata if present
        if !meta.isEmpty {
            params["_meta"] = .object(meta)
        }

        let request = JSONRPCMessage.request(
            id: requestId,
            method: "initialize",
            params: .object(params)
        )
        let response = try await send(request)

        guard case let .response(responseData) = response,
              let result = responseData.result?.dictionaryValue else {
            throw MCPServerProxyError.communicationError("Invalid initialize response")
        }

        let rawServerDescription = extractServerDescription(from: result)
        let initResult = try Self.decodeJSONPayload(result, as: InitializeResult.self)
        // The server echoes the agreed revision, which may be older than the
        // `latest` we proposed; from here on the client acts on this version.
        negotiatedProtocolVersion = initResult.protocolVersion
        serverName = initResult.serverInfo.name
        serverVersion = initResult.serverInfo.version
        serverDescription = initResult.serverInfo.description ?? rawServerDescription
        serverTitle = initResult.serverInfo.title
        serverWebsiteUrl = initResult.serverInfo.websiteUrl
        serverIcons = initResult.serverInfo.icons ?? []
        serverInstructions = initResult.instructions
        serverCapabilities = initResult.capabilities
        if service == nil {
            service = serverName
        }
        // Send the required notifications/initialized to complete the MCP handshake.
        // Servers may ignore subsequent requests until this notification is received.
        try await sendNotification(JSONRPCMessage.notification(method: "notifications/initialized"))

        if !defersSubscriptionReplayUntilGeneralSSE { await replaySubscriptions() }
        logConnectionSummary()
    }

    /// Sends a JSON-RPC notification (fire-and-forget, no response expected).
    internal func sendNotification(_ message: JSONRPCMessage) async throws {
        var message = message
        var modernHeaders: [String: String] = [:]
        if negotiatedEra == .modern {
            message = injectingModernMeta(into: message)
            modernHeaders = try await modernRequestHeaders(for: message)
        }
        switch config {
        case .stdio, .stdioHandles, .tcp, .unix:
            guard let linePeer else {
                throw MCPServerProxyError.communicationError("Not connected to line-based server")
            }
            guard case .notification(let notification) = message else {
                throw MCPServerProxyError.communicationError(
                    "sendNotification(_:) requires a notification message"
                )
            }
            try await linePeer.sendNotification(
                method: notification.method,
                params: notification.params
            )

        case .sse(let sseConfig):
            let data = try JSONRPCMessage.makeEncoder().encode(message)
            try await sendSSENotification(data: data, sseConfig: sseConfig, extraHeaders: modernHeaders)
        }
    }

    private func sendSSENotification(
        data: Data,
        sseConfig: MCPServerSseConfig,
        extraHeaders: [String: String]
    ) async throws {
        guard let url = endpointURL
            ?? (isStreamableMCPURL(sseConfig.url) ? sseConfig.url : nil) else {
            throw MCPServerProxyError.communicationError("Not connected to server")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        configureSSEPOSTRequest(&request, sseConfig: sseConfig)
        for (name, value) in extraHeaders {
            request.setValue(value, forHTTPHeaderField: name)
        }
        // A notification only announces something, so a second one does no harm.
        let (_, response) = try await sharedURLSession().data(for: request, isRepeatable: true)
        if let httpResponse = response as? HTTPURLResponse,
           !(200...299).contains(httpResponse.statusCode) {
            throw MCPServerProxyError.communicationError(
                "Notification rejected by server (HTTP \(httpResponse.statusCode))"
            )
        }
    }

    /// Fills in the proxy's configured service name for a nameless Bonjour config,
    /// turning an ambiguous browse into a direct lookup.
    internal func resolveTcpConfig(_ config: MCPServerTcpConfig) -> MCPServerTcpConfig {
        guard case .bonjour(let instanceName) = config.endpoint,
              instanceName == nil,
              let service else {
            return config
        }
        return MCPServerTcpConfig(
            instanceName: service,
            scope: config.scope,
            timeout: config.timeout,
            preferIPv4: config.preferIPv4
        )
    }
}
#endif
