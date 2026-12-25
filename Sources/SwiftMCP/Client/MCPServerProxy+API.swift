#if Client
import Foundation

extension MCPServerProxy {
    /// Sends a modern `server/discover` request and returns what the server can do
    /// — the revisions it negotiates, its capabilities, and its identity — without
    /// relying on the `initialize` handshake. The result is cached on
    /// ``lastDiscover``.
    ///
    /// Servers that predate `2026-07-28` may not implement `server/discover` and
    /// will answer `-32601` (Method not found); the thrown error surfaces that.
    @discardableResult
    public func discover() async throws -> DiscoverResult {
        let result: DiscoverResult = try await requestResult(
            method: "server/discover",
            as: DiscoverResult.self
        )
        lastDiscover = result
        return result
    }

    /// Lists all available tools from the server.
    public func listTools() async throws -> [MCPTool] {
        if cacheToolsList, let cachedTools = cachedTools {
            return cachedTools
        }

        let raw = try await requestResult(method: "tools/list")
        if negotiatedEra == .modern {
            recordHeaderParameters(from: raw)
        }
        let tools = try raw.decoded(ToolsListResult.self).tools

        if cacheToolsList {
            cachedTools = tools
        }

        return tools
    }

    /// Lists all static resources available from the server.
    public func listResources() async throws -> [SimpleResource] {
        let result: ResourcesListResult = try await requestResult(
            method: "resources/list",
            as: ResourcesListResult.self
        )
        return result.resources
    }

    /// Lists all resource templates available from the server.
    public func listResourceTemplates() async throws -> [SimpleResourceTemplate] {
        let result: ResourceTemplatesListResult = try await requestResult(
            method: "resources/templates/list",
            as: ResourceTemplatesListResult.self
        )
        return result.resourceTemplates
    }

    /// Reads a resource at the specified URI.
    public func readResource(uri: URL) async throws -> [GenericResourceContent] {
        let result: ResourceReadResult = try await requestResult(
            method: "resources/read",
            params: ["uri": .string(uri.absoluteString)],
            as: ResourceReadResult.self
        )
        return result.contents
    }

    /// Subscribes to update notifications for a resource URI.
    /// Requires a `resourceNotificationHandler` to be set and the server
    /// to advertise `resources.subscribe` capability.
    /// The URI is recorded locally only when the server accepts the request;
    /// after any re-initialize the proxy replays all recorded subscriptions.
    /// On a modern connection the URI joins the `subscriptions/listen` filter
    /// instead (modern servers have no `resources/subscribe`).
    public func subscribeResource(uri: URL) async throws {
        if negotiatedEra == .modern {
            guard serverCapabilities?.resources?.subscribe == true else {
                throw MCPServerProxyError.communicationError(
                    "Server does not support resource subscriptions"
                )
            }
            guard subscribedResourceURIs.insert(uri).inserted else { return }
            refreshListenSubscription()
            do {
                let honored = try await awaitListenAcknowledgement()
                guard honored.resourceSubscriptions.contains(ResourceURI(uri.absoluteString)) else {
                    throw MCPServerProxyError.communicationError(
                        "Server did not honor the resource subscription"
                    )
                }
            } catch {
                subscribedResourceURIs.remove(uri)
                refreshListenSubscription()
                throw error
            }
            return
        }
        try await requestResult(
            method: "resources/subscribe",
            params: ["uri": .string(uri.absoluteString)]
        )
        subscribedResourceURIs.insert(uri)
    }

    /// Unsubscribes from update notifications for a resource URI.
    /// The URI is removed from the locally-recorded set immediately so it will
    /// not be replayed after a re-initialize.
    public func unsubscribeResource(uri: URL) async throws {
        let removed = subscribedResourceURIs.remove(uri) != nil
        if negotiatedEra == .modern {
            if removed {
                refreshListenSubscription()
                // An emptied filter over HTTP only closes the stream: nothing to await.
                if listenTask != nil {
                    _ = try await awaitListenAcknowledgement()
                }
            }
            return
        }
        try await requestResult(
            method: "resources/unsubscribe",
            params: ["uri": .string(uri.absoluteString)]
        )
    }

