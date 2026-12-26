#if Client
import SwiftCross
import HTTPTypes

extension MCPServerProxy {
    /// Effectively-unbounded timeout for long-lived SSE / streamable
    /// connections, expressed as a large *finite* value rather than
    /// `.infinity`: swift-corelibs-foundation traps (SIGILL) when converting
    /// an infinite timeout while configuring libcurl (`configureEasyHandle`)
    /// on Linux. Apple's Foundation tolerates `.infinity`, but a large finite
    /// value behaves identically there and is portable. `2^53` is effectively
    /// infinite (~285M years) yet keeps corelibs' `Int(seconds) * 1000` within
    /// `Int`.
    static let streamTimeout: TimeInterval = TimeInterval(1 << 53)

    /// The current connection's HTTP session, created on first use. Throws
    /// once `disconnect()` has run instead of lazily creating a session for a
    /// connection that no longer exists; `connect()` re-enables it. (#277)
    internal func sharedURLSession() throws -> MCPProxyHTTPSession {
        if isDisconnecting {
            throw CancellationError()
        }
        // libcurl's sigpipe_restore writes back the disposition this session
        // saved. Set SIG_IGN first, without blocking this thread.
        POSIXSignalShield.ignoreSIGPIPE()
        if let httpSession {
            return httpSession
        }

        let configuration = URLSessionConfiguration.default
        // Keep the default finite request timeout for legacy POSTs. Streaming
        // requests override it on their URLRequest below.
        configuration.timeoutIntervalForResource = Self.streamTimeout
        configuration.avoidWaitingForConnections()
        let session = MCPProxyHTTPSession(configuration: configuration)
        httpSession = session
        return session
    }

    // MARK: - URL helpers

    internal func isStreamableMCPURL(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        return components.path.hasPrefix("/mcp")
    }

    internal func applyConfiguredSSEHeaders(
        _ request: inout URLRequest,
        sseConfig: MCPServerSseConfig
    ) {
        for (key, value) in sseConfig.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        // Allow token in metadata to override auth header from config.
        if let accessToken = meta["accessToken"]?.stringValue {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        }
    }

    internal func applyStreamableProtocolHeaders(_ request: inout URLRequest) {
        // After the handshake the client MUST echo the *negotiated* revision,
        // not the `latest` it proposed (2025-06-18 transport rules). Passing
        // `nil` omits the header entirely, which is what a pre-2025-06-18
        // negotiated revision requires (the header postdates it).
        request.setValue(mcpProtocolVersionHeaderValue, forHTTPField: .mcpProtocolVersion)
        // Modern connections are sessionless.
        if negotiatedEra != .modern, let sessionID {
            request.setValue(sessionID, forHTTPField: .mcpSessionID)
        }
    }

    /// The value for the `MCP-Protocol-Version` header on streamable-HTTP
    /// requests: the negotiated revision once known, otherwise the one the client
    /// is about to propose on the `initialize` request.
    internal var mcpProtocolVersionHeaderValue: String? {
        if negotiatedEra == .modern, let modernProtocolVersion {
            return modernProtocolVersion
        }
        return Self.mcpProtocolVersionHeader(for: negotiatedProtocolVersion ?? proposedLegacyProtocolVersion)
    }

    /// The `MCP-Protocol-Version` header value for `version`: the revision
    /// itself when it includes the header feature (`2025-06-18`+), otherwise
    /// `nil` so the header is omitted for revisions that predate it. Unknown
    /// revisions are treated permissively (sent as-is).
    internal static func mcpProtocolVersionHeader(for version: String) -> String? {
        guard MCPProtocolVersion.profile(for: version)?.has(.protocolVersionHeader) ?? true else {
            return nil
        }
        return version
    }

    internal func configureSSEPOSTRequest(
        _ request: inout URLRequest,
        sseConfig: MCPServerSseConfig
    ) {
        applyConfiguredSSEHeaders(&request, sseConfig: sseConfig)
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")

        if isStreamableMCPURL(sseConfig.url) {
            applyStreamableProtocolHeaders(&request)
        } else if let sessionID {
            request.setValue(sessionID, forHTTPField: .mcpSessionID)
        }
    }

    internal func configureSSEGETRequest(
        _ request: inout URLRequest,
        sseConfig: MCPServerSseConfig,
        lastEventID: String? = nil
    ) {
        request.timeoutInterval = Self.streamTimeout
        applyConfiguredSSEHeaders(&request, sseConfig: sseConfig)
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        if isStreamableMCPURL(sseConfig.url) {
            applyStreamableProtocolHeaders(&request)
            if let lastEventID {
                request.setValue(lastEventID, forHTTPField: .lastEventID)
            }
        }
    }

    // MARK: - SSE Connection

