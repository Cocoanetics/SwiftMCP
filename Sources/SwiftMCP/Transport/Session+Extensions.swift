import Foundation

extension Session {
    /// Close this client's connection, leaving the server's other clients connected: see
    /// ``Transport/disconnect(_:)``.
    public func disconnect() async {
        await transport?.disconnect(self)
    }

    /// Send a progress notification to the client associated with this session.
    /// - Parameters:
    ///   - progressToken: The token identifying the operation progress belongs to.
    ///   - progress: Current progress value.
    ///   - total: Optional total value if known.
    ///   - message: Optional human-readable progress message.
    public func sendProgressNotification(progressToken: JSONValue,
                                         progress: Double,
                                         total: Double? = nil,
                                         message: String? = nil) async {
        var params: JSONDictionary = [
            "progressToken": progressToken,
            "progress": .double(progress)
        ]
        if let total = total { params["total"] = .double(total) }
        if let message = message { params["message"] = .string(message) }

        let notification = JSONRPCMessage.notification(method: "notifications/progress",
                                                       params: .object(params))
        try? await transport?.send(notification)
    }

    /// Update the minimum log level for this session and mark that the client
    /// asked for log messages (``hasRequestedLogging``).
    public func setMinimumLogLevel(_ level: LogLevel) {
        self.minimumLogLevel = level
        self.hasRequestedLogging = true
    }

    /// Send a log message notification to the client associated with this session.
    ///
    /// - Note: Logging is deprecated (SEP-2577) in favor of the host's own
    ///   observability; it keeps working for legacy sessions and per-request
    ///   `logLevel` on modern ones.
    ///
    /// Legacy sessions filter by ``minimumLogLevel`` (set via `logging/setLevel`).
    /// A modern (`2026-07-28`) request is filtered by its own
    /// `io.modelcontextprotocol/logLevel`, and receives nothing if it sent none.
    /// - Parameter message: The log message to send
    public func sendLogNotification(_ message: LogMessage) async {
        // Per-request filtering applies only to the request's own session; other
        // recipients of a broadcast keep their session-level threshold.
        if let context = RequestContext.current, Session.current?.id == self.id {
            guard await context.shouldEmitLog(message, session: self) else { return }
        } else {
            guard message.level.isAtLeast(self.minimumLogLevel) else { return }
        }
        var params: JSONDictionary = [
            "level": .string(message.level.rawValue),
            "data": message.data
        ]
        if let logger = message.logger { params["logger"] = .string(logger) }

        let notification = JSONRPCMessage.notification(method: "notifications/message",
                                                       params: .object(params))
        try? await transport?.send(notification)
    }

    /// Send a roots/list request to the client and return the roots.
    ///
    /// - Note: Roots are deprecated (SEP-2577). Legacy sessions keep working
    ///   unchanged; for modern (`2026-07-28`) clients, pass the directory or
    ///   file scope as explicit tool arguments instead.
    /// - Returns: The list of roots available to the client
    /// - Throws: An error if the request fails
    @available(*, deprecated, message: "Roots are deprecated (SEP-2577); pass scope as tool arguments.")
    public func listRoots() async throws -> [Root] {
        // Task-augmented: mid-flight roots listing rides `tasks/update`.
        if let task = MCPTaskRecord.current, let context = RequestContext.current {
            guard await context.effectiveClientCapabilities?.roots != nil else {
                return []
            }
            let result = try await context.resolveTaskInput(
                task: task, method: "roots/list", params: .object([:]),
                as: RootsListResult.self
            )
            return result.roots
        }

        // Modern (2026-07-28): live server→client requests are illegal — resolve
        // from the MRTR retry's input responses, or signal `input_required`.
        if let context = RequestContext.current, await context.protocolProfile.has(.mrtr) {
            guard await context.effectiveClientCapabilities?.roots != nil else {
                // Same lenient posture as legacy: no roots capability → empty.
                return []
            }
            let result = try await context.resolveModernInput(
                method: "roots/list", params: .object([:]),
                as: RootsListResult.self
            )
            return result.roots
        }

        // Check if client supports roots
        guard clientCapabilities?.roots != nil else {
            // Return empty array when client doesn't support roots
            return []
        }

        let response = try await request(method: "roots/list", params: [:])

        // Parse the response to extract the roots list
        guard case .response(let responseData) = response else {
            throw MCPServerError.unexpectedMessageType(method: "roots/list")
        }

        guard let result = responseData.result,
              let rootsValue = result["roots"] else {
            preconditionFailure("Malformed roots response")
        }

        return try rootsValue.decoded([Root].self)
    }

