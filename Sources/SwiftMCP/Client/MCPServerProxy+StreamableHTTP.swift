#if Client
import SwiftCross
import HTTPTypes

extension MCPServerProxy {
    // MARK: - Streamable HTTP

    /// Preserve cancellation as a typed signal instead of a connection failure.
    internal nonisolated static func communicationFailure(_ error: Error) -> Error {
        if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
            return CancellationError()
        }
        return error as? MCPServerProxyError
            ?? MCPServerProxyError.communicationError(error.localizedDescription)
    }

    /// Requests the server may receive twice when a connection is lost under
    /// them: the handshake, where a second `initialize` leaves at most an unused
    /// session behind, and the protocol's own checks and listings. Tool calls and
    /// everything else that runs code of the server's author are missing on
    /// purpose, because nothing is known here about its effects.
    private static let repeatableMethods: Set<String> = [
        "initialize", "server/discover", "ping",
        "tools/list", "resources/list", "resources/templates/list", "prompts/list",
        MCPEventsExtension.listMethod
    ]

    // Uses `URLSession.bytes(for:)` on every platform: native on Apple
    // (macOS 12 / iOS 15, the package floor) and via SwiftCross's shim on
    // Linux / Windows / Android.
    internal func sendStreamableRequest(
        _ message: JSONRPCMessage,
        sseConfig: MCPServerSseConfig,
        extraHeaders: [String: String] = [:]
    ) async throws -> JSONRPCMessage {
        guard let requestID = message.id else {
            throw MCPServerProxyError.communicationError("Message must have an ID")
        }
        // Fail fast if the stream has already terminated (e.g. the session was
        // invalidated by the server), mirroring the line-based send path. (#125)
        if let streamFailure {
            throw streamFailure
        }
        guard let endpointURL = endpointURL
            ?? (isStreamableMCPURL(sseConfig.url) ? sseConfig.url : nil) else {
            throw MCPServerProxyError.communicationError("Not connected to server")
        }

        let requestBody = try JSONRPCMessage.makeEncoder().encode(message)
        let isRepeatable = message.method.map(Self.repeatableMethods.contains) ?? false
        let session = try sharedURLSession()

        let generation = streamGeneration
        // Run the whole exchange under the session so `disconnect()` also ends
        // a response that is still streaming.
        do {
            return try await session.run {
                try await self.streamableRequestResponse(
                    session: session,
                    endpointURL: endpointURL,
                    sseConfig: sseConfig,
                    requestID: requestID,
                    requestBody: requestBody,
                    lastEventID: nil,
                    retryMilliseconds: 1000,
                    extraHeaders: extraHeaders,
                    isRepeatable: isRepeatable
                )
            }
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            if case MCPServerProxyError.sessionInvalidated = error {
                handleStreamTermination(error, generation: generation)
            }
            throw error
        }
    }

    // swiftlint:disable:next function_parameter_count function_body_length cyclomatic_complexity
    internal func streamableRequestResponse(
        session: MCPProxyHTTPSession,
        endpointURL: URL,
        sseConfig: MCPServerSseConfig,
        requestID: JSONRPCID,
        requestBody: Data?,
        lastEventID: String?,
        retryMilliseconds: Int,
        extraHeaders: [String: String] = [:],
        isRepeatable: Bool = false
    ) async throws -> JSONRPCMessage {
        var request = URLRequest(url: endpointURL)
        request.httpMethod = requestBody == nil ? "GET" : "POST"
        request.timeoutInterval = Self.streamTimeout

        if let requestBody {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            configureSSEPOSTRequest(&request, sseConfig: sseConfig)
            for (name, value) in extraHeaders {
                request.setValue(value, forHTTPHeaderField: name)
            }
            request.httpBody = requestBody
        } else {
            configureSSEGETRequest(&request, sseConfig: sseConfig, lastEventID: lastEventID)
        }

        let generation = streamGeneration
        let (asyncBytes, response) = try await session.bytes(for: request, isRepeatable: isRepeatable)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw MCPServerProxyError.communicationError("Invalid HTTP response")
        }

        if generation == streamGeneration, !isDisconnecting,
           let updatedSessionID = httpResponse.value(forHTTPField: .mcpSessionID) {
            sessionID = updatedSessionID
        }

        let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type")?.lowercased() ?? ""
        switch httpResponse.statusCode {
        case 200:
            if contentType.contains("application/json") {
                var data = Data()
                for try await byte in asyncBytes {
                    data.append(byte)
                }

                guard let responseMessage = try responseMessage(for: requestID, from: data) else {
                    throw MCPServerProxyError.communicationError(
                        "HTTP 200 did not include JSON-RPC response for request \(requestID.stringValue)"
                    )
                }
                return responseMessage
            }

            if contentType.contains("text/event-stream") {
                return try await readStreamableSSE(
                    asyncBytes: asyncBytes,
                    session: session,
                    endpointURL: endpointURL,
                    sseConfig: sseConfig,
                    requestID: requestID,
                    lastEventID: lastEventID,
                    retryMilliseconds: retryMilliseconds
                )
            }

            throw MCPServerProxyError.communicationError(
                "Unsupported response content type: \(contentType)"
            )
        case 202:
            throw MCPServerProxyError.communicationError(
                "Unexpected HTTP 202 for request \(requestID.stringValue)"
            )
        default:
            var data = Data()
            for try await byte in asyncBytes {
                data.append(byte)
            }
            let responseBody = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            // A modern server rejects with a JSON-RPC error body (`-32001`
            // HeaderMismatch, `-32022`, `-32601`) over a 4xx status; hand that
            // back as the response so callers see the typed protocol error.
            // Auth failures keep their status so they are never mistaken for a
            // protocol-level "not modern" answer.
            let isAuthFailure = httpResponse.statusCode == 401 || httpResponse.statusCode == 403
            if negotiatedEra == .modern, !isAuthFailure,
               let rejection = try? responseMessage(for: requestID, from: data),
               case .errorResponse = rejection {
                return rejection
            }
            if negotiatedEra == .modern {
                throw MCPServerProxyError.httpStatus(httpResponse.statusCode, responseBody)
            }

            // A 404 to a POST carrying an `Mcp-Session-Id` means the server has
            // terminated the session (e.g. after a restart) — POSTs have no
            // resumable-stream path, so the session is unambiguously gone.
            // Surface a typed error so callers reconnect instead of retrying
            // with the dead session ID. (#125) GET retries (`requestBody == nil`)
            // are excluded: their 404 can also mean an expired resume point on a
            // still-live session.
            if httpResponse.statusCode == 404, requestBody != nil,
               let sentSessionID = request.value(forHTTPHeaderField: HTTPField.Name.mcpSessionID.rawName) {
                // The answer may repeat the session ID, and the response can have named another.
                let answer = responseBody.abbreviating(sessionIDs: sentSessionID, sessionID).redactedMessage
                logger.error("[MCP DEBUG] Streamable request rejected — session invalidated by server: \(answer)")
                throw MCPServerProxyError.sessionInvalidated
            }

            let details = responseBody.isEmpty ? "" : ": \(responseBody)"
            throw MCPServerProxyError.communicationError(
                "HTTP error \(httpResponse.statusCode)\(details)"
            )
        }
    }

    // swiftlint:disable:next function_parameter_count function_body_length cyclomatic_complexity
    internal func readStreamableSSE<Bytes: AsyncSequence>(
        asyncBytes: Bytes,
        session: MCPProxyHTTPSession,
        endpointURL: URL,
        sseConfig: MCPServerSseConfig,
        requestID: JSONRPCID,
        lastEventID: String?,
        retryMilliseconds: Int
    ) async throws -> JSONRPCMessage where Bytes.Element == UInt8 {
        var latestEventID = lastEventID
        var retryMilliseconds = retryMilliseconds
        // Drained before this returns: what the server sent ahead of the response
        // was handled by the time the caller has it.
        let notifications = NotificationQueue(for: self)

        do {
            for try await message in asyncBytes.sseLines().sseMessages() {
                if let id = message.id {
                    latestEventID = id
                }
                if let retry = message.retry {
                    retryMilliseconds = retry
                }

                if message.data.isEmpty {
                    continue
                }

                if let jsonData = message.data.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(JSONRPCMessage.self, from: jsonData),
                   decoded.id == requestID {
                    switch decoded {
                    case .response, .errorResponse:
                        await notifications.drain()
                        return decoded
                    case .request, .notification:
                        break
                    }
                }

                await processIncomingMessage(
                    event: message.event, data: message.data, notifications: notifications
                )
            }
            await notifications.drain()
        } catch {
            await notifications.drain()
            let failure = Self.communicationFailure(error)
            // A cancelled request (including disconnect) must never resume.
            if failure is CancellationError || session.retired {
                throw CancellationError()
            }
            if let latestEventID {
                try await Task.sleep(nanoseconds: UInt64(retryMilliseconds) * 1_000_000)
                // Resume on the session this request started on: a retired one
                // refuses, so the retry never lands on a later connection.
                return try await streamableRequestResponse(
                    session: session,
                    endpointURL: endpointURL,
                    sseConfig: sseConfig,
                    requestID: requestID,
                    requestBody: nil,
                    lastEventID: latestEventID,
                    retryMilliseconds: retryMilliseconds
                )
            }
            throw failure
        }

        // Some async sequences end normally when their consuming task is cancelled.
        try Task.checkCancellation()
        if let latestEventID {
            try await Task.sleep(nanoseconds: UInt64(retryMilliseconds) * 1_000_000)
            return try await streamableRequestResponse(
                session: session,
                endpointURL: endpointURL,
                sseConfig: sseConfig,
                requestID: requestID,
                requestBody: nil,
                lastEventID: latestEventID,
                retryMilliseconds: retryMilliseconds
            )
        }

        throw MCPServerProxyError.communicationError(
            "SSE stream closed before response was received"
        )
    }
}
#endif