    // Uses `URLSession.bytes(for:)` on every platform: native on Apple
    // (macOS 12 / iOS 15, the package floor) and via SwiftCross's shim on
    // Linux / Windows / Android.
    internal func connectSSEStream(
        sseConfig: MCPServerSseConfig,
        clientName: String,
        clientVersion: String
    ) async throws {
        let isStreamableMCP = isStreamableMCPURL(sseConfig.url)
        if isStreamableMCP {
            endpointURL = sseConfig.url
            let generation = streamGeneration
            try await establishConnection(clientName: clientName, clientVersion: clientVersion)
            // Modern connections are sessionless: no standalone GET stream.
            if negotiatedEra != .modern {
                guard generation == streamGeneration, !isDisconnecting else { throw CancellationError() }
                startStreamableGeneralSSE(sseConfig: sseConfig)
                try await waitForGeneralSSE(generation: generation)
                guard generation == streamGeneration, !isDisconnecting else { throw CancellationError() }
                await replaySubscriptions()
            }
            return
        }

        // The modern era needs the single streamable POST endpoint; the classic
        // two-endpoint SSE transport can only run the legacy handshake.
        if eraPreference == .modern {
            throw MCPServerProxyError.unsupportedProtocolVersion(supported: [])
        }

        let session = try sharedURLSession()
        var request = URLRequest(url: sseConfig.url)
        request.httpMethod = "GET"
        configureSSEGETRequest(&request, sseConfig: sseConfig)

        let generation = streamGeneration
        let notifications = openStreamNotificationQueue()
        streamTask = Task {
            defer { notifications.finish() }
            do {
                let (asyncBytes, response) = try await session.bytes(for: request)
                self.handleSSEResponse(response, sseConfig: sseConfig, isStreamableMCP: isStreamableMCP)

                for try await message in asyncBytes.sseLines().sseMessages() {
                    await self.processIncomingMessage(
                        event: message.event, data: message.data, notifications: notifications
                    )
                }
                self.handleStreamTermination(
                    MCPServerProxyError.communicationError(
                        "SSE stream closed by server before response was received"
                    ),
                    generation: generation
                )
            } catch is CancellationError {
                // Pending requests are cancelled in disconnect().
            } catch {
                self.logger.error("[MCP DEBUG] SSE stream error: \(error.localizedDescription)")
                self.handleStreamTermination(error, generation: generation)
            }
        }

        try await waitForEndpointIfNeeded(isStreamableMCP: isStreamableMCP)
        try await establishConnection(
            clientName: clientName, clientVersion: clientVersion, supportsModern: false
        )
    }

    // MARK: - Streamable general SSE

    // swiftlint:disable:next function_body_length
    internal func startStreamableGeneralSSE(sseConfig: MCPServerSseConfig) {
        let generation = streamGeneration
        guard let session = try? sharedURLSession() else {
            return
        }
        // Shared by every reconnect, so the order holds across them.
        let notifications = openStreamNotificationQueue()
        streamTask = Task {
            defer { notifications.finish() }
            var lastEventID: String?
            var retryMilliseconds = 1000

            while !self.isDisconnecting && generation == self.streamGeneration && !Task.isCancelled {
                do {
                    var request = URLRequest(url: sseConfig.url)
                    request.httpMethod = "GET"
                    self.configureSSEGETRequest(
                        &request,
                        sseConfig: sseConfig,
                        lastEventID: lastEventID
                    )

                    let (asyncBytes, response) = try await session.bytes(for: request)
                    guard generation == self.streamGeneration, !self.isDisconnecting, !Task.isCancelled else {
                        return
                    }
                    let serverReturned404 = self.handleSSEResponse(
                        response,
                        sseConfig: sseConfig,
                        isStreamableMCP: true
                    )

                    if serverReturned404 {
                        if lastEventID != nil {
                            // A 404 while resuming may only mean our
                            // `Last-Event-ID` resume point expired, not that the
                            // session died. Drop it and reconnect from a fresh
                            // general stream before concluding the session is
                            // gone.
                            self.logger.error(
                                "[MCP DEBUG] Streamable general SSE resume rejected (HTTP 404); reconnecting fresh"
                            )
                            lastEventID = nil
                        } else {
                            // A fresh general GET still 404s — the server has
                            // forgotten our session (e.g. it restarted). Stop
                            // reconnecting with the dead ID and surface a typed
                            // error so the application can reconnect. (#125)
                            self.logger.error(
                                "[MCP DEBUG] Streamable general SSE session invalidated by server (HTTP 404)"
                            )
                            self.handleStreamTermination(
                                MCPServerProxyError.sessionInvalidated,
                                generation: generation
                            )
                            return
                        }
                    } else {
                        // The server attaches the general stream before sending
                        // these headers. Unsupported GETs also finish the wait;
                        // keep their existing retry behavior for compatibility.
                        self.completeGeneralSSEReadiness(.success(()), generation: generation)
                        (lastEventID, retryMilliseconds) = try await self.consumeGeneralSSEStream(
                            asyncBytes,
                            lastEventID: lastEventID,
                            retryMilliseconds: retryMilliseconds,
                            notifications: notifications
                        )
                    }
                } catch is CancellationError {
                    self.handleStreamTermination(CancellationError(), generation: generation)
                    return
                } catch {
                    if self.isDisconnecting {
                        return
                    }
                    self.logger.error("[MCP DEBUG] Streamable general SSE stream error: \(error.localizedDescription)")
                    // A failed first attempt must not make an otherwise usable
                    // POST connection unavailable; the GET keeps retrying.
                    self.completeGeneralSSEReadiness(.success(()), generation: generation)
                }

                if self.isDisconnecting {
                    return
                }

                do {
                    try await Task.sleep(nanoseconds: UInt64(retryMilliseconds) * 1_000_000)
                } catch {
                    return
                }
            }
        }
    }