    /// Send a notification that the list of available tools changed.
    ///
    /// On a line transport, a modern client gets it only while its `subscriptions/listen` asks for it.
    public func sendToolListChanged() async throws {
        guard let notification = listenNotification(
            method: "notifications/tools/list_changed",
            withoutListen: hasReceivedInitializeRequest,
            accepts: { $0.toolsListChanged }
        ) else {
            return
        }
        try await transport?.send(notification)
    }

    /// Send a notification that the list of available resources changed.
    ///
    /// On a line transport, a modern client gets it only while its `subscriptions/listen` asks for it.
    public func sendResourceListChanged() async throws {
        guard let notification = listenNotification(
            method: "notifications/resources/list_changed",
            withoutListen: hasReceivedInitializeRequest,
            accepts: { $0.resourcesListChanged }
        ) else {
            return
        }
        try await transport?.send(notification)
    }

    /// Send a notification that the list of available prompts changed.
    ///
    /// On a line transport, a modern client gets it only while its `subscriptions/listen` asks for it.
    public func sendPromptListChanged() async throws {
        guard let notification = listenNotification(
            method: "notifications/prompts/list_changed",
            withoutListen: hasReceivedInitializeRequest,
            accepts: { $0.promptsListChanged }
        ) else {
            return
        }
        try await transport?.send(notification)
    }

    /// Subscribe this session to resource-updated notifications for a URI.
    public func subscribeResource(uri: String) {
        if subscribedResourceURIs.insert(ResourceURI(uri)).inserted { logSubscriptions("subscribe") }
    }

    /// Unsubscribe this session from resource-updated notifications for a URI.
    public func unsubscribeResource(uri: String) {
        if subscribedResourceURIs.remove(ResourceURI(uri)) != nil { logSubscriptions("unsubscribe") }
    }

    /// Returns `true` if this session is subscribed to updates for the given URI.
    public func isSubscribedToResource(uri: String) -> Bool {
        isSubscribed(to: ResourceURI(uri))
    }

    /// Send a notification that a subscribed resource has been updated.
    ///
    /// The client gets it only while it is subscribed to the resource (`resources/subscribe`, or
    /// `subscriptions/listen` on a line transport) or to one above it, as `file:///project/` is
    /// above `file:///project/a.swift`. To send a legacy client updates that it did not ask for
    /// itself, subscribe its session with ``subscribeResource(uri:)``.
    ///
    /// Two clients get every update, because SwiftMCP does not know what they subscribed to: one
    /// whose subscription requests the server answers in its own ``MCPServer/handleMessage(_:)``,
    /// and one whose modern request over HTTP this session serves, as it listens on another.
    /// - Parameter uri: The URI of the resource that was updated.
    public func sendResourceUpdated(uri: URL) async throws {
        let resource = ResourceURI(uri.absoluteString)
        guard let notification = listenNotification(
            method: "notifications/resources/updated",
            params: ["uri": .string(resource.text)],
            withoutListen: subscribedResourceURIs.cover(resource),
            accepts: { $0.resourceSubscriptions.cover(resource) }
        ) else {
            return
        }
        try await transport?.send(notification)
    }
}

// MARK: - Initialize state
extension Session {
    /// Update the client capabilities stored for this session.
    public func setClientCapabilities(_ capabilities: ClientCapabilities?) {
        self.clientCapabilities = capabilities
    }

    /// Update the client info stored for this session.
    public func setClientInfo(_ info: Implementation?) {
        self.clientInfo = info
    }

    /// Update the negotiated protocol version for this session.
    public func setNegotiatedProtocolVersion(_ version: String?) {
        self.negotiatedProtocolVersion = version
    }

    /// Mark the session as having received an MCP initialize request.
    public func markInitializeRequestReceived() {
        hasReceivedInitializeRequest = true
    }
}

// MARK: - Convenience Mutators
extension Session {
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
}