    /// Lists all prompts available from the server.
    public func listPrompts() async throws -> [Prompt] {
        let result: PromptsListResult = try await requestResult(
            method: "prompts/list",
            as: PromptsListResult.self
        )
        return result.prompts
    }

    /// Gets a prompt by name with optional arguments.
    public func getPrompt(
        name: String,
        arguments: JSONDictionary = [:]
    ) async throws -> PromptResult {
        try await requestResult(
            method: "prompts/get",
            params: [
                "name": .string(name),
                "arguments": .object(arguments)
            ],
            as: PromptResult.self
        )
    }

    /// Calls a tool and returns everything it answered with — the structured
    /// value, every content block, and `_meta`. A tool that ran and said no
    /// surfaces as ``MCPServerProxyError/toolError(_:)`` with its message, or as
    /// ``MCPServerProxyError/toolErrorWithMeta(_:meta:)`` when its result carries `_meta`.
    public func callToolResult(
        _ name: String,
        arguments: JSONDictionary = [:],
        progressToken: JSONValue? = .string(UUID().uuidString)
    ) async throws -> MCPToolCallResult {
        let requestId = nextRequestID()
        var params: JSONDictionary = [
            "name": .string(name),
            "arguments": .object(arguments)
        ]

        // Merge base meta with progressToken
        var requestMeta = meta  // Start with base meta (e.g., accessToken)
        if let progressToken {
            requestMeta["progressToken"] = progressToken
        }

        if !requestMeta.isEmpty {
            params["_meta"] = .object(requestMeta)
        }

        let request = JSONRPCMessage.request(
            id: requestId,
            method: "tools/call",
            params: .object(params)
        )
        let responseMessage = try await sendCompletingInputRounds(request)

        let result = try extractToolCallResult(from: responseMessage)

        if result["isError"]?.boolValue == true {
            let message = errorMessage(from: result) ?? "Tool call failed with an unspecified error."
            if let meta = result["_meta"]?.dictionaryValue, !meta.isEmpty {
                throw MCPServerProxyError.toolErrorWithMeta(message, meta: meta)
            }
            throw MCPServerProxyError.toolError(message)
        }

        guard let contentArray = result["content"]?.arrayValue else {
            throw MCPServerProxyError.communicationError(
                "Invalid content format in tools/call response"
            )
        }

        // An explicit null is the same as absent: there is nothing structured to decode.
        let structured = result["structuredContent"].flatMap { $0 == .null ? nil : $0 }
        return MCPToolCallResult(
            content: contentArray,
            structuredContent: structured,
            meta: result["_meta"]?.dictionaryValue
        )
    }

    /// Calls a tool by name on the connected MCP server with the provided arguments.
    ///
    /// Returns the text block, or the content blocks encoded as JSON when there
    /// is no single text block. Use ``callTool(_:arguments:as:progressToken:)``
    /// to decode a typed answer, or ``callToolResult(_:arguments:progressToken:)``
    /// for the whole result.
    public func callTool(
        _ name: String,
        arguments: JSONDictionary = [:],
        progressToken: JSONValue? = .string(UUID().uuidString)
    ) async throws -> String {
        let result = try await callToolResult(name, arguments: arguments, progressToken: progressToken)
        return try textPayload(from: result)
    }

    /// Calls a tool and decodes its answer as `type`.
    ///
    /// The value comes from `structuredContent` when the server sent one — that
    /// is the value the tool's `outputSchema` describes, with no round trip
    /// through text — and from the text block otherwise, so a server without
    /// an `outputSchema` decodes exactly as before.
    public func callTool<T: Decodable>(
        _ name: String,
        arguments: JSONDictionary = [:],
        as type: T.Type,
        progressToken: JSONValue? = .string(UUID().uuidString)
    ) async throws -> T {
        let result = try await callToolResult(name, arguments: arguments, progressToken: progressToken)
        return try decode(type, from: result)
    }