    /// Reads a general SSE stream to completion, dispatching each message and
    /// tracking the resume cursor. Returns the updated `Last-Event-ID` and retry
    /// interval so the next reconnect can resume from where this stream ended.
    private func consumeGeneralSSEStream(
        _ asyncBytes: URLSession.AsyncBytes,
        lastEventID: String?,
        retryMilliseconds: Int,
        notifications: NotificationQueue
    ) async throws -> (lastEventID: String?, retryMilliseconds: Int) {
        var lastEventID = lastEventID
        var retryMilliseconds = retryMilliseconds

        for try await message in asyncBytes.sseLines().sseMessages() {
            if let id = message.id {
                lastEventID = id
            }
            if let retry = message.retry {
                retryMilliseconds = retry
            }
            await processIncomingMessage(
                event: message.event, data: message.data, notifications: notifications
            )
        }

        return (lastEventID, retryMilliseconds)
    }

    // MARK: - Shared SSE Helpers

    /// Processes the HTTP response that opened an SSE stream, adopting any
    /// server-issued session ID and resolving the endpoint URL.
    ///
    /// - Returns: `true` if the server returned HTTP 404 to our streamable
    ///   request while a session ID was in effect. The caller decides how to
    ///   react: a fresh reconnect that still 404s means the session is gone,
    ///   whereas a 404 only while resuming (with a `Last-Event-ID`) may just be
    ///   an expired resume point.
    @discardableResult
    internal func handleSSEResponse(
        _ response: URLResponse,
        sseConfig: MCPServerSseConfig,
        isStreamableMCP: Bool
    ) -> Bool {
        guard let httpResponse = response as? HTTPURLResponse else {
            return false
        }

        // Only adopt a session ID from a successful response that actually
        // carries the header. Error responses (e.g. 404 "Unknown session"
        // after a server restart) do not include `Mcp-Session-Id`; assigning
        // the absent header here would wipe the existing ID and strip it from
        // every subsequent request, trapping the retry loop forever. (#125)
        if (200...299).contains(httpResponse.statusCode),
           let newSessionID = httpResponse.value(forHTTPField: .mcpSessionID) {
            sessionID = newSessionID
        }

        if isStreamableMCP {
            endpointURL = sseConfig.url
        } else if let sessionID,
                  let endpoint = messageEndpointURL(
                    baseURL: sseConfig.url,
                    sessionId: sessionID
                  ) {
            endpointURL = endpoint
        }

        // A 404 to a request that carried an `Mcp-Session-Id` signals the server
        // rejected our session ID. Per the MCP streamable-HTTP spec this usually
        // means the session was terminated, but it can also be a merely expired
        // resume point — the caller disambiguates (see the doc comment).
        return isStreamableMCP && sessionID != nil && httpResponse.statusCode == 404
    }

    internal func waitForEndpointIfNeeded(isStreamableMCP: Bool) async throws {
        if !isStreamableMCP && endpointURL == nil {
            _ = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                self.endpointContinuation = continuation

                Task {
                    // A cancelled sleep means the wait is over; nothing to time out.
                    do { try await Task.sleep(nanoseconds: 10_000_000_000) } catch { return }
                    if let cont = self.endpointContinuation {
                        self.endpointContinuation = nil
                        cont.resume(throwing: MCPServerProxyError.communicationError(
                            "Timeout waiting for endpoint URL"
                        ))
                    }
                }
            }
        }
    }

    internal func messageEndpointURL(baseURL: URL, sessionId: String) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        components.path = "/messages/\(sessionId)"
        return components.url
    }
}
#endif