    /// Where a typed call picks its source. Structured wins: it is the value
    /// the schema describes, and the text block is its rendering for clients
    /// that cannot read it. The two are not compared — that would make the
    /// slower path mandatory.
    internal func decode<T: Decodable>(_ type: T.Type, from result: MCPToolCallResult) throws -> T {
        if let structured = result.structuredContent {
            return try MCPClientResultDecoder.decode(type, from: structured)
        }
        return try MCPClientResultDecoder.decode(type, from: try textPayload(from: result))
    }

    internal func textPayload(from result: MCPToolCallResult) throws -> String {
        if let text = extractTextPayload(from: result.content) {
            return text
        }
        if let contentPayload = encodeContentPayload(from: result.content) {
            return contentPayload
        }
        throw MCPServerProxyError.communicationError(
            "Failed to extract string content from tools/call response"
        )
    }

    private func extractToolCallResult(
        from responseMessage: JSONRPCMessage
    ) throws -> JSONDictionary {
        switch responseMessage {
        case .response(let responseData):
            guard let responseResult = responseData.result?.dictionaryValue else {
                throw MCPServerProxyError.communicationError(
                    "Invalid response type for tools/call, expected JSONRPCResponse"
                )
            }
            return responseResult
        case .errorResponse(let errorResponse):
            throw typedModernError(errorResponse.error)
                ?? MCPServerProxyError.toolError(errorResponse.error.message)
        default:
            throw MCPServerProxyError.communicationError(
                "Invalid response type for tools/call, expected JSONRPCResponse"
            )
        }
    }

    internal func replaySubscriptions() async {
        for uri in subscribedResourceURIs {
            do {
                try await requestResult(
                    method: "resources/subscribe",
                    params: ["uri": .string(uri.absoluteString)]
                )
            } catch {
                logger.warning(
                    "[MCP] Failed to replay subscription for \(uri.absoluteString): \(error.localizedDescription)"
                )
            }
        }
    }

    /// Invalidates the cached list of tools.
    public func invalidateToolsCache() {
        cachedTools = nil
        headerParameters = nil
    }

    /// Requests log notifications at or above `level` from the server (`logging/setLevel`).
    ///
    /// On a legacy session this sends `logging/setLevel` with `level`, telling the server
    /// both the minimum severity to deliver and that this client asked for log messages
    /// (so limited broadcasts with `onlyToSessionsThatAsked: true` include it). Throws
    /// when the server answers with an error.
    ///
    /// Modern (`2026-07-28`) sessions have no `logging/setLevel` request; calling this
    /// method on a modern session throws ``MCPServerProxyError/communicationError(_:)``
    /// before anything is sent. Set ``requestLogLevel`` for per-request logging instead.
    ///
    /// - Parameter level: The minimum ``LogLevel`` the server should send.
    public func setLogLevel(_ level: LogLevel) async throws {
        if negotiatedEra == .modern {
            let version = modernProtocolVersion ?? MCPProtocolVersion.modern
            throw MCPServerProxyError.communicationError(
                "logging/setLevel is not available on modern (\(version)) sessions; "
                    + "set requestLogLevel for per-request logging instead"
            )
        }
        try await requestResult(
            method: "logging/setLevel",
            params: ["level": .string(level.rawValue)]
        )
    }

    /// Sends a ping request to the server.
    ///
    /// The modern era has no `ping`. On a modern connection to a dual-era server
    /// the ping goes out as a legacy request (no `_meta`, a legacy
    /// `MCP-Protocol-Version`), which the legacy lifecycle allows outside a
    /// session; a modern-only server (or one that refuses it) is probed with
    /// `server/discover` instead.
    public func ping() async throws {
        let requestId = nextRequestID()
        let request = JSONRPCMessage.request(id: requestId, method: "ping", params: nil)
        guard negotiatedEra == .modern else {
            _ = try await send(request)
            return
        }
        if let legacy = lastDiscover?.supportedVersions.filter(MCPProtocolVersion.legacySupported.contains).max() {
            do {
                if case .response = try await sendLegacyShaped(request, version: legacy) {
                    return
                }
            } catch MCPServerProxyError.httpStatus {
                // Refused outside a session: fall back to discovery.
            }
        }
        _ = try await send(.request(id: nextRequestID(), method: "server/discover", params: nil))
    }
}
#endif
